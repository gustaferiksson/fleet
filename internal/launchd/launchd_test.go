//go:build darwin

package launchd

import (
	"context"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
)

func TestPrintFixtures(t *testing.T) {
	tests := []struct {
		label   string
		want    agent.Service
		program string
		files   []logFile
	}{
		{
			label:   "com.apple.mDNSResponder.reloaded",
			want:    agent.Service{State: "running", Restarts: 0},
			program: "/usr/sbin/mDNSResponder",
			files:   []logFile{},
		},
		{
			label:   "com.logi.optionsplus.updater",
			want:    agent.Service{State: "running", Restarts: 0},
			program: "/Library/Application Support/Logitech.localized/LogiOptionsPlus/logioptionsplus_agent.app/Contents/Frameworks/logioptionsplus_updater.app/Contents/MacOS/logioptionsplus_updater",
			files:   []logFile{{path: "/tmp/logi.optionsplus.updater.log", priority: 3}},
		},
		{
			label:   "org.wireshark.ChmodBPF",
			want:    agent.Service{State: "stopped", Restarts: 0},
			program: "/Library/Application Support/Wireshark/ChmodBPF/ChmodBPF",
			files:   []logFile{},
		},
		{
			label:   "com.microsoft.OneDriveUpdaterDaemon",
			want:    agent.Service{State: "stopped", Restarts: 1},
			program: "/Applications/OneDrive.app/Contents/OneDriveUpdaterDaemon.xpc/Contents/MacOS/OneDriveUpdaterDaemon",
			files:   []logFile{{path: "/Library/Logs/Microsoft/OneDrive/OneDriveUpdaterDaemon.log", priority: 6}},
		},
		{
			label:   "com.apple.wifiFirmwareLoader",
			want:    agent.Service{State: "failed", Restarts: 0},
			program: "/usr/libexec/wifiFirmwareLoader",
			files:   []logFile{},
		},
	}

	for _, tt := range tests {
		t.Run(tt.label, func(t *testing.T) {
			out, err := os.ReadFile(filepath.Join("testdata", "print", tt.label+".txt"))
			if err != nil {
				t.Fatal(err)
			}

			j := parsePrint(string(out))
			tt.want.ID = tt.label
			tt.want.Kind = "launchd"
			tt.want.Group = "services"
			if got := j.service(tt.label, "services"); got != tt.want {
				t.Errorf("service = %+v, want %+v", got, tt.want)
			}
			if j.program != tt.program {
				t.Errorf("program = %q, want %q", j.program, tt.program)
			}
			if got := j.logFiles(); !slices.Equal(got, tt.files) {
				t.Errorf("logFiles = %+v, want %+v", got, tt.files)
			}
		})
	}

	if got := (job{}).state(); got != "stopped" {
		t.Errorf("unloaded job state = %q, want stopped", got)
	}
}

func TestAppleJobs(t *testing.T) {
	domain := "system = {\n\ttype = system\n\tservices = {\n" +
		"\t\t     667      - \tcom.apple.runningboardd\n" +
		"\t\t       0      1 \tcom.apple.wifiFirmwareLoader\n" +
		"\t\t       0     -9 \tcom.apple.idled\n" +
		"\t\t       0     -6 \tcom.apple.aborted\n" +
		"\t\t       0   (pe) \tcom.apple.lskdd\n" +
		"\t\t       0      0 \tcom.microsoft.office.licensingV3.helper\n" +
		"\t}\n\n\tendpoints = {\n\t\t0x0 M A com.apple.endpoint\n\t}\n}\n"

	got := map[string]string{}
	for label, j := range appleJobs(domain) {
		got[label] = j.service(label, "system").State
	}

	want := map[string]string{
		"com.apple.runningboardd":      "running",
		"com.apple.wifiFirmwareLoader": "failed",
		"com.apple.idled":              "stopped",
		"com.apple.aborted":            "failed",
		"com.apple.lskdd":              "stopped",
	}
	if !maps.Equal(got, want) {
		t.Errorf("apple jobs = %v, want %v", got, want)
	}
}

func TestServicesOnThisMac(t *testing.T) {
	services, err := New(nil, nil).Services(t.Context())
	if err != nil {
		t.Fatal(err)
	}

	running := slices.IndexFunc(services, func(s agent.Service) bool {
		return s.Group == "system" && s.State == "running" && !s.Since.IsZero()
	})
	if running < 0 {
		t.Errorf("no running system daemon with a start time in %d services", len(services))
	}
}

func TestLabels(t *testing.T) {
	h := &Host{
		dir:     filepath.Join("testdata", "LaunchDaemons"),
		include: []string{"com.apple.mDNSResponder.reloaded"},
		exclude: []string{"org.wireshark.ChmodBPF"},
	}

	got, err := h.labels(t.Context())
	if err != nil {
		t.Fatal(err)
	}

	want := []string{"com.apple.mDNSResponder.reloaded", "com.logi.optionsplus.updater", "com.microsoft.autoupdate.helper"}
	if !slices.Equal(got, want) {
		t.Errorf("labels = %v, want %v", got, want)
	}
}

func TestFileLogs(t *testing.T) {
	dir := t.TempDir()
	stdout := filepath.Join(dir, "out.log")
	stderr := filepath.Join(dir, "err.log")
	writeLog(t, stdout, "one\ntwo\n\nthree\n", time.Now().Add(-time.Hour))
	writeLog(t, stderr, "boom\n", time.Now())

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()

	history, live := fileLog(ctx, job{stdout: stdout, stderr: stderr}.logFiles(), 3)
	recent, err := last(history, 3)
	if err != nil {
		t.Fatal(err)
	}

	got := []string{}
	for _, line := range recent {
		got = append(got, line.Message+"/"+strconv.Itoa(line.Priority))
	}
	if want := []string{"two/6", "three/6", "boom/3"}; !slices.Equal(got, want) {
		t.Errorf("history = %v, want %v", got, want)
	}

	go func() {
		time.Sleep(500 * time.Millisecond)
		f, _ := os.OpenFile(stderr, os.O_APPEND|os.O_WRONLY, 0)
		f.WriteString("fresh\n")
		f.Close()
	}()
	for line, err := range live {
		if err != nil {
			t.Fatal(err)
		}
		if line.Message != "fresh" || line.Priority != 3 {
			t.Fatalf("live line = %+v, want fresh on stderr", line)
		}
		return
	}
	t.Fatal("live ended without a line")
}

func writeLog(t *testing.T, path, content string, modTime time.Time) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(path, modTime, modTime); err != nil {
		t.Fatal(err)
	}
}

func TestInfoOnThisMac(t *testing.T) {
	info, err := New(nil, nil).Info(t.Context())
	if err != nil {
		t.Fatal(err)
	}

	if info.BootID == "" || !info.BootTime.Before(time.Now()) || info.Load1 < 0 {
		t.Errorf("boot/load = %+v", info)
	}
	if info.Memory.UsedBytes == 0 || info.Memory.UsedBytes > info.Memory.TotalBytes {
		t.Errorf("memory = %+v", info.Memory)
	}
	if info.Disk.TotalBytes == 0 || info.Disk.UsedBytes > info.Disk.TotalBytes {
		t.Errorf("disk = %+v", info.Disk)
	}
}
