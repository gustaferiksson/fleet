package agent

import (
	"context"
	"encoding/json"
	"errors"
	"iter"
	"log"
	"maps"
	"net/http"
	"slices"
	"time"

	"github.com/gustaferiksson/fleet/internal/keys"
)

const maxStreams = 4

const shutdownGrace = 2 * time.Second

var (
	heartbeatInterval = 30 * time.Second
	snapshotInterval  = 10 * time.Minute
)

type eventStream struct {
	key      keys.Key
	cancel   context.CancelFunc
	shutdown chan struct{}
	ended    chan struct{}
}

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Read, keys.Status)
	if !ok {
		return
	}

	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	stream := &eventStream{key: key, cancel: cancel, shutdown: make(chan struct{}), ended: make(chan struct{})}
	if !s.openStream(key.ID, stream) {
		http.Error(w, "too many event streams", http.StatusTooManyRequests)
		return
	}
	defer close(stream.ended)
	defer func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.streams[key.ID] == stream {
			delete(s.streams, key.ID)
		}
	}()

	changes := make(chan []Service)
	watchErr := make(chan error, 1)
	go func() { watchErr <- forward(ctx, s.opts.Host.WatchServices(ctx), changes) }()

	var services []Service
	select {
	case services = <-changes:
	case err := <-watchErr:
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	case <-ctx.Done():
		return
	case <-stream.shutdown:
		return
	}

	w.Header().Set("Content-Type", "application/x-ndjson")
	encoder := json.NewEncoder(w)
	flusher := http.NewResponseController(w)
	send := func(event Event) bool {
		event.Time = s.opts.Now()
		return encoder.Encode(event) == nil && flusher.Flush() == nil
	}
	snapshot := func(services []Service) bool {
		status, err := s.status(ctx, services)
		if err != nil {
			log.Printf("events snapshot: %v", err)
			return false
		}
		return send(Event{Event: "snapshot", Status: &status})
	}

	approvalsChanged := func() <-chan struct{} {
		if s.opts.Approver == nil {
			return nil
		}
		return s.opts.Approver.Changed()
	}

	approvals := approvalsChanged()
	if !snapshot(services) {
		return
	}

	heartbeat := time.NewTicker(heartbeatInterval)
	defer heartbeat.Stop()
	resend := time.NewTicker(snapshotInterval)
	defer resend.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-stream.shutdown:
			send(Event{Event: "shutdown"})
			return
		case err := <-watchErr:
			log.Printf("events: %v", err)
			return
		case next := <-changes:
			changed, sameServices := diff(services, next)
			services = next
			if !sameServices && !snapshot(services) {
				return
			}
			for _, svc := range changed {
				if !send(Event{Event: "service", Service: &svc}) {
					return
				}
			}
		case <-approvals:
			approvals = approvalsChanged()
			if !snapshot(services) {
				return
			}
		case <-heartbeat.C:
			if !send(Event{Event: "heartbeat"}) {
				return
			}
		case <-resend.C:
			if !snapshot(services) {
				return
			}
		}
	}
}

func (s *Server) openStream(keyID string, stream *eventStream) bool {
	s.mu.Lock()
	defer s.mu.Unlock()

	if previous := s.streams[keyID]; previous != nil {
		previous.cancel()
	} else if len(s.streams) >= maxStreams {
		return false
	}
	s.streams[keyID] = stream
	if current, found := s.keyset.Find(keyID); !found || current.Role != stream.key.Role {
		stream.cancel()
	}
	return true
}

func (s *Server) announceShutdown() {
	s.mu.Lock()
	streams := slices.Collect(maps.Values(s.streams))
	clear(s.streams)
	s.mu.Unlock()

	for _, stream := range streams {
		close(stream.shutdown)
	}

	deadline := time.After(shutdownGrace)
	for _, stream := range streams {
		select {
		case <-stream.ended:
		case <-deadline:
			return
		}
	}
}

func forward(ctx context.Context, watch iter.Seq2[[]Service, error], out chan<- []Service) error {
	for services, err := range watch {
		if err != nil {
			return err
		}
		select {
		case out <- services:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return errors.New("service watch ended")
}

func diff(previous, next []Service) ([]Service, bool) {
	if len(previous) != len(next) {
		return nil, false
	}

	known := map[string]Service{}
	for _, svc := range previous {
		known[svc.ID] = svc
	}

	var changed []Service
	for _, svc := range next {
		old, ok := known[svc.ID]
		if !ok {
			return nil, false
		}
		if svc != old {
			changed = append(changed, svc)
		}
	}
	return changed, true
}
