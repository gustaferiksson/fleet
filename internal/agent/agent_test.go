package agent_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"iter"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/fleettest"
	"github.com/gustaferiksson/fleet/internal/keys"
)

var update = flag.Bool("update", false, "rewrite protocol/fixtures/status.json, metrics.json and processes.json")

const spkiID = "host-spki-id"

type fakeHost struct {
	requestedLines int
	restarted      []string
	rebooted       bool
	extra          []agent.Service
	metrics        agent.Metrics
	changes        chan []agent.Service
}

func (h *fakeHost) Info(context.Context) (agent.HostInfo, error) {
	return agent.HostInfo{
		OS:       "Ubuntu 26.04 LTS",
		Model:    "NUC11PAHi5",
		Tags:     []string{"tag:home-lab"},
		BootID:   "5f1e2c7a-8d0b-4c3e-9a61-2b7f04d9e3a1",
		BootTime: time.Date(2026, 12, 20, 3, 12, 0, 0, time.UTC),
		Load1:    0.4,
		Metrics:  h.metrics,
		Battery:  &agent.Battery{Percent: 82, State: "charging"},

		SSHHostKeys: []string{"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJiHyx0KxykvVgA5CdYBuRWclqMiy6lZmoddxUzxkJkG"},
		Networks:    []agent.Network{{MAC: "02:00:5e:10:20:30", Address: netip.MustParsePrefix("192.168.1.20/24"), Wakes: true}},
	}, nil
}

func (h *fakeHost) Metrics(context.Context) (agent.Metrics, error) {
	return h.metrics, nil
}

func (h *fakeHost) Services(context.Context) ([]agent.Service, error) {
	return append([]agent.Service{
		{ID: "caddy.service", Kind: "quadlet", Group: "containers", Pod: "media", State: "running", Since: time.Date(2026, 12, 20, 3, 13, 0, 0, time.UTC), Image: "docker.io/library/caddy:latest"},
		{ID: "backup.service", Kind: "systemd", Group: "services", State: "failed", Since: time.Date(2026, 12, 20, 4, 0, 0, 0, time.UTC), Restarts: 3},
		{ID: "idle.service", Kind: "systemd", Group: "services", State: "stopped"},
		{ID: "systemd-resolved.service", Kind: "systemd", Group: "system", State: "running", Since: time.Date(2026, 12, 20, 3, 12, 4, 0, time.UTC)},
	}, h.extra...), nil
}

func (h *fakeHost) WatchServices(ctx context.Context) iter.Seq2[[]agent.Service, error] {
	return func(yield func([]agent.Service, error) bool) {
		services, _ := h.Services(ctx)
		if !yield(services, nil) {
			return
		}
		for {
			select {
			case <-ctx.Done():
				return
			case next := <-h.changes:
				if !yield(next, nil) {
					return
				}
			}
		}
	}
}

func (h *fakeHost) Restart(_ context.Context, service string) error {
	h.restarted = append(h.restarted, service)
	return nil
}

func (h *fakeHost) Reboot(context.Context) error {
	h.rebooted = true
	return nil
}

func (h *fakeHost) ShuttingDown(context.Context) (bool, error) {
	return false, nil
}

func (h *fakeHost) Logs(ctx context.Context, service string, lines int, follow bool) iter.Seq2[agent.LogLine, error] {
	h.requestedLines = lines
	return func(yield func(agent.LogLine, error) bool) {
		for i, message := range []string{"starting", "listening on :8080"} {
			if !yield(agent.LogLine{Time: time.Date(2026, 12, 20, 3, 13, i, 0, time.UTC), Priority: 6, Message: message}, nil) {
				return
			}
		}
		if follow {
			<-ctx.Done()
		}
	}
}

type env struct {
	t       *testing.T
	host    *fakeHost
	state   string
	updates string
	now     time.Time
	server  *agent.Server
	read    fleettest.Signer
	action  fleettest.Signer
	watcher fleettest.Signer

	approver agent.Approver
}

