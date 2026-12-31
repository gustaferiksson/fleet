package agent_test

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"slices"
	"testing"
	"testing/synctest"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/fleettest"
)

var processStart = time.Date(2026, 12, 20, 3, 13, 0, 0, time.UTC)

type fakeProcesses struct {
	fakeHost
	running  agent.Processes
	outdated bool
	ignores  bool
	ended    bool
	quits    []bool
}

func (f *fakeProcesses) Processes(context.Context) (agent.Processes, error) {
	if f.outdated {
		return agent.Processes{}, agent.ErrNeedsInstall
	}
	return f.running, nil
}

func (f *fakeProcesses) Process(pid int) (agent.Process, error) {
	i := slices.IndexFunc(f.running.Processes, func(p agent.Process) bool { return p.PID == pid })
	if f.ended || i < 0 {
		return agent.Process{}, os.ErrNotExist
	}
	return f.running.Processes[i], nil
}

func (f *fakeProcesses) Quit(_ context.Context, _ agent.Process, force bool) error {
	if f.outdated {
		return agent.ErrNeedsInstall
	}
	f.quits = append(f.quits, force)
	f.ended = !f.ignores || force
	return nil
}

func (e *env) serve(host agent.Host) {
	server, err := agent.NewServer(agent.Options{StateDir: e.state, SPKIID: spkiID, Host: host, Now: func() time.Time { return e.now }})
	if err != nil {
		e.t.Fatal(err)
	}
	e.server = server
}

func TestProcesses(t *testing.T) {
	e := newEnv(t).enrolled()
	if rec := e.do(e.read, "GET", "/processes", ""); rec.Code != http.StatusNotFound {
		t.Fatalf("a host that lists none: %d", rec.Code)
	}

	host := &fakeProcesses{running: agent.Processes{
		Processes: []agent.Process{
			{PID: 412, Start: processStart, Name: "node", CPU: 41.26, MemoryBytes: 512 << 20, Service: "photos.service"},
			{PID: 1, Start: processStart, Name: "systemd", MemoryBytes: 12 << 20},
		},
		Apps: []agent.Process{{PID: 977, Start: processStart, Name: "Notes", BundleID: "com.example.notes", Path: "/Applications/Notes.app/Contents/MacOS/Notes", CPU: 1.5, MemoryBytes: 256 << 20}},
	}}
	e.serve(host)
	checkGolden(t, e.do(e.read, "GET", "/processes", ""), "processes.json")
	if rec := e.do(e.watcher, "GET", "/processes", ""); rec.Code != http.StatusForbidden {
		t.Fatalf("the watcher read the processes: %d", rec.Code)
	}

	host.outdated = true
	if rec := e.do(e.read, "GET", "/processes", ""); rec.Code != http.StatusConflict {
		t.Fatalf("an older unit: %d %s", rec.Code, rec.Body)
	}
}

