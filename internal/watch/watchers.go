package watch

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"math"
	"net/http"
	"slices"
	"strconv"
	"sync"
	"time"

	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/sign"
)

const (
	watcherInterval = 60 * time.Second
	takeoverGrace   = 3 * time.Minute
	senderTimeout   = 5 * time.Minute
)

type health struct {
	Name          string    `json:"name"`
	Primary       bool      `json:"primary"`
	LastPoll      time.Time `json:"lastPoll,omitzero"`
	Push          *bool     `json:"push"`
	SenderSeen    *uint32   `json:"senderSeen"`
	KeysetVersion int       `json:"keysetVersion"`
	WatchersTime  int64     `json:"watchersTime"`
	HostsTime     int64     `json:"hostsTime"`
	NeedsUnlock   []string  `json:"needsUnlock,omitempty"`
}

type watcherState struct {
	hostState

	health     *health
	senderSeen time.Time
}

type heldEvent struct {
	Event   Event     `json:"event"`
	At      time.Time `json:"at"`
	Watcher string    `json:"watcher,omitempty"`
}

func (s *Server) CheckWatchers(ctx context.Context) {
	s.mu.Lock()
	now := s.opts.Now()
	peers := slices.Concat(s.peersLocked())
	s.mu.Unlock()

	answers := make([]*health, len(peers))
	var wg sync.WaitGroup
	for i, peer := range peers {
		wg.Go(func() { answers[i] = s.fetchHealth(ctx, peer) })
	}
	wg.Wait()

	s.mu.Lock()
	for i, peer := range peers {
		s.observeWatcherLocked(peer, answers[i], now)
	}
	events := s.releaseLocked(now)
	if err := s.saveLocked(); err != nil {
		log.Printf("saving watch state: %v", err)
	}
	s.mu.Unlock()

	s.notify(ctx, events)
	for i, peer := range peers {
		if answers[i] != nil {
			s.catchUp(ctx, peer, *answers[i])
		}
	}
}

func (s *Server) healthLocked() health {
	before, _ := s.peersLocked()
	_, isMember := s.state.Keyset.Find(s.statusID.ID)
	senderSeen := s.opts.Now().Sub(s.state.SenderSeen)
	if s.sending {
		senderSeen = 0
	}

	var needsUnlock []string
	for _, host := range s.state.Hosts {
		if s.state.HostStates[host.Name].isLocked() {
			needsUnlock = append(needsUnlock, host.SPKI)
		}
	}

	return health{
		Name:          s.opts.Name,
		Primary:       len(before) == 0,
		LastPoll:      s.lastPoll,
		Push:          new(s.push != nil && isMember),
		SenderSeen:    new(uint32(max(0, math.Ceil(senderSeen.Seconds())))),
		KeysetVersion: s.state.Keyset.Version,
		WatchersTime:  cmp.Or(s.state.WatchersRequest, &signedRequest{}).Time,
		HostsTime:     cmp.Or(s.state.HostsRequest, &signedRequest{}).Time,
		NeedsUnlock:   needsUnlock,
	}
}

func (s *Server) fetchHealth(ctx context.Context, peer Peer) *health {
	var answer health
	if err := s.call(ctx, http.MethodGet, peer, "/health", nil, &answer); err != nil {
		log.Printf("watcher %s: %v", peer.Name, err)
		return nil
	}

	// A watcher from before senderSeen always sends when it is the primary.
	if answer.SenderSeen == nil && answer.Primary {
		answer.SenderSeen = new(uint32(0))
	}
	return &answer
}

func (s *Server) peersLocked() (before, after []Peer) {
	place := slices.IndexFunc(s.state.Watchers, func(p Peer) bool { return p.SPKI == s.spkiID })
	if place >= 0 {
		return s.state.Watchers[:place], s.state.Watchers[place+1:]
	}
	if s.opts.Primary != nil {
		return []Peer{*s.opts.Primary}, nil
	}
	return nil, nil
}

func (s *Server) aheadLocked() []Peer {
	before, after := s.peersLocked()
	isMute := func(p Peer) bool {
		answer := s.state.WatcherStates[p.SPKI].health
		return answer != nil && answer.Push != nil && !*answer.Push
	}

	if s.push == nil {
		return slices.Concat(before, slices.DeleteFunc(slices.Clone(after), isMute))
	}
	return slices.DeleteFunc(slices.Clone(before), isMute)
}

func (s *Server) syncWatcherStatesLocked() {
	now := s.opts.Now()
	states := map[string]*watcherState{}
	for _, peer := range slices.Concat(s.peersLocked()) {
		states[peer.SPKI] = cmp.Or(s.state.WatcherStates[peer.SPKI], &watcherState{hostState: hostState{LastSeen: now}})
	}
	s.state.WatcherStates = states

	if s.sending {
		s.state.SenderSeen = now
		s.sending = len(s.aheadLocked()) == 0
	}
}

func (s *Server) observeWatcherLocked(peer Peer, answer *health, now time.Time) {
	st := s.state.WatcherStates[peer.SPKI]
	if st == nil {
		return
	}

	var events []Event
	if answer == nil {
		events = st.fail(peer.Name, WatcherUnreachable, now)
	} else {
		events = st.succeed(peer.Name, WatcherUnreachable, now)
		st.health = answer
	}
	if answer != nil && answer.SenderSeen != nil {
		st.senderSeen = now.Add(-time.Duration(*answer.SenderSeen) * time.Second)
	}

	for _, event := range events {
		s.state.Held = append(s.state.Held, heldEvent{Event: event, At: now, Watcher: peer.SPKI})
	}
}