func newEnv(t *testing.T) *env {
	e := &env{
		t: t,
		host: &fakeHost{
			changes: make(chan []agent.Service),
			metrics: agent.Metrics{
				CPU:     agent.CPU{Percent: 12.5, Cores: 4, Temperature: new(48.5)},
				Memory:  agent.Usage{UsedBytes: 3_221_225_472, TotalBytes: 16_777_216_000},
				Disk:    agent.Disk{Path: "/var", Usage: agent.Usage{UsedBytes: 120_000_000_000, TotalBytes: 500_000_000_000}},
				Traffic: &agent.Traffic{Down: 1_250_000, Up: 48_000},
			},
		},
		state:   t.TempDir(),
		updates: t.TempDir(),
		now:     time.Unix(1_800_000_000, 0),
		read:    fleettest.NewSigner(keys.Read, "iPhone"),
		action:  fleettest.NewSigner(keys.Action, "iPhone"),
		watcher: fleettest.NewSigner(keys.Status, "watcher"),
	}
	e.restart()
	return e
}

func (e *env) restart() {
	server, err := agent.NewServer(agent.Options{
		Name:           "atlas",
		Listen:         "100.64.0.1:7443",
		Version:        "0.1.0",
		StateDir:       e.state,
		UpdateStateDir: e.updates,
		SPKIID:         spkiID,
		Host:           e.host,
		Approver:       e.approver,
		Now:            func() time.Time { return e.now },
	})
	if err != nil {
		e.t.Fatal(err)
	}
	e.server = server
}

func (e *env) openEnrollment() string {
	rec := httptest.NewRecorder()
	e.server.ControlHandler().ServeHTTP(rec, httptest.NewRequest("POST", "/enroll", nil))
	if rec.Code != http.StatusOK {
		e.t.Fatalf("control /enroll: %d %s", rec.Code, rec.Body)
	}

	var body struct{ URL string }
	json.Unmarshal(rec.Body.Bytes(), &body)
	u, err := url.Parse(body.URL)
	if err != nil {
		e.t.Fatal(err)
	}
	if u.Scheme != "fleet" || u.Host != "enroll" || u.Query().Get("addr") != "100.64.0.1:7443" || u.Query().Get("spki") != spkiID {
		e.t.Fatalf("enrollment url %s", body.URL)
	}
	return u.Query().Get("token")
}

func (e *env) enroll(token string, set keys.Set) *httptest.ResponseRecorder {
	body, _ := json.Marshal(map[string]any{"token": token, "keyset": set})
	rec := httptest.NewRecorder()
	e.server.Handler().ServeHTTP(rec, httptest.NewRequest("POST", "/enroll", bytes.NewReader(body)))
	return rec
}

func (e *env) enrolled() *env {
	if rec := e.enroll(e.openEnrollment(), e.action.SignSet(1, e.read, e.action, e.watcher)); rec.Code != http.StatusOK {
		e.t.Fatalf("enroll: %d %s", rec.Code, rec.Body)
	}
	return e
}

func (e *env) do(by fleettest.Signer, method, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	by.SignRequest(r, spkiID, e.now)
	rec := httptest.NewRecorder()
	e.server.Handler().ServeHTTP(rec, r)
	return rec
}

func TestStatusGolden(t *testing.T) {
	e := newEnv(t).enrolled()

	checkGolden(t, e.do(e.read, "GET", "/status", ""), "status.json")
}

func checkGolden(t *testing.T, rec *httptest.ResponseRecorder, name string) {
	t.Helper()
	if rec.Code != http.StatusOK {
		t.Fatalf("%d %s", rec.Code, rec.Body)
	}

	var got bytes.Buffer
	if err := json.Indent(&got, rec.Body.Bytes(), "", "  "); err != nil {
		t.Fatal(err)
	}

	path := filepath.Join("..", "..", "protocol", "fixtures", name)
	if *update {
		os.WriteFile(path, got.Bytes(), 0o644)
	}
	want, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got.Bytes(), want) {
		t.Fatalf("answer differs from %s (run with -update):\n%s", path, got.String())
	}
}

