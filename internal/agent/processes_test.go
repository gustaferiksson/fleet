package agent_test

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"slices"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
)

var processStart = time.Date(2026, 12, 20, 3, 13, 0, 0, time.UTC)

type fakeLister struct {
	fakeHost
	running agent.Processes
	hidden  bool
}

func (f *fakeLister) Processes(context.Context) (agent.Processes, error) {
	if f.hidden {
		return agent.Processes{}, agent.ErrProcessesHidden
	}
	return f.running, nil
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

	host := &fakeLister{running: agent.Processes{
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

	host.hidden = true
	if rec := e.do(e.read, "GET", "/processes", ""); rec.Code != http.StatusConflict {
		t.Fatalf("an older unit: %d %s", rec.Code, rec.Body)
	}
}

func TestProcessesListsTheBusiest(t *testing.T) {
	e := newEnv(t).enrolled()
	host := &fakeLister{}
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
		{agent.Process{PID: 9, Name: "postgres"}, false},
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
		e.serve(&fakeLister{running: agent.Processes{Processes: []agent.Process{tt.process}}})
		var got agent.Processes
		if err := json.Unmarshal(e.do(e.read, "GET", "/processes", "").Body.Bytes(), &got); err != nil {
			t.Fatal(err)
		}
		if got.Processes[0].Protected != tt.want {
			t.Errorf("%s at %q: protected %v, want %v", tt.process.Name, tt.process.Path, !tt.want, tt.want)
		}
	}
}
