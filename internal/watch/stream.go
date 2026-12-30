package watch

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"slices"
	"strings"
	"sync"
	"time"
)

var (
	heartbeatTimeout = 90 * time.Second
	reconnectDelays  = []time.Duration{5 * time.Second, 25 * time.Second, 60 * time.Second}
	errSilent        = errors.New("no line from the agent within the heartbeat timeout")
)

func (s *Server) Monitor(ctx context.Context) {
	var wg sync.WaitGroup
	wg.Go(func() { every(ctx, watcherInterval, s.watchersChanged, s.CheckWatchers) })
	wg.Go(func() { every(ctx, sweepInterval, nil, s.Poll) })
	s.followHosts(ctx)
	wg.Wait()
}

func every(ctx context.Context, interval time.Duration, sooner <-chan struct{}, run func(context.Context)) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		case <-sooner:
		}
		run(ctx)
	}
}

func (s *Server) followHosts(ctx context.Context) {
	var wg sync.WaitGroup
	defer wg.Wait()

	following := map[Peer]context.CancelFunc{}
	for {
		s.mu.Lock()
		hosts := slices.Clone(s.state.Hosts)
		s.mu.Unlock()

		for peer, stop := range following {
			if !slices.Contains(hosts, peer) {
				stop()
				delete(following, peer)
			}
		}
		for _, host := range hosts {
			if following[host] != nil {
				continue
			}
			hostCtx, stop := context.WithCancel(ctx)
			following[host] = stop
			wg.Go(func() { s.follow(hostCtx, host) })
		}

		select {
		case <-ctx.Done():
			return
		case <-s.hostsChanged:
		}
	}
}

func (s *Server) follow(ctx context.Context, host Peer) {
	attempt := 0
	for {
		delivered, err := s.stream(ctx, host)
		if ctx.Err() != nil {
			return
		}
		log.Printf("events from %s: %v", host.Name, err)

		if delivered {
			attempt = 0
		}
		if errors.Is(err, errSilent) {
			s.notify(ctx, s.observeHost(host, func(st *hostState, now time.Time) []Event { return st.silent(host.Name, now) }))
		} else if !delivered {
			s.notify(ctx, s.observeHost(host, func(st *hostState, now time.Time) []Event { return st.observe(host.Name, nil, now) }))
		}

		delay := reconnectDelays[min(attempt, len(reconnectDelays)-1)]
		attempt++
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
		}
	}
}

func (s *Server) stream(ctx context.Context, host Peer) (bool, error) {
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://"+host.Addr+"/events", nil)
	if err != nil {
		return false, err
	}
	if err := s.signRequest(req, host.SPKI, nil); err != nil {
		return false, err
	}

	resp, err := pinnedClient(host.SPKI).Do(req)
	if err != nil {
		return false, err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		message, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return false, fmt.Errorf("GET /events: %s %s", resp.Status, strings.TrimSpace(string(message)))
	}

	watchdog := time.AfterFunc(heartbeatTimeout, func() { cancel(errSilent) })
	defer watchdog.Stop()

	delivered := false
	lines := bufio.NewScanner(resp.Body)
	lines.Buffer(make([]byte, 64<<10), maxStatusBytes)
	for lines.Scan() {
		watchdog.Reset(heartbeatTimeout)

		var event agentEvent
		if err := json.Unmarshal(lines.Bytes(), &event); err != nil {
			return delivered, fmt.Errorf("event line: %w", err)
		}
		delivered = true

		s.notify(ctx, s.observeHost(host, func(st *hostState, now time.Time) []Event { return st.observeEvent(host.Name, event, now) }))
		if event.Status != nil {
			s.pushKeyset(ctx, host, event.Status.KeysetVersion)
		}
	}

	if errors.Is(context.Cause(ctx), errSilent) {
		return delivered, errSilent
	}
	if err := lines.Err(); err != nil {
		return delivered, err
	}
	return delivered, io.ErrUnexpectedEOF
}
