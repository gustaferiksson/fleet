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

	Group  string `json:"group,omitempty"`
	Device string `json:"device,omitempty"`
	Quiet  bool   `json:"quiet"`
	Label  string `json:"label"`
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
	if err := readState(path, &st); err != nil {
		return state{}, err
	}

	st.syncHostStates()
	return st, nil
}

func readState(path string, out any) error {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if err := json.Unmarshal(data, out); err != nil {
		return fmt.Errorf("%s: %w", path, err)
	}
	return nil
}

func (st *state) syncHostStates() {
	next := map[string]*hostState{}
	for _, h := range st.Hosts {
		next[h.Name] = cmp.Or(st.HostStates[h.Name], &hostState{})
	}
	st.HostStates = next
}

func (s *Server) saveLocked() error {
	return s.writeState("watch.json", s.state)
}

func (s *Server) writeState(name string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}

	path := filepath.Join(s.opts.StateDir, name)
	if err := os.WriteFile(path+".tmp", data, 0o600); err != nil {
		return err
	}
	return os.Rename(path+".tmp", path)
}
