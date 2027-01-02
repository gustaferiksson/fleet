package watch

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/gustaferiksson/fleet/internal/atomicfile"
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
	Unlock Unlock `json:"unlock,omitzero"`
}

type Device struct {
	Token       string `json:"token"`
	Environment string `json:"environment"`
	KeyID       string `json:"keyId"`
	// Set when the app runs on one of the hosts.
	Host string `json:"host,omitempty"`
}

type state struct {
	Hosts           []Peer                   `json:"hosts"`
	HostsRequest    *signedRequest           `json:"hostsRequest,omitempty"`
	Watchers        []Peer                   `json:"watchers,omitempty"`
	WatchersRequest *signedRequest           `json:"watchersRequest,omitempty"`
	Keyset          keys.Set                 `json:"keyset"`
	Devices         []Device                 `json:"devices"`
	HostStates      map[string]*hostState    `json:"hostStates"`
	WatcherStates   map[string]*watcherState `json:"watcherStates,omitempty"`
	SenderSeen      time.Time                `json:"senderSeen,omitzero"`
	Held            []heldEvent              `json:"held,omitempty"`
}

// Apps and other watchers check the action key's signature themselves, so a watcher cannot swap in a host of its own.
type signedRequest struct {
	Target    string `json:"target"`
	Key       string `json:"key"`
	Time      int64  `json:"time"`
	Nonce     string `json:"nonce"`
	Signature string `json:"signature"`
	Body      []byte `json:"body"`
}

func loadState(path string) (state, error) {
	var st state
	if err := readState(path, &st); err != nil {
		return state{}, err
	}

	// A version that did not know every field of the list stored the hosts without them.
	var hosts []Peer
	if st.HostsRequest != nil && json.Unmarshal(st.HostsRequest.Body, &hosts) == nil && validatePeers(hosts) == nil {
		st.Hosts = hosts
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

	return atomicfile.Write(filepath.Join(s.opts.StateDir, name), data)
}
