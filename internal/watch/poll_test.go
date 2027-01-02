package watch_test

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/apns"
	"github.com/gustaferiksson/fleet/internal/fleettest"
	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/sign"
	"github.com/gustaferiksson/fleet/internal/watch"
)

var update = flag.Bool("update", false, "rewrite protocol/fixtures/hosts.json and history.json")

type fakeAgent struct {
	spki     string
	verifier *sign.Verifier
	server   *httptest.Server
	state    string
	isAsking bool
	isAway   bool
	events   chan string

	mu     sync.Mutex
	keyset keys.Set
}

func newFakeAgent(t *testing.T, keyset keys.Set, now func() time.Time) (*fakeAgent, string) {
	agent := &fakeAgent{keyset: keyset, state: "failed", events: make(chan string)}
	agent.server = httptest.NewUnstartedServer(agent)
	agent.server.EnableHTTP2 = true
	agent.server.StartTLS()
	t.Cleanup(agent.server.Close)

	agent.spki = keys.ID(agent.server.Certificate().RawSubjectPublicKeyInfo)
	agent.verifier = sign.NewVerifier(agent.spki, now)
	return agent, strings.TrimPrefix(agent.server.URL, "https://")
}

func (a *fakeAgent) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if a.isAway {
		panic(http.ErrAbortHandler)
	}

	a.mu.Lock()
	keyset := a.keyset
	a.mu.Unlock()

	if _, err := a.verifier.Verify(w, r, func() keys.Set { return keyset }, keys.Status); err != nil {
		http.Error(w, err.Error(), http.StatusUnauthorized)
		return
	}

	if r.Method == http.MethodPut {
		var next keys.Set
		json.NewDecoder(r.Body).Decode(&next)
		a.mu.Lock()
		defer a.mu.Unlock()
		if err := keys.Accept(a.keyset, next); err != nil {
			http.Error(w, err.Error(), http.StatusConflict)
			return
		}
		a.keyset = next
		w.WriteHeader(http.StatusNoContent)
		return
	}

	status := fmt.Sprintf(`{"name":"juno","bootId":"b1","keysetVersion":%d,"needsApproval":%t,"disk":{"usedBytes":1,"totalBytes":10},"services":[{"id":"backup.service","kind":"systemd","group":"services","state":%q,"restarts":0}]}`, keyset.Version, a.isAsking, a.state)
	if r.URL.Path != "/events" {
		fmt.Fprint(w, status)
		return
	}

	if r.ProtoMajor != 2 {
		http.Error(w, "events need HTTP/2", http.StatusHTTPVersionNotSupported)
		return
	}

	flusher := http.NewResponseController(w)
	fmt.Fprintf(w, `{"event":"snapshot","status":%s}`+"\n", status)
	flusher.Flush()
	for {
		select {
		case <-r.Context().Done():
			return
		case line := <-a.events:
			fmt.Fprintln(w, line)
			flusher.Flush()
		}
	}
}

type sent struct {
	token string
	body  string
}

type fakePusher struct {
	mu   sync.Mutex
	sent []sent
}

func (p *fakePusher) Send(_ context.Context, _, token string, n apns.Notification) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.sent = append(p.sent, sent{token: token[:4], body: n.Title + ": " + n.Body})
	if strings.HasPrefix(token, "dead") {
		return apns.ErrBadToken
	}
	return nil
}

func (p *fakePusher) take() []sent {
	p.mu.Lock()
	defer p.mu.Unlock()
	out := p.sent
	p.sent = nil
	return out
}

type pollEnv struct {
	*env
	push *fakePusher
}

func newPollEnv(t *testing.T, primary *watch.Peer) *pollEnv {
	e := &pollEnv{env: newEnv(t), push: &fakePusher{}}
	server, err := watch.NewServer(watch.Options{Name: "atlas", Listen: "100.64.0.1:7444", StateDir: e.state, Primary: primary, Now: func() time.Time { return e.now }}, watchSPKI, e.push)
	if err != nil {
		t.Fatal(err)
	}
	e.server = server
	e.enrolled()

	for _, token := range []string{"dead", "beef"} {
		device := `{"token":"` + token + strings.Repeat("ab", 32) + `","environment":"sandbox"}`
		if rec := e.do(&e.read, "POST", "/devices", device); rec.Code != http.StatusNoContent {
			t.Fatalf("device: %d %s", rec.Code, rec.Body)
		}
	}
	return e
}

