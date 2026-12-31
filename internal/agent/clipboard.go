package agent

import (
	"context"
	"encoding/json"
	"iter"
	"net/http"

	"github.com/gustaferiksson/fleet/internal/clipboard"
	"github.com/gustaferiksson/fleet/internal/keys"
)

type Clipboarder interface {
	Clipboard(ctx context.Context) iter.Seq2[clipboard.Change, error]
	SetClipboard(ctx context.Context, text string) error
}

func (s *Server) handleClipboard(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Action)
	if !ok {
		return
	}
	host, ok := s.opts.Host.(Clipboarder)
	if !ok {
		http.Error(w, "this host has no desktop", http.StatusNotFound)
		return
	}

	ctx, end, ok := s.openFollow(r.Context(), key)
	if !ok {
		http.Error(w, "too many follows", http.StatusTooManyRequests)
		return
	}
	defer end()
	stream(w, "clipboard", host.Clipboard(ctx), true)
}

func (s *Server) handleSetClipboard(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Action); !ok {
		return
	}
	host, ok := s.opts.Host.(Clipboarder)
	if !ok {
		http.Error(w, "this host has no desktop", http.StatusNotFound)
		return
	}

	var change clipboard.Change
	if json.NewDecoder(r.Body).Decode(&change) != nil || change.Text == "" {
		http.Error(w, "text is missing", http.StatusBadRequest)
		return
	}
	if err := host.SetClipboard(r.Context(), change.Text); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
