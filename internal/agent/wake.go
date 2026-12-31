package agent

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"syscall"
	"time"

	"github.com/gustaferiksson/fleet/internal/keys"
)

const (
	wakeDuration = time.Minute
	wakeInterval = 2 * time.Second
)

func (s *Server) handleWake(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Action); !ok {
		return
	}

	var req struct {
		MAC     string       `json:"mac"`
		Address netip.Prefix `json:"address"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, "invalid wake: "+err.Error(), http.StatusBadRequest)
		return
	}
	mac, err := net.ParseMAC(req.MAC)
	if err != nil || len(mac) != 6 {
		http.Error(w, "mac must be a MAC address", http.StatusBadRequest)
		return
	}
	address := req.Address.Addr()
	if !address.Is4() || !address.IsPrivate() {
		http.Error(w, "address must be a private IPv4 address with its prefix length", http.StatusBadRequest)
		return
	}

	last := address.As4()
	binary.BigEndian.PutUint32(last[:], binary.BigEndian.Uint32(last[:])|^uint32(0)>>req.Address.Bits())
	broadcast := netip.AddrFrom4(last)
	if !broadcast.IsPrivate() {
		http.Error(w, "the prefix length is too short for a private network", http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.waking[address] {
		w.WriteHeader(http.StatusNoContent)
		return
	}

	conn, err := s.opts.Dial(r.Context(), "udp4", netip.AddrPortFrom(broadcast, 9).String())
	if err != nil {
		http.Error(w, "this host is not on that network", http.StatusConflict)
		return
	}
	if !req.Address.Contains(conn.LocalAddr().(*net.UDPAddr).AddrPort().Addr()) {
		conn.Close()
		http.Error(w, "this host is not on that network", http.StatusConflict)
		return
	}

	packet := slices.Concat(bytes.Repeat([]byte{0xff}, 6), bytes.Repeat(mac, 16))
	if _, err := conn.Write(packet); err != nil {
		conn.Close()
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	s.waking[address] = true
	go s.wake(context.WithoutCancel(r.Context()), conn, packet, address)
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) wake(ctx context.Context, conn net.Conn, packet []byte, address netip.Addr) {
	ctx, cancel := context.WithTimeout(ctx, wakeDuration)
	defer cancel()
	defer conn.Close()
	defer func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		delete(s.waking, address)
	}()

	ticker := time.NewTicker(wakeInterval)
	defer ticker.Stop()

	for {
		attempt, stop := context.WithTimeout(ctx, wakeInterval)
		ssh, err := s.opts.Dial(attempt, "tcp4", netip.AddrPortFrom(address, 22).String())
		stop()
		if err == nil {
			ssh.Close()
		}
		if err == nil || errors.Is(err, syscall.ECONNREFUSED) {
			return
		}

		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			conn.Write(packet)
		}
	}
}
