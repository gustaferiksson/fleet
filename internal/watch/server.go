package watch

import (
	"cmp"
	"context"
	"crypto/ecdsa"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/gustaferiksson/fleet/internal/apns"
	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/lan"
	"github.com/gustaferiksson/fleet/internal/sign"
)

type Pusher interface {
	Send(ctx context.Context, environment, token string, n apns.Notification) error
}

type Server struct {
	opts      Options
	spkiID    string
	statusKey *ecdsa.PrivateKey
	statusID  keys.Key
	verifier  *sign.Verifier
	push      Pusher

	hostsChanged    chan struct{}
	watchersChanged chan struct{}

	mu         sync.Mutex
	state      state
	lastPoll   time.Time
	sending    bool
	passing    map[netip.Addr]bool
	history    []HistoryEntry
	enrollment window
}

type hostView struct {
	Peer
	State    string    `json:"state"`
	LastSeen time.Time `json:"lastSeen,omitzero"`
	Alerts   []Alert   `json:"alerts"`
}

func NewServer(opts Options, spkiID string, push Pusher) (*Server, error) {
	if opts.Now == nil {
		opts.Now = time.Now
	}

	statusKey, err := loadOrCreateKey(filepath.Join(opts.StateDir, "watch-key.pem"))
	if err != nil {
		return nil, err
	}

	spki, err := x509.MarshalPKIXPublicKey(&statusKey.PublicKey)
	if err != nil {
		return nil, err
	}

	st, err := loadState(filepath.Join(opts.StateDir, "watch.json"))
	if err != nil {
		return nil, err
	}

	var history []HistoryEntry
	if err := readState(filepath.Join(opts.StateDir, historyFile), &history); err != nil {
		log.Printf("starting with an empty history: %v", err)
		history = nil
	}

	// Lists stored before watchers passed them on were always signed for this one.
	if st.HostsRequest != nil {
		st.HostsRequest.Target = cmp.Or(st.HostsRequest.Target, spkiID)
	}
	st.SenderSeen = cmp.Or(st.SenderSeen, opts.Now())

	server := &Server{
		opts:      opts,
		spkiID:    spkiID,
		statusKey: statusKey,
		statusID:  keys.Key{ID: keys.ID(spki), SPKI: base64.StdEncoding.EncodeToString(spki), Role: keys.Status, Label: opts.Name + " watcher"},
		verifier:  sign.NewVerifier(spkiID, opts.Now),
		push:      push,
		state:     st,
		history:   history,
		passing:   map[netip.Addr]bool{},

		hostsChanged:    make(chan struct{}, 1),
		watchersChanged: make(chan struct{}, 1),
	}
	server.syncWatcherStatesLocked()
	server.sending = len(server.aheadLocked()) == 0
	return server, nil
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", s.handleHealth)
	mux.HandleFunc("GET /hosts", s.handleHosts)
	mux.HandleFunc("PUT /hosts", s.handlePutList)
	mux.HandleFunc("GET /hosts/signed", s.handleSignedList)
	mux.HandleFunc("PUT /watchers", s.handlePutList)
	mux.HandleFunc("GET /watchers/signed", s.handleSignedList)
	mux.HandleFunc("GET /history", s.handleHistory)
	mux.HandleFunc("POST /ssh", s.handleSSH)
	mux.HandleFunc("GET /keyset", s.handleKeyset)
	mux.HandleFunc("PUT /keyset", s.handlePutKeyset)
	mux.HandleFunc("POST /devices", s.handleDevice)
	mux.HandleFunc("POST /enroll", s.handleEnroll)
	return mux
}

func (s *Server) currentKeyset() keys.Set {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.state.Keyset
}

func (s *Server) authorize(w http.ResponseWriter, r *http.Request, roles ...keys.Role) (keys.Key, bool) {
	key, err := s.verifier.Verify(w, r, s.currentKeyset, roles...)
	if errors.Is(err, sign.ErrRole) {
		http.Error(w, err.Error(), http.StatusForbidden)
		return keys.Key{}, false
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusUnauthorized)
		return keys.Key{}, false
	}
	return key, true
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Status, keys.Read); !ok {
		return
	}

	s.mu.Lock()
	health := s.healthLocked()
	s.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(health)
}

func (s *Server) handleHosts(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read); !ok {
		return
	}

	s.mu.Lock()
	now := s.opts.Now()
	views := []hostView{}
	for _, h := range s.state.Hosts {
		st := s.state.HostStates[h.Name]
		view := hostView{Peer: h, State: st.overall(now), LastSeen: st.LastSeen, Alerts: append([]Alert{}, st.Alerts...)}
		if h.Quiet && view.State == "unreachable" && !st.isLocked() {
			view.State = "asleep"
			view.Alerts = slices.DeleteFunc(view.Alerts, func(a Alert) bool { return a.Kind == Unreachable })
		}
		views = append(views, view)
	}
	s.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(views)
}

