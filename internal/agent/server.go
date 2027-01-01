package agent

import (
	"context"
	"encoding/json"
	"errors"
	"iter"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"sync"
	"time"

	"github.com/gustaferiksson/fleet/internal/approvals"
	"github.com/gustaferiksson/fleet/internal/atomicfile"
	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/sign"
	"github.com/gustaferiksson/fleet/internal/update"
)

const (
	defaultLogLines = 200
	maxLogLines     = 2000
	maxFollows      = 4
	followDuration  = 10 * time.Minute
)

type Approver interface {
	State() approvals.State
	Waiting() bool
	Changed() <-chan struct{}
	Answer(ctx context.Context, answer approvals.Answer) error
	Set(settings approvals.Settings) error
}

type Options struct {
	Name           string
	Listen         string
	Version        string
	StateDir       string
	UpdateStateDir string
	SPKIID         string
	Host           Host
	Approver       Approver
	Now            func() time.Time
	Dial           func(ctx context.Context, network, address string) (net.Conn, error)
}

type Server struct {
	opts     Options
	verifier *sign.Verifier

	mu         sync.Mutex
	keyset     keys.Set
	enrollment enrollment
	streams    map[string]*eventStream
	follows    map[*follower]struct{}
	samples    sampleHistory
	history    history
	waking     map[netip.Addr]bool
}

type follower struct {
	key    keys.Key
	cancel context.CancelFunc
}

func NewServer(opts Options) (*Server, error) {
	keyset, err := loadKeyset(filepath.Join(opts.StateDir, "keyset.json"))
	if err != nil {
		log.Printf("starting without keys, run fleet enroll: %v", err)
	}

	return &Server{
		opts:     opts,
		verifier: sign.NewVerifier(opts.SPKIID, opts.Now),
		keyset:   keyset,
		streams:  map[string]*eventStream{},
		follows:  map[*follower]struct{}{},
		samples:  loadSamples(filepath.Join(opts.StateDir, samplesFile)),
		history:  loadHistory(filepath.Join(opts.StateDir, historyFile)),
		waking:   map[netip.Addr]bool{},
	}, nil
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", s.handleStatus)
	mux.HandleFunc("GET /events", s.handleEvents)
	mux.HandleFunc("GET /logs", s.handleLogs)
	mux.HandleFunc("GET /metrics", s.handleMetrics)
	mux.HandleFunc("GET /history", s.handleHistory)
	mux.HandleFunc("POST /restart", s.handleRestart)
	mux.HandleFunc("POST /reboot", s.handleReboot)
	mux.HandleFunc("GET /approvals", s.handleApprovals)
	mux.HandleFunc("POST /approvals", s.handleAnswer)
	mux.HandleFunc("PUT /approvals", s.handleApprovalSettings)
	mux.HandleFunc("GET /display", s.handleDisplay)
	mux.HandleFunc("PUT /display", s.handleSetDisplay)
	mux.HandleFunc("GET /processes", s.handleProcesses)
	mux.HandleFunc("POST /quit", s.handleQuit)
	mux.HandleFunc("GET /clipboard", s.handleClipboard)
	mux.HandleFunc("PUT /clipboard", s.handleSetClipboard)
	mux.HandleFunc("GET /amped", s.handleAmped)
	mux.HandleFunc("PUT /amped", s.handleSetAmped)
	mux.HandleFunc("POST /wake", s.handleWake)
	mux.HandleFunc("POST /awake", s.handleAwake)
	mux.HandleFunc("POST /login", s.handleLogin)
	mux.HandleFunc("PUT /keyset", s.handlePutKeyset)
	mux.HandleFunc("POST /enroll", s.handleEnroll)
	return mux
}

func (s *Server) currentKeyset() keys.Set {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.keyset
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

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read, keys.Status); !ok {
		return
	}

	services, err := s.opts.Host.Services(r.Context())
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	status, err := s.status(r.Context(), services)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(status)
}

