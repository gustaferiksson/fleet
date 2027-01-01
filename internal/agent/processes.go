package agent

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/gustaferiksson/fleet/internal/keys"
)

const (
	listedProcesses = 30
	quitWithin      = 5 * time.Second
)

var (
	ErrNeedsInstall = errors.New("Fleet needs more access to this host's processes, run fleet install on it again")

	// Linux cuts a process's name after 15 characters.
	protectedProcesses = []string{"fleet", "launchd", "windowserver", "loginwindow", "systemd", "polkitd", "dbus-daemon", "dbus-broker-lau"}
)

type ProcessManager interface {
	Processes(ctx context.Context) (Processes, error)
	Process(pid int) (Process, error)
	Quit(ctx context.Context, process Process, force bool) error
}

type Processes struct {
	Processes []Process `json:"processes"`
	Apps      []Process `json:"apps,omitzero"`
}

type Process struct {
	PID         int       `json:"pid"`
	Start       time.Time `json:"start"`
	Name        string    `json:"name"`
	BundleID    string    `json:"bundleId,omitempty"`
	User        string    `json:"user"`
	CPU         float64   `json:"cpu"`
	MemoryBytes uint64    `json:"memoryBytes"`
	Service     string    `json:"service,omitempty"`
	Protected   bool      `json:"protected"`

	UID      int    `json:"-"`
	Path     string `json:"-"`
	IsKernel bool   `json:"-"`
}

func (s *Server) handleProcesses(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authorize(w, r, keys.Read); !ok {
		return
	}
	host, ok := s.opts.Host.(ProcessManager)
	if !ok {
		http.Error(w, "this host has no processes to show", http.StatusNotFound)
		return
	}

	running, err := host.Processes(r.Context())
	if errors.Is(err, ErrNeedsInstall) {
		http.Error(w, err.Error(), http.StatusConflict)
		return
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	running.Processes = busiest(running.Processes)
	for _, list := range [][]Process{running.Processes, running.Apps} {
		for i, process := range list {
			list[i].CPU = oneDecimal(process.CPU)
			list[i].Protected = process.isProtected()
			list[i].User = strconv.Itoa(process.UID)
			if account, err := user.LookupId(list[i].User); err == nil {
				list[i].User = account.Username
			}
		}
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(running)
}

func (s *Server) handleQuit(w http.ResponseWriter, r *http.Request) {
	key, ok := s.authorize(w, r, keys.Action)
	if !ok {
		return
	}
	host, ok := s.opts.Host.(ProcessManager)
	if !ok {
		http.Error(w, "this host has no processes to quit", http.StatusNotFound)
		return
	}

	var req struct {
		PID   int       `json:"pid"`
		Start time.Time `json:"start"`
		Force bool      `json:"force"`
	}
	if json.NewDecoder(r.Body).Decode(&req) != nil || req.PID < 0 || req.Start.IsZero() {
		http.Error(w, "pid and start are missing", http.StatusBadRequest)
		return
	}

	process, err := host.Process(req.PID)
	if errors.Is(err, os.ErrNotExist) {
		http.Error(w, "this process has already ended", http.StatusNotFound)
		return
	}
	if err == nil && !process.Start.Equal(req.Start) {
		http.Error(w, "another process has this pid now", http.StatusConflict)
		return
	}
	if err == nil && process.isProtected() {
		http.Error(w, "protected process", http.StatusForbidden)
		return
	}
	if err == nil {
		err = host.Quit(r.Context(), process, req.Force)
	}
	if errors.Is(err, ErrNeedsInstall) {
		http.Error(w, err.Error(), http.StatusConflict)
		return
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	for deadline := time.Now().Add(quitWithin); time.Now().Before(deadline); time.Sleep(100 * time.Millisecond) {
		current, err := host.Process(req.PID)
		if errors.Is(err, os.ErrNotExist) || (err == nil && !current.Start.Equal(process.Start)) {
			message := process.Name + " quit"
			if req.Force {
				message = process.Name + " force quit"
			}
			s.record(HistoryEntry{Time: s.opts.Now(), Kind: "quit", Message: message, By: key.Label})
			w.WriteHeader(http.StatusNoContent)
			return
		}
	}
	w.WriteHeader(http.StatusAccepted)
}

func busiest(all []Process) []Process {
	byMemory := slices.SortedFunc(slices.Values(all), func(a, b Process) int { return cmp.Compare(b.MemoryBytes, a.MemoryBytes) })
	byCPU := slices.SortedStableFunc(slices.Values(byMemory), func(a, b Process) int { return cmp.Compare(b.CPU, a.CPU) })

	count := min(len(all), listedProcesses)
	top := slices.Clone(byCPU[:count])
	for _, process := range byMemory[:count] {
		if !slices.ContainsFunc(top, func(p Process) bool { return p.PID == process.PID }) {
			top = append(top, process)
		}
	}
	return top
}

func (p Process) isProtected() bool {
	name := strings.ToLower(p.Name)
	if p.Path != "" {
		name = strings.ToLower(filepath.Base(p.Path))
	}

	if p.PID <= 1 || p.IsKernel || protected(name) || protected(strings.TrimSuffix(p.Service, ".service")) {
		return true
	}
	if p.Path == "" || strings.HasPrefix(p.Path, "/System/") {
		return slices.Contains(protectedProcesses, name)
	}

	self, _ := os.Executable()
	return strings.HasPrefix(p.Path, self)
}