func (s *Server) handlePutList(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Action)
	if !ok {
		return
	}

	body, bodyErr := io.ReadAll(r.Body)
	signedAt, timeErr := strconv.ParseInt(r.Header.Get("Fleet-Time"), 10, 64)
	var peers []Peer
	if err := cmp.Or(bodyErr, timeErr, json.Unmarshal(body, &peers)); err != nil {
		http.Error(w, "invalid list: "+err.Error(), http.StatusBadRequest)
		return
	}
	if err := validatePeers(peers); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if current := s.listLocked(r.URL.Path); current != nil && signedAt < current.Time {
		http.Error(w, "this watcher already has a newer list", http.StatusConflict)
		return
	}

	signed := &signedRequest{Target: s.spkiID, Key: key.ID, Time: signedAt, Nonce: r.Header.Get("Fleet-Nonce"), Signature: r.Header.Get("Fleet-Signature"), Body: body}
	if err := s.storeListLocked(r.URL.Path, signed, peers); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) listLocked(path string) *signedRequest {
	if path == "/watchers" {
		return s.state.WatchersRequest
	}
	return s.state.HostsRequest
}

func (s *Server) storeListLocked(path string, signed *signedRequest, peers []Peer) error {
	changed := s.hostsChanged
	if path == "/watchers" {
		isSame := s.state.WatchersRequest != nil && slices.Equal(peers, s.state.Watchers)
		s.state.Watchers, s.state.WatchersRequest = peers, signed
		changed = nil
		if !isSame {
			s.syncWatcherStatesLocked()
			changed = s.watchersChanged
		}
	} else {
		s.state.Hosts, s.state.HostsRequest = peers, signed
		s.state.syncHostStates()
	}
	if err := s.saveLocked(); err != nil {
		return err
	}

	select {
	case changed <- struct{}{}:
	default:
	}
	return nil
}

func (s *Server) handleSignedList(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read, keys.Status); !ok {
		return
	}

	s.mu.Lock()
	signed := s.listLocked(strings.TrimSuffix(r.URL.Path, "/signed"))
	s.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(signed)
}

func validatePeers(hosts []Peer) error {
	seen := map[string]bool{}
	for _, h := range hosts {
		if h.Name == "" || strings.ContainsRune(h.Name, '/') || strings.ContainsFunc(h.Name, unicode.IsControl) {
			return fmt.Errorf("host name %q is empty or has a slash or control characters", h.Name)
		}
		if seen[h.Name] {
			return fmt.Errorf("host %s is listed twice", h.Name)
		}
		seen[h.Name] = true

		if strings.ContainsFunc(h.Group+h.Device+h.Label, unicode.IsControl) {
			return fmt.Errorf("host %s: group, device and label must not have control characters", h.Name)
		}

		if _, _, err := net.SplitHostPort(h.Addr); err != nil {
			return fmt.Errorf("host %s: %w", h.Name, err)
		}
		if raw, err := base64.RawURLEncoding.DecodeString(h.SPKI); err != nil || len(raw) != 32 {
			return fmt.Errorf("host %s: spki must be a base64url SHA-256", h.Name)
		}
		if _, err := lan.Broadcast(h.Unlock.Address); h.Unlock.Address.IsValid() && err != nil {
			return fmt.Errorf("host %s: unlock %w", h.Name, err)
		}
	}
	return nil
}

func (s *Server) handleKeyset(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read, keys.Status); !ok {
		return
	}

	s.mu.Lock()
	keyset := s.state.Keyset
	s.mu.Unlock()

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(keyset)
}

func (s *Server) handlePutKeyset(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read, keys.Action); !ok {
		return
	}

	var next keys.Set
	if err := json.NewDecoder(r.Body).Decode(&next); err != nil {
		http.Error(w, "invalid key set: "+err.Error(), http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if err := keys.Accept(s.state.Keyset, next); err != nil {
		http.Error(w, err.Error(), http.StatusConflict)
		return
	}

	if err := s.storeKeysetLocked(next); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) storeKeysetLocked(next keys.Set) error {
	previousKeyset, previousDevices := s.state.Keyset, s.state.Devices
	_, wasMember := previousKeyset.Find(s.statusID.ID)
	_, isMember := next.Find(s.statusID.ID)

	s.state.Keyset = next
	s.state.Devices = slices.DeleteFunc(slices.Clone(s.state.Devices), func(d Device) bool {
		_, found := next.Find(d.KeyID)
		return !found || wasMember && !isMember
	})
	if err := s.saveLocked(); err != nil {
		s.state.Keyset, s.state.Devices = previousKeyset, previousDevices
		return err
	}
	return nil
}

func (s *Server) handleDevice(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Read)
	if !ok {
		return
	}

	var device Device
	if err := json.NewDecoder(r.Body).Decode(&device); err != nil {
		http.Error(w, "invalid device: "+err.Error(), http.StatusBadRequest)
		return
	}
	if raw, err := hex.DecodeString(device.Token); err != nil || len(raw) < 32 || len(raw) > 100 {
		http.Error(w, "token must be an APNs device token in hex", http.StatusBadRequest)
		return
	}
	if device.Environment != apns.Sandbox && device.Environment != apns.Production {
		http.Error(w, "environment must be sandbox or production", http.StatusBadRequest)
		return
	}

	device.KeyID = key.ID

	s.mu.Lock()
	defer s.mu.Unlock()

	devices := slices.DeleteFunc(slices.Clone(s.state.Devices), func(d Device) bool { return d.Token == device.Token })
	previous := s.state.Devices
	s.state.Devices = append(devices, device)
	if err := s.saveLocked(); err != nil {
		s.state.Devices = previous
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
