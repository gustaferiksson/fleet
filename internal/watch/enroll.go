package watch

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/url"
	"time"

	"github.com/gustaferiksson/fleet/internal/keys"
)

const (
	tokenWindow                = 10 * time.Minute
	maxTokenFailures           = 5
	unauthenticatedReadTimeout = 10 * time.Second
)

type window struct {
	token    string
	expires  time.Time
	failures int
}

func (w *window) admit(token string, now time.Time) bool {
	if w.token == "" || !now.Before(w.expires) {
		return false
	}
	if subtle.ConstantTimeCompare([]byte(token), []byte(w.token)) == 1 {
		return true
	}

	w.failures++
	if w.failures >= maxTokenFailures {
		*w = window{}
	}
	return false
}

func (s *Server) ControlHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /enroll", s.handleOpenEnrollment)
	mux.HandleFunc("GET /health", s.handleControlHealth)
	return mux
}

func (s *Server) handleControlHealth(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"version": s.opts.Version})
}

func (s *Server) handleOpenEnrollment(w http.ResponseWriter, r *http.Request) {
	token := make([]byte, 16)
	rand.Read(token)

	s.mu.Lock()
	s.enrollment = window{token: base64.RawURLEncoding.EncodeToString(token), expires: s.opts.Now().Add(tokenWindow)}
	query := url.Values{"addr": {s.opts.Listen}, "spki": {s.spkiID}, "token": {s.enrollment.token}, "kind": {"watcher"}}
	s.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"url": "fleet://enroll?" + query.Encode()})
}

func (s *Server) handleEnroll(w http.ResponseWriter, r *http.Request) {
	http.NewResponseController(w).SetReadDeadline(time.Now().Add(unauthenticatedReadTimeout))

	var req struct {
		Token  string   `json:"token"`
		Keyset keys.Set `json:"keyset"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		http.Error(w, "invalid enrollment: "+err.Error(), http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if !s.enrollment.admit(req.Token, s.opts.Now()) {
		http.Error(w, "enrollment is closed or the token is wrong", http.StatusForbidden)
		return
	}

	if err := keys.AcceptEnrollment(req.Keyset); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	if err := s.storeKeysetLocked(req.Keyset); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	s.enrollment = window{}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{"name": s.opts.Name, "key": s.statusID})
}
