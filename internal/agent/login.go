package agent

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"

	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/login"
)

type Loginer interface {
	Login(ctx context.Context, username, password string) error
}

func (s *Server) handleLogin(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Action)
	if !ok {
		return
	}
	host, ok := s.opts.Host.(Loginer)
	if !ok {
		http.Error(w, "this host has no login window", http.StatusNotFound)
		return
	}

	var account struct {
		Username string `json:"username"`
		Password string `json:"password"`
	}
	if json.NewDecoder(r.Body).Decode(&account) != nil || account.Username == "" || account.Password == "" {
		http.Error(w, "username and password are needed", http.StatusBadRequest)
		return
	}

	err := host.Login(r.Context(), account.Username, account.Password)
	if errors.Is(err, login.ErrRejected) {
		http.Error(w, err.Error(), http.StatusUnprocessableEntity)
		return
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusConflict)
		return
	}
	s.record(HistoryEntry{Time: s.opts.Now(), Kind: "login", Message: "Logged in", By: key.Label})
	w.WriteHeader(http.StatusNoContent)
}