func TestMetrics(t *testing.T) {
	e := newEnv(t).enrolled()
	record := func(cpu float64) {
		t.Helper()
		e.host.metrics.CPU.Percent = cpu
		if err := e.server.RecordSample(t.Context()); err != nil {
			t.Fatal(err)
		}
	}
	week := func() []agent.Sample {
		t.Helper()
		var samples []agent.Sample
		if err := json.Unmarshal(e.do(e.read, "GET", "/metrics?range=week", "").Body.Bytes(), &samples); err != nil {
			t.Fatal(err)
		}
		return samples
	}

	start := e.now
	for minute := range 11 {
		e.now = start.Add(time.Duration(minute) * time.Minute)
		record(float64(minute))
	}
	e.server.SaveSamples()
	e.restart()

	checkGolden(t, e.do(e.read, "GET", "/metrics?range=day", ""), "metrics.json")
	if got := week(); len(got) != 2 || got[0].CPU != 2 || got[1].CPU != 7 || !got[1].Time.Equal(start.Add(5*time.Minute)) {
		t.Fatalf("five-minute averages: %+v", got)
	}

	if rec := e.do(e.read, "GET", "/metrics?range=year", ""); rec.Code != http.StatusBadRequest {
		t.Errorf("unknown range: %d", rec.Code)
	}
	if rec := e.do(e.watcher, "GET", "/metrics?range=day", ""); rec.Code != http.StatusForbidden {
		t.Errorf("watcher key: %d", rec.Code)
	}

	e.now = e.now.Add(25 * time.Hour)
	record(50)
	if body := e.do(e.read, "GET", "/metrics?range=day", "").Body.String(); strings.Count(body, "time") != 1 {
		t.Errorf("samples older than a day are kept: %s", body)
	}
	if got := week(); len(got) != 2 {
		t.Errorf("averages after a gap: %+v", got)
	}
}

func TestStatusReportsFailedUpdate(t *testing.T) {
	e := newEnv(t).enrolled()
	os.WriteFile(filepath.Join(e.state, "update.json"), []byte(`{"failedUpdate":"9.9.9"}`), 0o644)
	os.WriteFile(filepath.Join(e.updates, "update.json"), []byte(`{"failedUpdate":"0.2.0"}`), 0o644)

	var status struct{ FailedUpdate string }
	json.Unmarshal(e.do(e.watcher, "GET", "/status", "").Body.Bytes(), &status)
	if status.FailedUpdate != "0.2.0" {
		t.Fatalf("failedUpdate %q", status.FailedUpdate)
	}

	rec := httptest.NewRecorder()
	e.server.ControlHandler().ServeHTTP(rec, httptest.NewRequest("GET", "/health", nil))
	var health struct{ Version string }
	json.Unmarshal(rec.Body.Bytes(), &health)
	if rec.Code != http.StatusOK || health.Version != "0.1.0" {
		t.Fatalf("control /health: %d %s", rec.Code, rec.Body)
	}
}

func TestStatusAccess(t *testing.T) {
	e := newEnv(t).enrolled()
	outsider := fleettest.NewSigner(keys.Action, "outsider")

	if rec := e.do(e.watcher, "GET", "/status", ""); rec.Code != http.StatusOK {
		t.Fatalf("watcher: %d %s", rec.Code, rec.Body)
	}
	if rec := e.do(outsider, "GET", "/status", ""); rec.Code != http.StatusUnauthorized {
		t.Fatalf("outsider: %d", rec.Code)
	}

	rec := httptest.NewRecorder()
	e.server.Handler().ServeHTTP(rec, httptest.NewRequest("GET", "/status", nil))
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("unsigned: %d", rec.Code)
	}
}

func TestLogsTail(t *testing.T) {
	e := newEnv(t).enrolled()

	rec := e.do(e.read, "GET", "/logs?service=caddy.service", "")
	if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "application/x-ndjson" {
		t.Fatalf("%d %s %s", rec.Code, rec.Header().Get("Content-Type"), rec.Body)
	}
	want := `{"time":"2026-12-20T03:13:00Z","priority":6,"message":"starting"}
{"time":"2026-12-20T03:13:01Z","priority":6,"message":"listening on :8080"}
`
	if rec.Body.String() != want {
		t.Fatalf("body:\n%s", rec.Body)
	}
	if e.host.requestedLines != 200 {
		t.Fatalf("default lines %d", e.host.requestedLines)
	}

	e.do(e.read, "GET", "/logs?service=caddy.service&lines=5000", "")
	if e.host.requestedLines != 2000 {
		t.Fatalf("lines not capped: %d", e.host.requestedLines)
	}
}

func TestLogsRejects(t *testing.T) {
	e := newEnv(t).enrolled()

	tests := []struct {
		name string
		by   fleettest.Signer
		path string
		code int
	}{
		{"unknown service", e.read, "/logs?service=sshd.service", http.StatusNotFound},
		{"bad lines", e.read, "/logs?service=caddy.service&lines=-1", http.StatusBadRequest},
		{"watcher key", e.watcher, "/logs?service=caddy.service", http.StatusForbidden},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if rec := e.do(tt.by, "GET", tt.path, ""); rec.Code != tt.code {
				t.Fatalf("got %d, want %d: %s", rec.Code, tt.code, rec.Body)
			}
		})
	}
}

