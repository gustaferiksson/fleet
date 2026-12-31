package agent

import (
	"context"
	"encoding/json"
	"net/http"

	"github.com/gustaferiksson/fleet/internal/keys"
)

const maxAwakeSeconds = 3600

type Awaker interface {
	KeepAwake(ctx context.Context, seconds int) error
}

func (s *Server) handleAwake(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Action); !ok {
		return
	}
	host, ok := s.opts.Host.(Awaker)
	if !ok {
		http.Error(w, "only a Mac can be kept awake", http.StatusNotFound)
		return
	}

	var req struct {
		Seconds int `json:"seconds"`
	}
	if json.NewDecoder(r.Body).Decode(&req) != nil || req.Seconds < 1 || req.Seconds > maxAwakeSeconds {
		http.Error(w, "seconds must be 1 to 3600", http.StatusBadRequest)
		return
	}

	if err := host.KeepAwake(context.WithoutCancel(r.Context()), req.Seconds); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
