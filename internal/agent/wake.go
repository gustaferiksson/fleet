package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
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
	if _, err := lan.Broadcast(req.Address); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	address := req.Address.Addr()

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.waking[address] {
		w.WriteHeader(http.StatusNoContent)
		return
	}

	conn, err := lan.Connect(r.Context(), s.opts.Dial, req.Address)
	if err != nil {
		http.Error(w, err.Error(), http.StatusConflict)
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
