package agent

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"

	"github.com/gustaferiksson/fleet/internal/amped"
	"github.com/gustaferiksson/fleet/internal/desktop"
	"github.com/gustaferiksson/fleet/internal/keys"
)

type Amper interface {
	Amped(ctx context.Context) (amped.State, error)
	SetAmped(ctx context.Context, setting string, on bool) (amped.State, error)
}

func (s *Server) handleAmped(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read); !ok {
		return
	}
	host, ok := s.opts.Host.(Amper)
	if !ok {
		http.Error(w, "Amped needs a Mac", http.StatusNotFound)
		return
	}

	state, err := host.Amped(r.Context())
	answerAmped(w, state, err, http.StatusInternalServerError)
}

func (s *Server) handleSetAmped(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Action)
	if !ok {
		return
	}
	host, ok := s.opts.Host.(Amper)
	if !ok {
		http.Error(w, "Amped needs a Mac", http.StatusNotFound)
		return
	}

	var change struct {
		KeepAwake *bool `json:"keepAwake"`
		LidClosed *bool `json:"lidClosed"`
	}
	if json.NewDecoder(r.Body).Decode(&change) != nil || (change.KeepAwake == nil) == (change.LidClosed == nil) {
		http.Error(w, "set either keepAwake or lidClosed", http.StatusBadRequest)
		return
	}

	setting, title, on := "awake", "Keep Awake", change.KeepAwake
	if on == nil {
		setting, title, on = "lid", "Keep Running While Locked", change.LidClosed
	}
	state, err := host.SetAmped(r.Context(), setting, *on)
	if err == nil {
		message := title + " turned off"
		if *on {
			message = title + " turned on"
		}
		s.record(HistoryEntry{Time: s.opts.Now(), Kind: "amped", Message: message, By: key.Label})
	}
	answerAmped(w, state, err, http.StatusConflict)
}

func answerAmped(w http.ResponseWriter, state amped.State, err error, failure int) {
	if errors.Is(err, desktop.ErrLoggedOut) || errors.Is(err, amped.ErrMissing) {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	if err != nil {
		http.Error(w, err.Error(), failure)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(state)
}