func (s *Server) status(ctx context.Context, services []Service) (Status, error) {
	info, err := s.opts.Host.Info(ctx)
	if err != nil {
		return Status{}, err
	}

	var needsApproval *bool
	if s.opts.Approver != nil {
		needsApproval = new(s.opts.Approver.Waiting())
	}

	return Status{
		Name:          s.opts.Name,
		Version:       s.opts.Version,
		HostInfo:      info,
		KeysetVersion: s.currentKeyset().Version,
		NeedsApproval: needsApproval,
		FailedUpdate:  update.FailedVersion(s.opts.UpdateStateDir),
		Services:      services,
	}, nil
}

func (s *Server) handleLogs(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Read)
	if !ok {
		return
	}

	query := r.URL.Query()
	follow := query.Get("follow") == "true"
	lines := defaultLogLines
	if raw := query.Get("lines"); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 1 {
			http.Error(w, "lines must be a positive integer", http.StatusBadRequest)
			return
		}
		lines = min(n, maxLogLines)
	}

	services, err := s.opts.Host.Services(r.Context())
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	id := query.Get("service")
	if !slices.ContainsFunc(services, func(svc Service) bool { return svc.ID == id }) {
		http.Error(w, "unknown service", http.StatusNotFound)
		return
	}

	ctx := r.Context()
	if follow {
		var end func()
		ctx, end, ok = s.openFollow(ctx, key)
		if !ok {
			http.Error(w, "too many follows", http.StatusTooManyRequests)
			return
		}
		defer end()
	}

	stream(w, "logs "+id, s.opts.Host.Logs(ctx, id, lines, follow), follow)
}

func (s *Server) openFollow(ctx context.Context, key keys.Key) (following context.Context, end func(), ok bool) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if len(s.follows) >= maxFollows {
		return nil, nil, false
	}

	following, cancel := context.WithTimeout(ctx, followDuration)
	f := &follower{key: key, cancel: cancel}
	s.follows[f] = struct{}{}
	if current, found := s.keyset.Find(key.ID); !found || current.Role != key.Role {
		cancel()
	}
	return following, func() {
		cancel()
		s.mu.Lock()
		defer s.mu.Unlock()
		delete(s.follows, f)
	}, true
}

func stream[T any](w http.ResponseWriter, name string, items iter.Seq2[T, error], follow bool) {
	w.Header().Set("Content-Type", "application/x-ndjson")
	encoder := json.NewEncoder(w)
	flusher := http.NewResponseController(w)
	started := false

	for item, err := range items {
		if err != nil && !started {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if err != nil {
			log.Printf("%s: %v", name, err)
			return
		}

		started = true
		if encoder.Encode(item) != nil {
			return
		}
		if follow {
			flusher.Flush()
		}
	}
}

func (s *Server) handlePutKeyset(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read, keys.Action, keys.Status); !ok {
		return
	}

	var next keys.Set
	if err := json.NewDecoder(r.Body).Decode(&next); err != nil {
		http.Error(w, "invalid key set: "+err.Error(), http.StatusBadRequest)
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	if err := keys.Accept(s.keyset, next); err != nil {
		http.Error(w, err.Error(), http.StatusConflict)
		return
	}

	if err := s.storeKeyset(next); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) storeKeyset(next keys.Set) error {
	data, err := json.Marshal(next)
	if err != nil {
		return err
	}

	if err := atomicfile.Write(filepath.Join(s.opts.StateDir, "keyset.json"), data); err != nil {
		return err
	}
	s.keyset = next

	for id, stream := range s.streams {
		if current, found := next.Find(id); !found || current.Role != stream.key.Role {
			stream.cancel()
			delete(s.streams, id)
		}
	}
	for f := range s.follows {
		if current, found := next.Find(f.key.ID); !found || current.Role != f.key.Role {
			f.cancel()
		}
	}
	return nil
}

func loadKeyset(path string) (keys.Set, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return keys.Set{}, nil
	}
	if err != nil {
		return keys.Set{}, err
	}

	var set keys.Set
	if err := json.Unmarshal(data, &set); err != nil {
		return keys.Set{}, errors.New(path + ": " + err.Error())
	}
	return set, nil
}
