package watch

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"syscall"
	"time"

	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/lan"
)

const (
	dialTimeout   = 4 * time.Second
	knockDuration = 15 * time.Second
	knockInterval = 10 * time.Minute
	awakePause    = time.Hour
	quietPause    = 24 * time.Hour
	reportWithin  = 200 * time.Second

	sshWithin   = 20 * time.Second
	sshDuration = 2 * time.Minute
	switching   = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: ssh\r\n\r\n"
)

type Unlock struct {
	Address netip.Prefix `json:"address"`
}

type lockState int

const (
	notLocked lockState = iota
	locked
	undecided
	mustKnock
)

func (s *Server) miss(ctx context.Context, host Peer, isSilent bool) []Event {
	found := s.findLock(ctx, host, isSilent)
	if ctx.Err() != nil {
		return nil
	}

	return s.observeHost(host, func(st *hostState, now time.Time) []Event {
		if isSilent {
			st.Failures = max(st.Failures, unreachableAfter-1)
		}
		if found == notLocked {
			return st.fail(host.Name, Unreachable, now)
		}

		st.Failures++
		if found == undecided {
			return nil
		}
		return st.open(host.Name, Alert{Kind: NeedsUnlock, Since: now})
	})
}

func (s *Server) findLock(ctx context.Context, host Peer, isSilent bool) lockState {
	if !host.Unlock.Address.IsValid() {
		return notLocked
	}
	network, err := lan.Connect(ctx, s.opts.Dial, host.Unlock.Address)
	if err == nil {
		network.Close()
	}

	s.mu.Lock()
	found := s.guessLocked(host, err == nil, isSilent)
	s.mu.Unlock()
	if found != mustKnock {
		return found
	}

	found, pause := s.tryPorts(ctx, host)

	s.mu.Lock()
	defer s.mu.Unlock()
	if st := s.state.HostStates[host.Name]; st != nil {
		st.knocking, st.knocked, st.knockAt = false, true, s.opts.Now().Add(pause)
	}
	return found
}

func (s *Server) guessLocked(host Peer, isNear, isSilent bool) lockState {
	st, now := s.state.HostStates[host.Name], s.opts.Now()
	if st == nil || !isSilent && st.Failures+1 < unreachableAfter {
		return notLocked
	}
	if st.isLocked() {
		return locked
	}

	hasOthers := false
	for _, watcher := range s.state.WatcherStates {
		if watcher.health == nil || watcher.Failures > 0 {
			continue
		}
		if slices.Contains(watcher.health.NeedsUnlock, host.SPKI) {
			return locked
		}
		hasOthers = true
	}

	if isNear && st.knocking || !isNear && hasOthers && now.Sub(st.LastSeen) < reportWithin {
		return undecided
	}
	if !isNear || now.Before(st.knockAt) {
		return notLocked
	}
	st.knocking = true
	return mustKnock
}

func (s *Server) tryPorts(ctx context.Context, host Peer) (found lockState, pause time.Duration) {
	address := host.Unlock.Address.Addr()
	ssh, err := s.knock(ctx, address, knockDuration)
	if err != nil {
		return notLocked, knockInterval
	}
	ssh.Close()

	screen, err := s.dialPort(ctx, address, 5900)
	if errors.Is(err, syscall.ECONNREFUSED) {
		return locked, knockInterval
	}
	if err != nil {
		return notLocked, knockInterval
	}
	screen.Close()
	return notLocked, host.sleepPause()
}

func (h Peer) sleepPause() time.Duration {
	if h.Quiet {
		return quietPause
	}
	return awakePause
}

// The first attempt wakes a sleeping Mac, which answers a later one.
func (s *Server) knock(ctx context.Context, address netip.Addr, within time.Duration) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, within)
	defer cancel()

	for {
		ssh, err := s.dialPort(ctx, address, 22)
		if err == nil {
			return ssh, nil
		}

		select {
		case <-ctx.Done():
			return nil, err
		case <-time.After(time.Second):
		}
	}
}

func (s *Server) dialPort(ctx context.Context, address netip.Addr, port uint16) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, dialTimeout)
	defer cancel()
	return s.opts.Dial(ctx, "tcp4", netip.AddrPortFrom(address, port).String())
}

func (s *Server) handleSSH(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Action); !ok {
		return
	}

	var req struct {
		SPKI string `json:"spki"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, "invalid request: "+err.Error(), http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	index := slices.IndexFunc(s.state.Hosts, func(h Peer) bool { return h.SPKI == req.SPKI && h.Unlock.Address.IsValid() })
	if index < 0 {
		s.mu.Unlock()
		http.Error(w, "this host has no address to unlock it at", http.StatusNotFound)
		return
	}
	address := s.state.Hosts[index].Unlock.Address
	if s.passing[address.Addr()] {
		s.mu.Unlock()
		http.Error(w, "another device is connected to this Mac through this watcher", http.StatusTooManyRequests)
		return
	}
	s.passing[address.Addr()] = true
	s.mu.Unlock()

	defer func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		delete(s.passing, address.Addr())
	}()

	network, err := lan.Connect(r.Context(), s.opts.Dial, address)
	if err != nil {
		http.Error(w, err.Error(), http.StatusConflict)
		return
	}
	network.Close()

	mac, err := s.knock(r.Context(), address.Addr(), sshWithin)
	if err != nil {
		http.Error(w, "this Mac did not answer on port 22", http.StatusGatewayTimeout)
		return
	}
	defer mac.Close()

	device, buffered, err := http.NewResponseController(w).Hijack()
	if err != nil {
		http.Error(w, "this needs HTTP/1.1", http.StatusHTTPVersionNotSupported)
		return
	}
	defer device.Close()

	end := time.Now().Add(sshDuration)
	device.SetDeadline(end)
	mac.SetDeadline(end)
	if _, err := io.WriteString(device, switching); err != nil {
		return
	}

	ended := make(chan struct{}, 2)
	go pass(mac, buffered, ended)
	go pass(device, mac, ended)
	<-ended
}

func pass(to io.Writer, from io.Reader, ended chan<- struct{}) {
	io.Copy(to, from)
	ended <- struct{}{}
}
