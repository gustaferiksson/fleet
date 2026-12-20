//go:build darwin

package launchd

import (
	"context"
	"iter"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
)

const rescanEvery = 30 * time.Second

func (h *Host) WatchServices(ctx context.Context) iter.Seq2[[]agent.Service, error] {
	return func(yield func([]agent.Service, error) bool) {
		ticker := time.NewTicker(rescanEvery)
		defer ticker.Stop()

		for {
			services, err := h.Services(ctx)
			if !yield(services, err) || err != nil {
				return
			}

			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
		}
	}
}