func (e *pollEnv) setHosts(hosts ...watch.Peer) {
	body, _ := json.Marshal(hosts)
	if rec := e.do(&e.action, "PUT", "/hosts", string(body)); rec.Code != http.StatusNoContent {
		e.t.Fatalf("hosts: %d %s", rec.Code, rec.Body)
	}
}

func (e *pollEnv) signedSet(version int, members ...keys.Key) keys.Set {
	set := keys.Set{Version: version, Keys: members, SignedBy: e.action.Key.ID}
	set.Signature = e.action.Sign(set.Message())
	return set
}

func TestPollPinsSignsPushesKeysetAndAlerts(t *testing.T) {
	e := newPollEnv(t, nil)
	ipad := fleettest.NewSigner(keys.Read, "iPad")
	agent, addr := newFakeAgent(t, e.signedSet(1, e.read.Key, e.action.Key, e.statusKey), func() time.Time { return e.now })

	if rec := e.do(&e.action, "PUT", "/keyset", e.keyset(2, e.read.Key, e.action.Key, e.statusKey, ipad.Key)); rec.Code != http.StatusNoContent {
		t.Fatalf("watcher keyset: %d %s", rec.Code, rec.Body)
	}
	e.setHosts(
		watch.Peer{Name: "juno", Addr: addr, SPKI: agent.spki},
		watch.Peer{Name: "imposter", Addr: addr, SPKI: strings.Repeat("A", 43)},
	)

	e.server.Poll(context.Background())
	if agent.keyset.Version != 2 {
		t.Fatalf("agent key set v%d, want v2 pushed", agent.keyset.Version)
	}
	want := []sent{{"dead", "juno: backup.service failed"}, {"beef", "juno: backup.service failed"}}
	if got := e.push.take(); !slices.Equal(got, want) {
		t.Fatalf("first poll pushed %v", got)
	}

	e.now = e.now.Add(time.Minute)
	e.server.Poll(context.Background())
	e.now = e.now.Add(time.Minute)
	e.server.Poll(context.Background())
	if got := e.push.take(); !slices.Equal(got, []sent{{"beef", "imposter: Unreachable"}}) {
		t.Fatalf("third poll pushed %v (dead token must be dropped)", got)
	}

	rec := e.do(&e.read, "GET", "/hosts", "")
	if !strings.Contains(rec.Body.String(), `"name":"juno"`) || !strings.Contains(rec.Body.String(), `"state":"unreachable"`) {
		t.Fatalf("hosts: %s", rec.Body)
	}
}

func TestSecondaryTakesOverAfterThreeMinutes(t *testing.T) {
	primary := &watch.Peer{Name: "atlas", Addr: "127.0.0.1:1", SPKI: strings.Repeat("A", 43)}
	e := newPollEnv(t, primary)
	agent, addr := newFakeAgent(t, e.signedSet(1, e.read.Key, e.action.Key, e.statusKey), func() time.Time { return e.now })
	e.setHosts(watch.Peer{Name: "juno", Addr: addr, SPKI: agent.spki})

	var pushed [][]sent
	for range 4 {
		e.server.CheckWatchers(context.Background())
		e.server.Poll(context.Background())
		pushed = append(pushed, e.push.take())
		e.now = e.now.Add(time.Minute)
	}

	want := [][]sent{
		nil,
		nil,
		{{"dead", "atlas: Watcher unreachable"}, {"beef", "atlas: Watcher unreachable"}},
		{{"beef", "juno: backup.service failed"}},
	}
	for i := range want {
		if !slices.Equal(pushed[i], want[i]) {
			t.Fatalf("poll %d pushed %v, want %v", i+1, pushed[i], want[i])
		}
	}

	var history []watch.HistoryEntry
	json.Unmarshal(e.do(&e.read, "GET", "/history", "").Body.Bytes(), &history)
	if len(history) != 2 || history[0].Kind != watch.WatcherUnreachable || history[1].Kind != watch.ServiceFailed {
		t.Fatalf("history %v, want only what this watcher pushed", history)
	}
}

func TestAFlappingServiceDoesNotHideAnOutage(t *testing.T) {
	e := newPollEnv(t, nil)
	agent, addr := newFakeAgent(t, e.signedSet(1, e.read.Key, e.action.Key, e.statusKey), func() time.Time { return e.now })
	e.setHosts(watch.Peer{Name: "juno", Addr: addr, SPKI: agent.spki})

	for i := range 100 {
		agent.state = []string{"failed", "running"}[i%2]
		e.server.Poll(context.Background())
		e.now = e.now.Add(5 * time.Second)
	}
	if got := len(e.push.take()); got != 61 {
		t.Fatalf("%d pushes, want 60 and the one to the dead token", got)
	}

	agent.server.Close()
	for range 3 {
		e.server.Poll(context.Background())
		e.now = e.now.Add(time.Minute)
	}
	if got := e.push.take(); !slices.Equal(got, []sent{{"beef", "juno: Unreachable"}}) {
		t.Fatalf("pushed %v, want the outage", got)
	}
}

