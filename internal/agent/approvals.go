package agent

import (
	"encoding/json"
	"errors"
	"net/http"

	"github.com/gustaferiksson/fleet/internal/approvals"
	"github.com/gustaferiksson/fleet/internal/keys"
)

const maxNotifyAfter = 3600

func (s *Server) handleApprovals(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read); !ok {
		return
	}
	if s.opts.Approver == nil {
		http.Error(w, "approvals are off", http.StatusNotFound)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(s.opts.Approver.State())
}

func (s *Server) handleAnswer(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Action)
	if !ok {
		return
	}
	if s.opts.Approver == nil {
		http.Error(w, "approvals are off", http.StatusNotFound)
		return
	}

	var answer approvals.Answer
	if json.NewDecoder(r.Body).Decode(&answer) != nil {
		http.Error(w, "invalid answer", http.StatusBadRequest)
		return
	}
	answer.By = key.Label

	err := s.opts.Approver.Answer(r.Context(), answer)
	if errors.Is(err, approvals.ErrGone) {
		http.Error(w, err.Error(), http.StatusConflict)
		return
	}
	if errors.Is(err, approvals.ErrRejected) {
		http.Error(w, err.Error(), http.StatusUnprocessableEntity)
		return
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleApprovalSettings(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Action); !ok {
		return
	}
	if s.opts.Approver == nil {
		http.Error(w, "approvals are off", http.StatusNotFound)
		return
	}

	settings := approvals.Settings{NotifyAfter: -1}
	if json.NewDecoder(r.Body).Decode(&settings) != nil || settings.NotifyAfter < 0 || settings.NotifyAfter > maxNotifyAfter {
		http.Error(w, "notifyAfter must be 0 to 3600 seconds", http.StatusBadRequest)
		return
	}

	if err := s.opts.Approver.Set(settings); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