func TestProcessesListsTheBusiest(t *testing.T) {
	e := newEnv(t).enrolled()
	host := &fakeProcesses{}
	for i := range 100 {
		host.running.Processes = append(host.running.Processes, agent.Process{PID: 100 + i, Start: processStart, Name: fmt.Sprint("worker-", i), CPU: float64(i) / 10, MemoryBytes: uint64(100 - i)})
	}
	e.serve(host)

	var got agent.Processes
	if err := json.Unmarshal(e.do(e.read, "GET", "/processes", "").Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	pids := []int{}
	for _, process := range got.Processes {
		pids = append(pids, process.PID)
	}
	slices.Sort(pids)
	want := []int{}
	for i := range 30 {
		want = append(want, 100+i, 170+i)
	}
	slices.Sort(want)
	if !slices.Equal(pids, want) || got.Apps != nil {
		t.Fatalf("got %v, want %v", pids, want)
	}
}

func TestProtectedProcesses(t *testing.T) {
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}

	tests := []struct {
		process agent.Process
		want    bool
	}{
		{agent.Process{PID: 0, Name: "kernel_task"}, true},
		{agent.Process{PID: 1, Name: "init"}, true},
		{agent.Process{PID: 9, Name: "kworker/0:1", IsKernel: true}, true},
		{agent.Process{PID: 9, Name: "fleet"}, true},
		{agent.Process{PID: 9, Name: "systemd"}, true},
		{agent.Process{PID: 9, Name: "systemd-logind"}, true},
		{agent.Process{PID: 9, Name: "polkitd"}, true},
		{agent.Process{PID: 9, Name: "dbus-daemon"}, true},
		{agent.Process{PID: 9, Name: "dbus-broker-lau"}, true},
		{agent.Process{PID: 9, Name: "NetworkManager"}, true},
		{agent.Process{PID: 9, Name: "sshd"}, true},
		{agent.Process{PID: 9, Name: "tailscaled"}, true},
		{agent.Process{PID: 9, Name: "dhclient", Service: "NetworkManager.service"}, true},
		{agent.Process{PID: 9, Name: "postgres", Service: "postgres.service"}, false},
		{agent.Process{PID: 9, Name: "node", Service: "user@1000.service"}, false},
		{agent.Process{PID: 9, Name: "shell", Path: self}, true},
		{agent.Process{PID: 9, Name: "fleet", Path: self + ".prev"}, true},
		{agent.Process{PID: 9, Name: "Harmless", Path: "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer"}, true},
		{agent.Process{PID: 9, Name: "loginwindow", Path: "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"}, true},
		{agent.Process{PID: 9, Name: "VPN", Path: "/Applications/Tailscale.app/Contents/MacOS/Tailscale"}, true},
		{agent.Process{PID: 9, Name: "WindowServer", Path: "/Users/ada/Downloads/WindowServer"}, false},
		{agent.Process{PID: 9, Name: "Fleet", Path: "/Applications/Fleet.app/Contents/MacOS/Fleet"}, false},
		{agent.Process{PID: 9, Name: "Finder", Path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"}, false},
	}

	e := newEnv(t).enrolled()
	for _, tt := range tests {
		e.serve(&fakeProcesses{running: agent.Processes{Processes: []agent.Process{tt.process}}})
		var got agent.Processes
		if err := json.Unmarshal(e.do(e.read, "GET", "/processes", "").Body.Bytes(), &got); err != nil {
			t.Fatal(err)
		}
		if got.Processes[0].Protected != tt.want {
			t.Errorf("%s at %q: protected %v, want %v", tt.process.Name, tt.process.Path, !tt.want, tt.want)
		}
	}
}

func TestQuit(t *testing.T) {
	e := newEnv(t).enrolled()
	quit, force := `{"pid":412,"start":"2026-12-20T03:13:00Z"}`, `{"pid":412,"start":"2026-12-20T03:13:00Z","force":true}`
	host := &fakeProcesses{running: agent.Processes{Processes: []agent.Process{
		{PID: 412, Start: processStart, Name: "node"},
		{PID: 700, Start: processStart, Name: "tailscaled"},
	}}}
	e.serve(host)

	for _, tt := range []struct {
		name string
		key  fleettest.Signer
		body string
		want int
	}{
		{"the read key", e.read, quit, http.StatusForbidden},
		{"the watcher's key", e.watcher, quit, http.StatusForbidden},
		{"no JSON", e.action, "{", http.StatusBadRequest},
		{"no start", e.action, `{"pid":412}`, http.StatusBadRequest},
		{"a process group", e.action, `{"pid":-412,"start":"2026-12-20T03:13:00Z"}`, http.StatusBadRequest},
		{"a process that has ended", e.action, `{"pid":413,"start":"2026-12-20T03:13:00Z"}`, http.StatusNotFound},
		{"another process with the pid", e.action, `{"pid":412,"start":"2026-12-20T03:12:59Z"}`, http.StatusConflict},
		{"a protected process", e.action, `{"pid":700,"start":"2026-12-20T03:13:00Z","force":true}`, http.StatusForbidden},
	} {
		if rec := e.do(tt.key, "POST", "/quit", tt.body); rec.Code != tt.want || len(host.quits) > 0 {
			t.Errorf("%s: %d %s, quits %v", tt.name, rec.Code, rec.Body, host.quits)
		}
	}

	host.outdated = true
	if rec := e.do(e.action, "POST", "/quit", quit); rec.Code != http.StatusConflict {
		t.Fatalf("an older unit: %d %s", rec.Code, rec.Body)
	}

	host.outdated, host.ignores = false, true
	synctest.Test(t, func(t *testing.T) {
		if rec := e.do(e.action, "POST", "/quit", quit); rec.Code != http.StatusAccepted {
			t.Fatalf("a process that stays: %d %s", rec.Code, rec.Body)
		}
	})
	if rec := e.do(e.action, "POST", "/quit", force); rec.Code != http.StatusNoContent || !slices.Equal(host.quits, []bool{false, true}) {
		t.Fatalf("a forced quit: %d %s, quits %v", rec.Code, rec.Body, host.quits)
	}
}
