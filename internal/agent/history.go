package agent

import (
	"encoding/json"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"time"

	"github.com/gustaferiksson/fleet/internal/approvals"
	"github.com/gustaferiksson/fleet/internal/atomicfile"
	"github.com/gustaferiksson/fleet/internal/keys"
)

const (
	historyFile  = "history.json"
	historyLimit = 300
	historyBytes = 2_000_000
)

type HistoryEntry struct {
	Time    time.Time         `json:"time"`
	Kind    string            `json:"kind"`
	Service string            `json:"service,omitempty"`
	Message string            `json:"message"`
	By      string            `json:"by,omitempty"`
	Dialog  *approvals.Dialog `json:"dialog,omitempty"`
	Answer  string            `json:"answer,omitempty"`
	Ended   time.Time         `json:"ended,omitzero"`
}

type history struct {
	Version string         `json:"version"`
	Entries []HistoryEntry `json:"entries"`
}

func loadHistory(path string) history {
	data, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return history{}
	}

	var past history
	if err == nil {
		err = json.Unmarshal(data, &past)
	}
	if err != nil {
		log.Printf("starting without earlier history: %v", err)
		return history{}
	}
	return past
}

func (s *Server) recordVersion() {
	s.mu.Lock()
	previous := s.history.Version
	s.history.Version = s.opts.Version
	s.mu.Unlock()

	if previous == s.opts.Version {
		return
	}
	if previous == "" {
		s.record()
		return
	}
	s.record(HistoryEntry{Time: s.opts.Now(), Kind: "update", Message: "Fleet updated from " + previous + " to " + s.opts.Version})
}

func (s *Server) recordDialog(closed approvals.Closed) {
	kind := "approval"
	if closed.Dialog.IsReport {
		kind = "report"
	}
	message := closed.Dialog.App
	if len(closed.Dialog.Text) > 0 {
		message = closed.Dialog.Text[0]
	}
	s.record(HistoryEntry{Time: closed.OpenedAt, Kind: kind, Message: message, By: closed.By, Dialog: &closed.Dialog, Answer: closed.Answer, Ended: closed.ClosedAt.UTC().Truncate(time.Second)})
}

func (s *Server) record(entries ...HistoryEntry) {
	s.mu.Lock()
	defer s.mu.Unlock()

	for _, entry := range entries {
		entry.Time = entry.Time.UTC().Truncate(time.Second)
		s.history.Entries = append(s.history.Entries, entry)
	}
	s.history.Entries = slices.Clone(s.history.Entries[max(0, len(s.history.Entries)-historyLimit):])

	data, err := json.Marshal(s.history)
	for err == nil && len(data) > historyBytes {
		s.history.Entries = s.history.Entries[len(s.history.Entries)/2:]
		data, err = json.Marshal(s.history)
	}
	if err == nil {
		err = atomicfile.Write(filepath.Join(s.opts.StateDir, historyFile), data)
	}
	if err != nil {
		log.Printf("saving history: %v", err)
	}
}

func (s *Server) handleHistory(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read); !ok {
		return
	}

	s.mu.Lock()
	entries := append([]HistoryEntry{}, s.history.Entries...)
	s.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(entries)
}
