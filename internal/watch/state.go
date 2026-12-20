package watch

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/gustaferiksson/fleet/internal/keys"
)

type Peer struct {
	Name string `json:"name"`
	Addr string `json:"addr"`
	SPKI string `json:"spki"`
}

type Device struct {
	Token       string `json:"token"`
	Environment string `json:"environment"`
	KeyID       string `json:"keyId"`
}

type state struct {
	Hosts      []Peer                `json:"hosts"`
	Keyset     keys.Set              `json:"keyset"`
	Devices    []Device              `json:"devices"`
	HostStates map[string]*hostState `json:"hostStates"`
}

func loadState(path string) (state, error) {
	var st state
	data, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return state{}, err
	}
	if err == nil {
		if err := json.Unmarshal(data, &st); err != nil {
			return state{}, fmt.Errorf("%s: %w", path, err)
		}
	}

	st.syncHostStates()
	return st, nil
}

func (st *state) syncHostStates() {
	next := map[string]*hostState{}
	for _, h := range st.Hosts {
		next[h.Name] = cmp.Or(st.HostStates[h.Name], &hostState{})
	}
	st.HostStates = next
}

func (s *Server) saveLocked() error {
	data, err := json.Marshal(s.state)
	if err != nil {
		return err
	}

	path := filepath.Join(s.opts.StateDir, "watch.json")
	if err := os.WriteFile(path+".tmp", data, 0o600); err != nil {
		return err
	}
	return os.Rename(path+".tmp", path)
}
