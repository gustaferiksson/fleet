package agent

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
	enrollmentWindow           = 10 * time.Minute
	maxEnrollmentFails         = 5
	unauthenticatedReadTimeout = 10 * time.Second
)

type enrollment struct {
	token    string
	expires  time.Time
	failures int
}

type enrollRequest struct {
	Token  string   `json:"token"`
	Keyset keys.Set `json:"keyset"`
}

func (s *Server) ControlHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /enroll", s.handleOpenEnrollment)
	mux.HandleFunc("POST /reset-keys", s.handleResetKeys)
	mux.HandleFunc("GET /health", s.handleHealth)
	return mux
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"version": s.opts.Version})
}

func (s *Server) handleOpenEnrollment(w http.ResponseWriter, r *http.Request) {
	token := make([]byte, 16)
	rand.Read(token)

	s.mu.Lock()
	s.enrollment = enrollment{
		token:   base64.RawURLEncoding.EncodeToString(token),
		expires: s.opts.Now().Add(enrollmentWindow),
	}
	query := url.Values{"addr": {s.opts.Listen}, "spki": {s.opts.SPKIID}, "token": {s.enrollment.token}}
	s.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"url": "fleet://enroll?" + query.Encode()})
}

func (s *Server) handleResetKeys(w http.ResponseWriter, r *http.Request) {
	s.mu.Lock()
	err := s.storeKeyset(keys.Set{})
	s.mu.Unlock()

	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	s.handleOpenEnrollment(w, r)
}

func (s *Server) handleEnroll(w http.ResponseWriter, r *http.Request) {
	http.NewResponseController(w).SetReadDeadline(time.Now().Add(unauthenticatedReadTimeout))

	var req enrollRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		http.Error(w, "invalid enrollment: "+err.Error(), http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if s.enrollment.token == "" || !s.opts.Now().Before(s.enrollment.expires) {
		http.Error(w, "enrollment is closed", http.StatusForbidden)
		return
	}

	if subtle.ConstantTimeCompare([]byte(req.Token), []byte(s.enrollment.token)) != 1 {
		s.enrollment.failures++
		if s.enrollment.failures >= maxEnrollmentFails {
			s.enrollment = enrollment{}
		}
		http.Error(w, "invalid enrollment token", http.StatusForbidden)
		return
	}

	if err := keys.AcceptEnrollment(req.Keyset); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	if err := s.storeKeyset(req.Keyset); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	s.enrollment = enrollment{}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]string{"name": s.opts.Name})
}
