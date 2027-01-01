package agent

import (
	"context"
	"encoding/json"
	"log"
	"net/http"
	"slices"
	"strings"

	"github.com/gustaferiksson/fleet/internal/keys"
)

var (
	ProtectedNames    = []string{"sshd", "ssh", "com.openssh.sshd", "dbus", "dbus-broker", "polkit", "networkmanager", "debug-shell", "rescue", "emergency"}
	ProtectedVPNs     = []string{"tailscale", "zerotier", "netbird"}
	ProtectedPrefixes = []string{"fleet-", "dev.gustaf.fleet.", "systemd-"}
)

func (s *Server) handleRestart(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Action)
	if !ok {
		return
	}

	var req struct {
		Service string `json:"service"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, "invalid restart: "+err.Error(), http.StatusBadRequest)
		return
	}

	if protected(req.Service) {
		http.Error(w, "protected service", http.StatusForbidden)
		return
	}

	services, err := s.opts.Host.Services(r.Context())
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	if !slices.ContainsFunc(services, func(svc Service) bool { return svc.ID == req.Service }) {
		http.Error(w, "unknown service", http.StatusNotFound)
		return
	}

	entry := HistoryEntry{Time: s.opts.Now(), Kind: "restart", Service: req.Service, Message: req.Service + " restarted", By: key.Label}
	if err := s.opts.Host.Restart(r.Context(), req.Service); err != nil {
		entry.Message = req.Service + " could not be restarted"
		s.record(entry)
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	s.record(entry)
	w.WriteHeader(http.StatusNoContent)
}

func protected(id string) bool {
	unit, isUnit := strings.CutSuffix(id, ".service")
	if isUnit && strings.Contains(unit, "@") {
		return true
	}

	name := strings.ToLower(unit)
	if slices.Contains(ProtectedNames, name) {
		return true
	}
	if slices.ContainsFunc(ProtectedPrefixes, func(prefix string) bool { return strings.HasPrefix(name, prefix) }) {
		return true
	}
	return slices.ContainsFunc(ProtectedVPNs, func(vpn string) bool { return strings.Contains(name, vpn) })
}

func (s *Server) handleReboot(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Action)
	if !ok {
		return
	}

	w.WriteHeader(http.StatusAccepted)
	http.NewResponseController(w).Flush()

	s.record(HistoryEntry{Time: s.opts.Now(), Kind: "reboot", Message: "Reboot started", By: key.Label})
	s.announceShutdown()
	if err := s.opts.Host.Reboot(context.WithoutCancel(r.Context())); err != nil {
		log.Printf("reboot: %v", err)
	}
}