func (s *Server) releaseLocked(now time.Time) []Event {
	ahead := s.aheadLocked()
	isAnswering := false
	for _, peer := range ahead {
		st := s.state.WatcherStates[peer.SPKI]
		isAnswering = isAnswering || now.Sub(st.LastSeen) < takeoverGrace
		if st.senderSeen.After(s.state.SenderSeen) {
			s.state.SenderSeen = st.senderSeen
		}
	}
	s.sending = !isAnswering || now.Sub(s.state.SenderSeen) >= time.Duration(len(ahead))*senderTimeout

	var due []Event
	var held []heldEvent
	for _, h := range s.state.Held {
		send, keep := s.sending, !h.At.Before(s.state.SenderSeen)
		if h.Watcher != "" {
			send, keep = s.reportsLocked(ahead, h, now)
		}

		if send {
			due = append(due, h.Event)
		} else if keep {
			held = append(held, h)
		}
	}
	s.state.Held = held
	return due
}

func (s *Server) reportsLocked(ahead []Peer, h heldEvent, now time.Time) (send, keep bool) {
	send, keep = true, true
	listed := cmp.Or(s.state.WatchersRequest, &signedRequest{}).Time
	for _, peer := range ahead {
		st := s.state.WatcherStates[peer.SPKI]
		if peer.SPKI == h.Watcher || st.health != nil && st.health.WatchersTime < listed {
			continue
		}

		send = send && st.Failures >= unreachableAfter
		keep = keep && (st.Failures > 0 || now.Sub(h.At) < 2*watcherInterval)
	}
	return send, keep
}

func (s *Server) catchUp(ctx context.Context, peer Peer, theirs health) {
	s.mu.Lock()
	ours := s.healthLocked()
	s.mu.Unlock()

	if theirs.KeysetVersion > ours.KeysetVersion {
		if err := s.fetchKeyset(ctx, peer); err != nil {
			log.Printf("key set v%d from watcher %s: %v", theirs.KeysetVersion, peer.Name, err)
		}
	}
	if theirs.WatchersTime > ours.WatchersTime {
		if err := s.fetchList(ctx, peer, "/watchers"); err != nil {
			log.Printf("watcher list from watcher %s: %v", peer.Name, err)
		}
	}
	if theirs.HostsTime > ours.HostsTime {
		if err := s.fetchList(ctx, peer, "/hosts"); err != nil {
			log.Printf("host list from watcher %s: %v", peer.Name, err)
		}
	}
}

func (s *Server) fetchKeyset(ctx context.Context, peer Peer) error {
	var next keys.Set
	if err := s.call(ctx, http.MethodGet, peer, "/keyset", nil, &next); err != nil {
		return err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if err := keys.Accept(s.state.Keyset, next); err != nil {
		return err
	}
	return s.storeKeysetLocked(next)
}

func (s *Server) fetchList(ctx context.Context, peer Peer, path string) error {
	var signed signedRequest
	if err := s.call(ctx, http.MethodGet, peer, path+"/signed", nil, &signed); err != nil {
		return err
	}

	var peers []Peer
	if err := json.Unmarshal(signed.Body, &peers); err != nil {
		return err
	}
	if err := validatePeers(peers); err != nil {
		return err
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if err := s.verifyListLocked(path, signed, peers); err != nil {
		return err
	}

	// Apps from before the watcher list only take a host list that was signed for the watcher they ask.
	if current := s.state.HostsRequest; path == "/hosts" && current != nil && bytes.Equal(current.Body, signed.Body) {
		if signer, found := s.state.Keyset.Find(current.Key); found && signer.Role == keys.Action {
			return nil
		}
	}
	return s.storeListLocked(path, &signed, peers)
}

func (s *Server) verifyListLocked(path string, signed signedRequest, peers []Peer) error {
	signer, found := s.state.Keyset.Find(signed.Key)
	if !found || signer.Role != keys.Action {
		return errors.New("not signed by a known action key")
	}
	message := sign.Message(signed.Target, http.MethodPut, path, strconv.FormatInt(signed.Time, 10), signed.Nonce, signed.Body)
	if err := signer.Verify(message, signed.Signature); err != nil {
		return err
	}

	if current := s.listLocked(path); current != nil && signed.Time <= current.Time {
		return errors.New("not newer than the current one")
	}
	if now := s.opts.Now(); time.Unix(signed.Time, 0).After(now.Add(sign.MaxSkew)) {
		return fmt.Errorf("signed more than %s ahead of this clock (%d)", sign.MaxSkew, now.Unix())
	}

	before, after := s.peersLocked()
	known := slices.Concat([]Peer{{SPKI: s.spkiID}}, before, after)
	if path == "/watchers" && slices.ContainsFunc(peers, func(p Peer) bool { return p.SPKI == s.spkiID }) {
		known = append(known, peers...)
	}
	if !slices.ContainsFunc(known, func(p Peer) bool { return p.SPKI == signed.Target }) {
		return errors.New("signed for a watcher that is not in the list")
	}
	return nil
}
