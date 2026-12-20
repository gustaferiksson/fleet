package systemd

import (
	"context"
	"errors"
	"fmt"
	"iter"
	"strings"
	"time"

	"github.com/coreos/go-systemd/v22/dbus"

	"github.com/gustaferiksson/fleet/internal/agent"
)

const (
	settleTime    = 500 * time.Millisecond
	busCheckEvery = 30 * time.Second
)

func (h *Host) WatchServices(ctx context.Context) iter.Seq2[[]agent.Service, error] {
	return func(yield func([]agent.Service, error) bool) {
		conn, err := dbus.NewSystemConnectionContext(ctx)
		if err != nil {
			yield(nil, fmt.Errorf("connecting to systemd: %w", err))
			return
		}
		defer conn.Close()

		changes := make(chan *dbus.PropertiesUpdate, 256)
		overflow := make(chan error, 1)
		conn.SetPropertiesSubscriber(changes, overflow)
		if err := conn.Subscribe(); err != nil {
			yield(nil, fmt.Errorf("subscribing to systemd: %w", err))
			return
		}

		busCheck := time.NewTicker(busCheckEvery)
		defer busCheck.Stop()
		rescan := time.NewTimer(0)
		defer rescan.Stop()
		pending := true

		for {
			select {
			case <-ctx.Done():
				return
			case update := <-changes:
				if !pending && strings.HasSuffix(update.UnitName, ".service") {
					rescan.Reset(settleTime)
					pending = true
				}
			case <-overflow:
				if !pending {
					rescan.Reset(settleTime)
					pending = true
				}
			case <-busCheck.C:
				if !conn.Connected() {
					yield(nil, errors.New("lost the systemd bus connection"))
					return
				}
			case <-rescan.C:
				pending = false
				services, err := h.services(ctx, conn)
				if !yield(services, err) || err != nil {
					return
				}
			}
		}
	}
}