func TestHostsGolden(t *testing.T) {
	e := newPollEnv(t, nil)
	e.now = e.now.UTC()
	agent, addr := newFakeAgent(t, e.signedSet(1, e.read.Key, e.action.Key, e.statusKey), func() time.Time { return e.now })
	juno := watch.Peer{Name: "juno", Addr: addr, SPKI: agent.spki}
	pi := watch.Peer{Name: "pi", Addr: "127.0.0.1:1", SPKI: keys.ID([]byte("pi")), Group: "Home", Device: "pi-zero-2-w"}
	macbook := watch.Peer{Name: "macbook", Addr: "127.0.0.1:1", SPKI: keys.ID([]byte("macbook")), Quiet: true, Label: "Work laptop"}

	e.setHosts(juno, pi, macbook)
	for range 3 {
		e.server.Poll(context.Background())
		e.now = e.now.Add(time.Minute)
	}

	want := []sent{{"dead", "juno: backup.service failed"}, {"beef", "juno: backup.service failed"}, {"beef", "pi: Unreachable"}}
	if got := e.push.take(); !slices.Equal(got, want) {
		t.Fatalf("pushed %v, want nothing about the quiet macbook", got)
	}

	juno.Addr, juno.SPKI, pi.Addr, macbook.Addr = "100.64.0.2:7443", keys.ID([]byte("juno")), "100.64.0.3:7443", "100.64.0.4:7443"
	e.setHosts(juno, pi, macbook)

	e.checkGolden("/hosts", "hosts.json")
}

func TestHistoryKeepsPushedEventsAcrossARestart(t *testing.T) {
	e := newPollEnv(t, nil)
	e.now = e.now.UTC()
	agent, addr := newFakeAgent(t, e.signedSet(1, e.read.Key, e.action.Key, e.statusKey), func() time.Time { return e.now })
	e.setHosts(watch.Peer{Name: "juno", Addr: addr, SPKI: agent.spki}, watch.Peer{Name: "pi", Addr: "127.0.0.1:1", SPKI: keys.ID([]byte("pi"))})

	e.server.Poll(context.Background())
	agent.state = "running"
	for range 2 {
		e.now = e.now.Add(time.Minute)
		e.server.Poll(context.Background())
	}
	e.restart()

	e.checkGolden("/history", "history.json")
}

func (e *pollEnv) checkGolden(endpoint, fixture string) {
	e.t.Helper()
	rec := e.do(&e.read, "GET", endpoint, "")
	var got bytes.Buffer
	if err := json.Indent(&got, rec.Body.Bytes(), "", "  "); err != nil {
		e.t.Fatalf("%d %s: %v", rec.Code, rec.Body, err)
	}

	path := filepath.Join("..", "..", "protocol", "fixtures", fixture)
	if *update {
		os.WriteFile(path, got.Bytes(), 0o644)
	}
	want, err := os.ReadFile(path)
	if err != nil {
		e.t.Fatal(err)
	}
	if !bytes.Equal(got.Bytes(), want) {
		e.t.Fatalf("%s differs from %s (run with -update):\n%s", endpoint, path, got.String())
	}
}

func (e *pollEnv) monitor(silence, reconnect time.Duration) {
	e.t.Cleanup(watch.SetStreamTiming(silence, reconnect))

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		e.server.Monitor(ctx)
		close(done)
	}()
	e.t.Cleanup(func() {
		cancel()
		<-done
	})
}

