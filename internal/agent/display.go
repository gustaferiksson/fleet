package agent

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"

	"github.com/gustaferiksson/fleet/internal/desktop"
	"github.com/gustaferiksson/fleet/internal/display"
	"github.com/gustaferiksson/fleet/internal/keys"
)

type Displayer interface {
	Display(ctx context.Context) (display.State, error)
	SetDisplay(ctx context.Context, size display.Size) (display.State, error)
}

func (s *Server) handleDisplay(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read); !ok {
		return
	}
	host, ok := s.opts.Host.(Displayer)
	if !ok {
		http.Error(w, "this host has no desktop", http.StatusNotFound)
		return
	}

	state, err := host.Display(r.Context())
	answerDisplay(w, state, err, http.StatusInternalServerError)
}

func (s *Server) handleSetDisplay(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Action); !ok {
		return
	}
	host, ok := s.opts.Host.(Displayer)
	if !ok {
		http.Error(w, "this host has no desktop", http.StatusNotFound)
		return
	}

	var size display.Size
	if json.NewDecoder(r.Body).Decode(&size) != nil || min(size.Width, size.Height) < 480 || max(size.Width, size.Height) > 7680 {
		http.Error(w, "width and height must be 480 to 7680", http.StatusBadRequest)
		return
	}

	state, err := host.SetDisplay(r.Context(), size)
	answerDisplay(w, state, err, http.StatusConflict)
}

func answerDisplay(w http.ResponseWriter, state display.State, err error, failure int) {
	if errors.Is(err, desktop.ErrLoggedOut) {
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