func TestLogsFollowLimit(t *testing.T) {
	e := newEnv(t).enrolled()
	ts := httptest.NewServer(e.server.Handler())
	defer ts.Close()

	follow := func() *http.Response {
		r, _ := http.NewRequest("GET", ts.URL+"/logs?service=caddy.service&follow=true", nil)
		e.read.SignRequest(r, spkiID, e.now)
		resp, err := http.DefaultClient.Do(r)
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}

	for range 4 {
		resp := follow()
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("follow: %d", resp.StatusCode)
		}
	}

	resp := follow()
	resp.Body.Close()
	if resp.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("fifth follow: %d", resp.StatusCode)
	}
}

func TestPutKeyset(t *testing.T) {
	e := newEnv(t).enrolled()
	phone2 := fleettest.NewSigner(keys.Read, "iPad")

	v2, _ := json.Marshal(e.action.SignSet(2, e.read, e.action, e.watcher, phone2))
	if rec := e.do(e.watcher, "PUT", "/keyset", string(v2)); rec.Code != http.StatusNoContent {
		t.Fatalf("v2 from watcher: %d %s", rec.Code, rec.Body)
	}

	e.restart()
	if rec := e.do(phone2, "GET", "/status", ""); !strings.Contains(rec.Body.String(), `"keysetVersion":2`) {
		t.Fatalf("v2 not persisted: %d %s", rec.Code, rec.Body)
	}

	v1, _ := json.Marshal(e.action.SignSet(1, e.read, e.action))
	if rec := e.do(e.read, "PUT", "/keyset", string(v1)); rec.Code != http.StatusConflict {
		t.Fatalf("older set: %d", rec.Code)
	}

	byRead, _ := json.Marshal(e.read.SignSet(3, e.read))
	if rec := e.do(e.read, "PUT", "/keyset", string(byRead)); rec.Code != http.StatusConflict {
		t.Fatalf("set signed by read key: %d", rec.Code)
	}

	outsider := fleettest.NewSigner(keys.Action, "outsider")
	v3, _ := json.Marshal(e.action.SignSet(3, e.action))
	if rec := e.do(outsider, "PUT", "/keyset", string(v3)); rec.Code != http.StatusUnauthorized {
		t.Fatalf("unenrolled sender: %d", rec.Code)
	}
}

func TestEnrollmentClosedByDefault(t *testing.T) {
	e := newEnv(t)

	if rec := e.enroll("", e.action.SignSet(1, e.read, e.action)); rec.Code != http.StatusForbidden {
		t.Fatalf("enroll without window: %d", rec.Code)
	}
	if rec := e.do(e.read, "GET", "/status", ""); rec.Code != http.StatusUnauthorized {
		t.Fatalf("status before enrollment: %d", rec.Code)
	}
}

