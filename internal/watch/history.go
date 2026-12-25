package watch

import (
	"encoding/json"
	"log"
	"net/http"
	"slices"
	"time"

	"github.com/gustaferiksson/fleet/internal/keys"
)

const (
	historyFile  = "watch-history.json"
	historyLimit = 500
)

type HistoryEntry struct {
	Time     time.Time `json:"time"`
	Host     string    `json:"host"`
	Kind     Kind      `json:"kind"`
	Service  string    `json:"service,omitempty"`
	Message  string    `json:"message"`
	Resolved bool      `json:"resolved"`
	Since    time.Time `json:"since"`
}

func (s *Server) record(events []Event) {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := s.opts.Now()
	for _, event := range events {
		s.history = append(s.history, HistoryEntry{
			Time:     now,
			Host:     event.Host,
			Kind:     event.Alert.Kind,
			Service:  event.Alert.Service,
			Message:  event.notification().Body,
			Resolved: event.Resolved,
			Since:    event.Alert.Since,
		})
	}
	s.history = slices.Clone(s.history[max(0, len(s.history)-historyLimit):])

	if err := s.writeState(historyFile, s.history); err != nil {
		log.Printf("saving watch history: %v", err)
	}
}

func (s *Server) handleHistory(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read); !ok {
		return
	}

	s.mu.Lock()
	history := append([]HistoryEntry{}, s.history...)
	s.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(history)
}