func (e *pollEnv) awaitPush(body string) {
	e.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	var seen []sent
	for time.Now().Before(deadline) {
		seen = append(seen, e.push.take()...)
		if slices.Contains(seen, sent{"beef", body}) {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	e.t.Fatalf("no push %q, got %v", body, seen)
}

func TestStreamAlertsAndDrop(t *testing.T) {
	e := newPollEnv(t, nil)
	agent, addr := newFakeAgent(t, e.signedSet(1, e.read.Key, e.action.Key, e.statusKey), func() time.Time { return e.now })
	agent.state = "running"
	e.setHosts(watch.Peer{Name: "juno", Addr: addr, SPKI: agent.spki})
	e.monitor(time.Minute, 50*time.Millisecond)

	agent.events <- `{"event":"heartbeat","time":"2027-01-15T08:00:00Z"}`
	agent.events <- `{"event":"service","time":"2027-01-15T08:00:00Z","service":{"id":"backup.service","kind":"systemd","group":"services","state":"failed","restarts":0}}`
	e.awaitPush("juno: backup.service failed")

	dropped := time.Now()
	agent.server.CloseClientConnections()
	agent.server.Close()
	e.awaitPush("juno: Unreachable")
	if elapsed := time.Since(dropped); elapsed < 150*time.Millisecond {
		t.Fatalf("unreachable %s after the drop, before three reconnects", elapsed)
	}
}

func TestStreamSilenceIsUnreachable(t *testing.T) {
	e := newPollEnv(t, nil)
	agent, addr := newFakeAgent(t, e.signedSet(1, e.read.Key, e.action.Key, e.statusKey), func() time.Time { return e.now })
	agent.state = "running"
	e.setHosts(watch.Peer{Name: "juno", Addr: addr, SPKI: agent.spki})
	e.monitor(100*time.Millisecond, time.Minute)

	e.awaitPush("juno: Unreachable")
	rec := e.do(&e.read, "GET", "/hosts", "")
	if !strings.Contains(rec.Body.String(), `"state":"unreachable"`) {
		t.Fatalf("hosts: %s", rec.Body)
	}
}

func TestRevokedDeviceGetsNoPushes(t *testing.T) {
	e := newPollEnv(t, nil)
	ipad := fleettest.NewSigner(keys.Read, "iPad")
	if rec := e.do(&e.action, "PUT", "/keyset", e.keyset(2, e.read.Key, e.action.Key, e.statusKey, ipad.Key)); rec.Code != http.StatusNoContent {
		t.Fatalf("v2: %d %s", rec.Code, rec.Body)
	}
	device := `{"token":"cafe` + strings.Repeat("ab", 32) + `","environment":"sandbox","keyId":"` + e.read.Key.ID + `"}`
	if rec := e.do(&ipad, "POST", "/devices", device); rec.Code != http.StatusNoContent {
		t.Fatalf("iPad device: %d %s", rec.Code, rec.Body)
	}
	if rec := e.do(&e.action, "PUT", "/keyset", e.keyset(3, e.read.Key, e.action.Key, e.statusKey)); rec.Code != http.StatusNoContent {
		t.Fatalf("v3 without the iPad: %d %s", rec.Code, rec.Body)
	}

	agent, addr := newFakeAgent(t, e.signedSet(3, e.read.Key, e.action.Key, e.statusKey), func() time.Time { return e.now })
	e.setHosts(watch.Peer{Name: "juno", Addr: addr, SPKI: agent.spki})
	e.server.Poll(context.Background())

	want := []sent{{"dead", "juno: backup.service failed"}, {"beef", "juno: backup.service failed"}}
	if got := e.push.take(); !slices.Equal(got, want) {
		t.Fatalf("pushed %v, want none to the revoked iPad", got)
	}
}

func TestAMacIsNotNotifiedAboutItsOwnDialogs(t *testing.T) {
	e := newPollEnv(t, nil)
	device := `{"token":"cafe` + strings.Repeat("ab", 32) + `","environment":"sandbox","host":"juno"}`
	if rec := e.do(&e.read, "POST", "/devices", device); rec.Code != http.StatusNoContent {
		t.Fatalf("device: %d %s", rec.Code, rec.Body)
	}

	agent, addr := newFakeAgent(t, e.signedSet(1, e.read.Key, e.action.Key, e.statusKey), func() time.Time { return e.now })
	agent.state, agent.isAsking = "running", true
	e.setHosts(watch.Peer{Name: "juno", Addr: addr, SPKI: agent.spki}, watch.Peer{Name: "studio", Addr: addr, SPKI: agent.spki})
	e.server.Poll(context.Background())

	got := e.push.take()
	for _, want := range []sent{{"beef", "juno: Waiting for your approval"}, {"cafe", "studio: Waiting for your approval"}} {
		if !slices.Contains(got, want) {
			t.Errorf("pushed %v, want %v in it", got, want)
		}
	}
	if slices.Contains(got, sent{"cafe", "juno: Waiting for your approval"}) {
		t.Errorf("pushed %v, want none to juno about its own dialog", got)
	}
}