func TestEnrollmentSucceedsOnce(t *testing.T) {
	e := newEnv(t)
	token := e.openEnrollment()
	set := e.action.SignSet(1, e.read, e.action)

	rec := e.enroll(token, set)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"name":"atlas"`) {
		t.Fatalf("enroll: %d %s", rec.Code, rec.Body)
	}
	if rec := e.do(e.read, "GET", "/status", ""); rec.Code != http.StatusOK {
		t.Fatalf("status after enrollment: %d", rec.Code)
	}
	if rec := e.enroll(token, set); rec.Code != http.StatusForbidden {
		t.Fatalf("token reused: %d", rec.Code)
	}
}

func TestWrongTokensDoNotCloseEnrollment(t *testing.T) {
	e := newEnv(t)
	token := e.openEnrollment()
	set := e.action.SignSet(1, e.read, e.action)

	for range 10 {
		if rec := e.enroll("wrong", set); rec.Code != http.StatusForbidden {
			t.Fatalf("wrong token: %d", rec.Code)
		}
	}
	if rec := e.enroll(token, set); rec.Code != http.StatusOK {
		t.Fatalf("right token: %d", rec.Code)
	}
}

func TestEnrollmentExpires(t *testing.T) {
	e := newEnv(t)
	token := e.openEnrollment()

	e.now = e.now.Add(10 * time.Minute)
	if rec := e.enroll(token, e.action.SignSet(1, e.read, e.action)); rec.Code != http.StatusForbidden {
		t.Fatalf("after 10 minutes: %d", rec.Code)
	}
}

func TestEnrollmentRejectsBadKeysetWithoutClosing(t *testing.T) {
	e := newEnv(t)
	token := e.openEnrollment()
	outsider := fleettest.NewSigner(keys.Action, "outsider")

	if rec := e.enroll(token, outsider.SignSet(1, e.read, e.action)); rec.Code != http.StatusBadRequest {
		t.Fatalf("foreign-signed set: %d", rec.Code)
	}
	if rec := e.enroll(token, e.action.SignSet(1, e.read, e.action)); rec.Code != http.StatusOK {
		t.Fatalf("valid set after bad one: %d", rec.Code)
	}
}

func TestReenrollmentReplacesKeyset(t *testing.T) {
	e := newEnv(t).enrolled()
	newPhone := fleettest.NewSigner(keys.Action, "new iPhone")

	if rec := e.enroll(e.openEnrollment(), newPhone.SignSet(1, newPhone)); rec.Code != http.StatusOK {
		t.Fatalf("re-enroll: %d", rec.Code)
	}
	if rec := e.do(e.read, "GET", "/status", ""); rec.Code != http.StatusUnauthorized {
		t.Fatalf("old key after re-enrollment: %d", rec.Code)
	}
	if rec := e.do(newPhone, "GET", "/status", ""); rec.Code != http.StatusForbidden {
		t.Fatalf("new action key on a read endpoint: %d", rec.Code)
	}
}

func TestRestart(t *testing.T) {
	e := newEnv(t).enrolled()

	if rec := e.do(e.action, "POST", "/restart", `{"service":"caddy.service"}`); rec.Code != http.StatusNoContent {
		t.Fatalf("%d %s", rec.Code, rec.Body)
	}
	if !slices.Equal(e.host.restarted, []string{"caddy.service"}) {
		t.Fatalf("restarted %v", e.host.restarted)
	}
}

func TestRestartRejects(t *testing.T) {
	e := newEnv(t).enrolled()
	e.host.extra = []agent.Service{
		{ID: "tailscaled.service", Kind: "systemd", State: "failed"},
		{ID: "fleet-watch.service", Kind: "systemd", State: "failed"},
		{ID: "com.tailscale.tailscaled", Kind: "launchd", State: "failed"},
		{ID: "com.openssh.sshd", Kind: "launchd", State: "failed"},
		{ID: "dbus-broker.service", Kind: "systemd", State: "running"},
		{ID: "systemd-logind.service", Kind: "systemd", State: "running"},
		{ID: "NetworkManager.service", Kind: "systemd", State: "running"},
	}

	tests := []struct {
		name string
		by   fleettest.Signer
		body string
		code int
	}{
		{"read key", e.read, `{"service":"caddy.service"}`, http.StatusForbidden},
		{"watcher key", e.watcher, `{"service":"caddy.service"}`, http.StatusForbidden},
		{"outsider", fleettest.NewSigner(keys.Action, "outsider"), `{"service":"caddy.service"}`, http.StatusUnauthorized},
		{"undiscovered service", e.action, `{"service":"nginx.service"}`, http.StatusNotFound},
		{"protected service", e.action, `{"service":"tailscaled.service"}`, http.StatusForbidden},
		{"fleet service", e.action, `{"service":"fleet-watch.service"}`, http.StatusForbidden},
		{"protected launchd label", e.action, `{"service":"com.tailscale.tailscaled"}`, http.StatusForbidden},
		{"launchd sshd", e.action, `{"service":"com.openssh.sshd"}`, http.StatusForbidden},
		{"dbus", e.action, `{"service":"dbus-broker.service"}`, http.StatusForbidden},
		{"logind", e.action, `{"service":"systemd-logind.service"}`, http.StatusForbidden},
		{"network manager", e.action, `{"service":"NetworkManager.service"}`, http.StatusForbidden},
		{"template that runs a file as root", e.action, `{"service":"podman-kube@-var-lib-fleet-p.yaml.service"}`, http.StatusForbidden},
		{"root shell", e.action, `{"service":"debug-shell.service"}`, http.StatusForbidden},
		{"bad body", e.action, `not json`, http.StatusBadRequest},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if rec := e.do(tt.by, "POST", "/restart", tt.body); rec.Code != tt.code {
				t.Fatalf("got %d, want %d: %s", rec.Code, tt.code, rec.Body)
			}
		})
	}
	if len(e.host.restarted) != 0 {
		t.Fatalf("restarted %v", e.host.restarted)
	}
}

func TestReboot(t *testing.T) {
	e := newEnv(t).enrolled()

	for _, by := range []fleettest.Signer{e.read, e.watcher} {
		if rec := e.do(by, "POST", "/reboot", ""); rec.Code != http.StatusForbidden {
			t.Fatalf("%s key: %d", by.Key.Role, rec.Code)
		}
	}
	if e.host.rebooted {
		t.Fatal("rebooted without an action key")
	}

	if rec := e.do(e.action, "POST", "/reboot", ""); rec.Code != http.StatusAccepted {
		t.Fatalf("action key: %d %s", rec.Code, rec.Body)
	}
	if !e.host.rebooted {
		t.Fatal("not rebooted")
	}
}

func TestRebootAnnouncesShutdown(t *testing.T) {
	e := newEnv(t).enrolled()
	ts := httptest.NewServer(e.server.Handler())
	t.Cleanup(ts.Close)

	lines := bufio.NewScanner(e.openEvents(ts, e.watcher).Body)
	nextEvent(t, lines, "snapshot")

	if rec := e.do(e.action, "POST", "/reboot", ""); rec.Code != http.StatusAccepted {
		t.Fatalf("reboot: %d %s", rec.Code, rec.Body)
	}
	nextEvent(t, lines, "shutdown")
	for lines.Scan() {
		t.Fatalf("line after shutdown: %s", lines.Bytes())
	}
	if !e.host.rebooted {
		t.Fatal("not rebooted")
	}
}

func TestResetKeys(t *testing.T) {
	e := newEnv(t).enrolled()

	rec := httptest.NewRecorder()
	e.server.ControlHandler().ServeHTTP(rec, httptest.NewRequest("POST", "/reset-keys", nil))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "fleet://enroll?") {
		t.Fatalf("reset-keys: %d %s", rec.Code, rec.Body)
	}

	e.restart()
	if rec := e.do(e.read, "GET", "/status", ""); rec.Code != http.StatusUnauthorized {
		t.Fatalf("old key after reset: %d", rec.Code)
	}
	e.enrolled()
	if rec := e.do(e.read, "GET", "/status", ""); rec.Code != http.StatusOK {
		t.Fatalf("after re-enrolling: %d", rec.Code)
	}
}

func (e *env) openEvents(ts *httptest.Server, by fleettest.Signer) *http.Response {
	e.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	e.t.Cleanup(cancel)

	r, _ := http.NewRequestWithContext(ctx, "GET", ts.URL+"/events", nil)
	by.SignRequest(r, spkiID, e.now)
	resp, err := http.DefaultClient.Do(r)
	if err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(func() { resp.Body.Close() })
	return resp
}

func nextEvent(t *testing.T, lines *bufio.Scanner, kind string) agent.Event {
	t.Helper()
	for lines.Scan() {
		var event agent.Event
		if err := json.Unmarshal(lines.Bytes(), &event); err != nil {
			t.Fatalf("line %s: %v", lines.Bytes(), err)
		}
		if event.Event == kind {
			return event
		}
		if event.Event != "heartbeat" {
			t.Fatalf("got %s, want %s", lines.Bytes(), kind)
		}
	}
	t.Fatalf("stream ended waiting for %s: %v", kind, lines.Err())
	return agent.Event{}
}

func TestEvents(t *testing.T) {
	t.Cleanup(agent.SetEventIntervals(20*time.Millisecond, time.Hour))
	e := newEnv(t).enrolled()
	ts := httptest.NewServer(e.server.Handler())
	t.Cleanup(ts.Close)

	if resp := e.openEvents(ts, fleettest.NewSigner(keys.Status, "outsider")); resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("outsider: %d", resp.StatusCode)
	}
	if resp := e.openEvents(ts, e.action); resp.StatusCode != http.StatusForbidden {
		t.Fatalf("action key: %d", resp.StatusCode)
	}

	resp := e.openEvents(ts, e.watcher)
	if resp.StatusCode != http.StatusOK || resp.Header.Get("Content-Type") != "application/x-ndjson" {
		t.Fatalf("watcher: %d %s", resp.StatusCode, resp.Header.Get("Content-Type"))
	}
	lines := bufio.NewScanner(resp.Body)

	snapshot := nextEvent(t, lines, "snapshot")
	if snapshot.Status == nil || len(snapshot.Status.Services) != 4 || snapshot.Status.KeysetVersion != 1 || snapshot.Status.BootID == "" {
		t.Fatalf("snapshot %+v", snapshot.Status)
	}

	services, _ := e.host.Services(t.Context())
	services[1].State = "running"
	services[1].Restarts = 4
	e.host.changes <- services
	change := nextEvent(t, lines, "service")
	if change.Service == nil || change.Service.ID != "backup.service" || change.Service.State != "running" || change.Service.Restarts != 4 {
		t.Fatalf("change %+v", change.Service)
	}

	e.host.changes <- slices.Clone(services)
	e.host.changes <- append(services, agent.Service{ID: "new.service", Kind: "systemd", Group: "services", State: "running"})
	if added := nextEvent(t, lines, "snapshot"); len(added.Status.Services) != 5 {
		t.Fatalf("snapshot after a new service has %d services", len(added.Status.Services))
	}

	if heartbeat := nextEvent(t, lines, "heartbeat"); !heartbeat.Time.Equal(e.now) {
		t.Fatalf("heartbeat time %s", heartbeat.Time)
	}

	v2, _ := json.Marshal(e.action.SignSet(2, e.read, e.action))
	if rec := e.do(e.action, "PUT", "/keyset", string(v2)); rec.Code != http.StatusNoContent {
		t.Fatalf("v2: %d %s", rec.Code, rec.Body)
	}
	for lines.Scan() {
	}
	if lines.Err() != nil {
		t.Fatalf("stream of a revoked key did not end cleanly: %v", lines.Err())
	}
}

func TestEveryWatcherGetsOneEventStream(t *testing.T) {
	e := newEnv(t)
	watchers := []fleettest.Signer{}
	for range 5 {
		watchers = append(watchers, fleettest.NewSigner(keys.Status, "watcher"))
	}
	if rec := e.enroll(e.openEnrollment(), e.action.SignSet(1, append([]fleettest.Signer{e.action}, watchers...)...)); rec.Code != http.StatusOK {
		t.Fatalf("enroll: %d %s", rec.Code, rec.Body)
	}
	ts := httptest.NewServer(e.server.Handler())
	t.Cleanup(ts.Close)

	replaced := bufio.NewScanner(e.openEvents(ts, watchers[0]).Body)
	nextEvent(t, replaced, "snapshot")
	nextEvent(t, bufio.NewScanner(e.openEvents(ts, watchers[0]).Body), "snapshot")
	for replaced.Scan() {
	}

	for _, w := range watchers[1:] {
		nextEvent(t, bufio.NewScanner(e.openEvents(ts, w).Body), "snapshot")
	}
}

func TestRevokedKeyLosesOpenStreams(t *testing.T) {
	e := newEnv(t).enrolled()
	ts := httptest.NewServer(e.server.Handler())
	t.Cleanup(ts.Close)

	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	t.Cleanup(cancel)
	r, _ := http.NewRequestWithContext(ctx, "GET", ts.URL+"/logs?service=caddy.service&follow=true", nil)
	e.read.SignRequest(r, spkiID, e.now)
	resp, err := http.DefaultClient.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	logs := bufio.NewScanner(resp.Body)
	for range 2 {
		if !logs.Scan() {
			t.Fatalf("follow ended early: %v", logs.Err())
		}
	}

	events := bufio.NewScanner(e.openEvents(ts, e.watcher).Body)
	nextEvent(t, events, "snapshot")

	v2, _ := json.Marshal(e.action.SignSet(2, e.action))
	if rec := e.do(e.action, "PUT", "/keyset", string(v2)); rec.Code != http.StatusNoContent {
		t.Fatalf("v2: %d %s", rec.Code, rec.Body)
	}

	for name, lines := range map[string]*bufio.Scanner{"log follow": logs, "event stream": events} {
		for lines.Scan() {
		}
		if lines.Err() != nil {
			t.Errorf("%s of a revoked key did not end: %v", name, lines.Err())
		}
	}
}
