package watch_test

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/fleettest"
	"github.com/gustaferiksson/fleet/internal/keys"
	"github.com/gustaferiksson/fleet/internal/lan"
	"github.com/gustaferiksson/fleet/internal/sign"
	"github.com/gustaferiksson/fleet/internal/watch"
)

type node struct {
	peer    watch.Peer
	cert    tls.Certificate
	state   string
	primary *watch.Peer
	push    *fakePusher
	server  *watch.Server
	web     *httptest.Server
	key     keys.Key
	refuses string
	dial    lan.DialFunc
}

type fleet struct {
	t      *testing.T
	now    time.Time
	read   fleettest.Signer
	action fleettest.Signer
	nodes  []*node
	agent  *fakeAgent
	hosts  []watch.Peer
}

type signedList struct {
	Target    string `json:"target"`
	Key       string `json:"key"`
	Time      int64  `json:"time"`
	Nonce     string `json:"nonce"`
	Signature string `json:"signature"`
	Body      []byte `json:"body"`
}

func newFleet(t *testing.T, names ...string) *fleet {
	f := newEnrolledFleet(t, names...)
	f.publish(2, f.nodes...)
	f.put("/watchers", f.watchers(), f.nodes...)
	f.put("/hosts", f.hosts, f.nodes...)
	return f
}

func newEnrolledFleet(t *testing.T, names ...string) *fleet {
	f := &fleet{
		t:      t,
		now:    time.Unix(1_800_000_000, 0),
		read:   fleettest.NewSigner(keys.Read, "iPhone"),
		action: fleettest.NewSigner(keys.Action, "iPhone"),
	}
	for _, name := range names {
		listener, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		addr := listener.Addr().String()
		listener.Close()

		cert, spki := watch.NewIdentity(name)
		n := &node{peer: watch.Peer{Name: strings.TrimPrefix(name, "keyless "), Addr: addr, SPKI: spki}, cert: cert, state: t.TempDir()}
		if !strings.HasPrefix(name, "keyless ") {
			n.push = &fakePusher{}
		}
		f.nodes = append(f.nodes, n)
		f.start(n)
		f.enroll(n)
	}

	agent, addr := newFakeAgent(t, f.keyset(2), func() time.Time { return f.now })
	agent.state = "running"
	f.agent = agent
	f.hosts = []watch.Peer{{Name: "pi", Addr: addr, SPKI: agent.spki}}
	return f
}

func (f *fleet) start(n *node) {
	f.t.Helper()
	opts := watch.Options{Name: n.peer.Name, Listen: n.peer.Addr, StateDir: n.state, Primary: n.primary, Now: func() time.Time { return f.now }, Dial: n.dial}
	var push watch.Pusher
	if n.push != nil {
		push = n.push
	}
	server, err := watch.NewServer(opts, n.peer.SPKI, push)
	if err != nil {
		f.t.Fatal(err)
	}
	listener, err := net.Listen("tcp", n.peer.Addr)
	if err != nil {
		f.t.Fatal(err)
	}

	handler := server.Handler()
	n.server = server
	n.web = &httptest.Server{Listener: listener, TLS: &tls.Config{Certificates: []tls.Certificate{n.cert}}, EnableHTTP2: true, Config: &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if n.refuses != "" && r.Header.Get("Fleet-Key") == n.refuses {
				panic(http.ErrAbortHandler)
			}
			handler.ServeHTTP(w, r)
		}),
	}}
	n.web.StartTLS()
	f.t.Cleanup(n.web.Close)
}

func (f *fleet) stop(n *node) {
	n.web.Close()
	n.server = nil
}

func (f *fleet) enroll(n *node) {
	f.t.Helper()
	rec := httptest.NewRecorder()
	n.server.ControlHandler().ServeHTTP(rec, httptest.NewRequest("POST", "/enroll", nil))
	var opened struct{ URL string }
	json.Unmarshal(rec.Body.Bytes(), &opened)
	link, _ := url.Parse(opened.URL)

	body, _ := json.Marshal(map[string]any{"token": link.Query().Get("token"), "keyset": f.action.SignSet(1, f.read, f.action)})
	rec = httptest.NewRecorder()
	n.server.Handler().ServeHTTP(rec, httptest.NewRequest("POST", "/enroll", bytes.NewReader(body)))
	var enrolled struct{ Key keys.Key }
	if err := json.Unmarshal(rec.Body.Bytes(), &enrolled); err != nil {
		f.t.Fatalf("enroll %s: %d %s", n.peer.Name, rec.Code, rec.Body)
	}
	n.key = enrolled.Key

	device := `{"token":"beef` + strings.Repeat("ab", 32) + `","environment":"sandbox"}`
	if rec := f.do(n, f.read, "POST", "/devices", device); rec.Code != http.StatusNoContent {
		f.t.Fatalf("device at %s: %d %s", n.peer.Name, rec.Code, rec.Body)
	}
}

func (f *fleet) do(n *node, by fleettest.Signer, method, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	by.SignRequest(r, n.peer.SPKI, f.now)
	rec := httptest.NewRecorder()
	n.server.Handler().ServeHTTP(rec, r)
	return rec
}

func (f *fleet) put(path string, value any, nodes ...*node) {
	f.t.Helper()
	body, _ := json.Marshal(value)
	for _, n := range nodes {
		if rec := f.do(n, f.action, "PUT", path, string(body)); rec.Code != http.StatusNoContent {
			f.t.Fatalf("PUT %s to %s: %d %s", path, n.peer.Name, rec.Code, rec.Body)
		}
	}
}

func (f *fleet) keyset(version int, more ...keys.Key) keys.Set {
	members := []keys.Key{f.read.Key, f.action.Key}
	for _, n := range f.nodes {
		members = append(members, n.key)
	}
	set := keys.Set{Version: version, Keys: append(members, more...), SignedBy: f.action.Key.ID}
	set.Signature = f.action.Sign(set.Message())
	return set
}

func (f *fleet) publish(version int, nodes ...*node) {
	f.t.Helper()
	f.put("/keyset", f.keyset(version), nodes...)
}

func (f *fleet) watchers() []watch.Peer {
	var peers []watch.Peer
	for _, n := range f.nodes {
		peers = append(peers, n.peer)
	}
	return peers
}

func (f *fleet) minutes(count int) []string {
	var pushed []string
	for range count {
		f.now = f.now.Add(time.Minute)
		for _, n := range f.nodes {
			if n.server == nil {
				continue
			}
			n.server.CheckWatchers(context.Background())
			n.server.Poll(context.Background())
			if n.push == nil {
				continue
			}
			for _, push := range n.push.take() {
				pushed = append(pushed, n.peer.Name+" sent "+push.body)
			}
		}
	}
	return pushed
}

func (f *fleet) expect(got []string, want ...string) {
	f.t.Helper()
	if !slices.Equal(got, want) {
		f.t.Fatalf("got %q, want %q", got, want)
	}
}

func (f *fleet) health(n *node) (health struct {
	Primary                 bool
	KeysetVersion           int
	WatchersTime, HostsTime int64
}) {
	json.Unmarshal(f.do(n, f.read, "GET", "/health", "").Body.Bytes(), &health)
	return health
}

func (f *fleet) history(n *node) []string {
	var entries []watch.HistoryEntry
	json.Unmarshal(f.do(n, f.read, "GET", "/history", "").Body.Bytes(), &entries)
	var out []string
	for _, entry := range entries {
		out = append(out, entry.Host+": "+entry.Message)
	}
	return out
}

func TestOneOfThreeWatchersSends(t *testing.T) {
	for _, order := range []string{"first to last", "last to first"} {
		t.Run(order, func(t *testing.T) {
			f := newFleet(t, "vega", "juno", "studio")
			vega, juno, studio := f.nodes[0], f.nodes[1], f.nodes[2]
			if order == "last to first" {
				slices.Reverse(f.nodes)
			}
			f.expect(f.minutes(2))

			f.agent.state = "failed"
			f.expect(f.minutes(6), "vega sent pi: backup.service failed")
			f.agent.state = "running"
			f.expect(f.minutes(6), "vega sent pi: backup.service recovered")

			f.stop(vega)
			f.agent.state = "failed"
			f.expect(f.minutes(2))
			f.expect(f.minutes(1), "juno sent pi: backup.service failed", "juno sent vega: Watcher unreachable")
			f.agent.state = "running"
			f.expect(f.minutes(10), "juno sent pi: backup.service recovered")

			f.stop(juno)
			f.agent.state = "failed"
			f.expect(f.minutes(2))
			f.expect(f.minutes(1), "studio sent pi: backup.service failed", "studio sent juno: Watcher unreachable")
			f.agent.state = "running"
			f.expect(f.minutes(10), "studio sent pi: backup.service recovered")

			f.start(vega)
			f.expect(f.minutes(1), "studio sent vega: Watcher reachable again")
			f.agent.state = "failed"
			f.expect(f.minutes(5), "vega sent pi: backup.service failed", "vega sent juno: Watcher unreachable")

			f.start(juno)
			returned := f.minutes(5)
			slices.Sort(returned)
			f.expect(returned, "juno sent vega: Watcher reachable again", "vega sent juno: Watcher reachable again")
			f.expect(f.history(studio), "pi: backup.service failed", "juno: Watcher unreachable", "pi: backup.service recovered", "vega: Watcher reachable again")
		})
	}
}

func TestTheThirdWatcherSendsWhenBothBeforeItGoAway(t *testing.T) {
	f := newFleet(t, "vega", "juno", "studio")
	f.expect(f.minutes(2))

	f.stop(f.nodes[0])
	f.stop(f.nodes[1])
	f.agent.state = "failed"
	f.expect(f.minutes(2))
	f.expect(f.minutes(1), "studio sent pi: backup.service failed", "studio sent vega: Watcher unreachable", "studio sent juno: Watcher unreachable")
	f.expect(f.minutes(5))
}

func TestNothingIsLostWhenTwoWatchersGoAwayInTurn(t *testing.T) {
	f := newFleet(t, "vega", "juno", "studio")
	f.expect(f.minutes(2))

	f.stop(f.nodes[0])
	f.agent.state = "failed"
	f.expect(f.minutes(2))
	f.stop(f.nodes[1])
	f.expect(f.minutes(2))
	f.expect(f.minutes(1), "studio sent pi: backup.service failed", "studio sent vega: Watcher unreachable", "studio sent juno: Watcher unreachable")
	f.expect(f.minutes(5))
}

func TestAWatcherWithoutAPushKeyLeavesSendingToTheNext(t *testing.T) {
	f := newFleet(t, "keyless vega", "juno", "studio")
	f.agent.state = "failed"
	f.expect(f.minutes(2), "juno sent pi: backup.service failed")
	if got := f.history(f.nodes[0]); got != nil {
		t.Fatalf("vega kept %q too", got)
	}

	f.stop(f.nodes[2])
	f.expect(f.minutes(5), "juno sent studio: Watcher unreachable")

	f.stop(f.nodes[1])
	f.agent.state = "running"
	f.minutes(3)
	if got, want := f.history(f.nodes[0]), []string{"pi: backup.service recovered", "juno: Watcher unreachable"}; !slices.Equal(got, want) {
		t.Fatalf("history of vega alone %q, want %q", got, want)
	}
}

func TestWatchersThatCannotReachEachOtherBothSend(t *testing.T) {
	f := newFleet(t, "vega", "juno", "studio")
	vega, juno := f.nodes[0], f.nodes[1]
	f.expect(f.minutes(2))

	vega.refuses, juno.refuses = juno.key.ID, vega.key.ID
	f.expect(f.minutes(5), "vega sent juno: Watcher unreachable", "juno sent vega: Watcher unreachable")
	f.agent.state = "failed"
	f.expect(f.minutes(20), "vega sent pi: backup.service failed", "juno sent pi: backup.service failed")
}

func TestAWatcherThatOnlyReachesTheSecondStaysSilent(t *testing.T) {
	f := newFleet(t, "vega", "juno", "studio")
	f.expect(f.minutes(2))

	f.nodes[0].refuses = f.nodes[2].key.ID
	f.agent.state = "failed"
	f.expect(f.minutes(30), "vega sent pi: backup.service failed")
}

func TestARestartDoesNotRepeatWatcherAlerts(t *testing.T) {
	f := newFleet(t, "vega", "juno")
	vega, juno := f.nodes[0], f.nodes[1]
	f.stop(vega)
	f.expect(f.minutes(3), "juno sent vega: Watcher unreachable")

	f.stop(juno)
	f.start(juno)
	f.expect(f.minutes(6))
	f.start(vega)
	f.expect(f.minutes(6), "juno sent vega: Watcher reachable again")
}

func TestAConfiguredPrimaryCountsUntilTheListArrives(t *testing.T) {
	f := newEnrolledFleet(t, "vega", "juno")
	vega, juno := f.nodes[0], f.nodes[1]
	f.stop(juno)
	juno.primary = &vega.peer
	f.start(juno)
	f.publish(2, f.nodes...)
	f.put("/hosts", f.hosts, f.nodes...)

	f.agent.state = "failed"
	f.expect(f.minutes(5), "vega sent pi: backup.service failed")
	if f.health(juno).Primary || !f.health(vega).Primary {
		t.Fatal("juno must not call itself primary next to vega")
	}

	f.put("/watchers", []watch.Peer{juno.peer, vega.peer}, f.nodes...)
	f.minutes(1)
	f.agent.state = "running"
	f.expect(f.minutes(5), "juno sent pi: backup.service recovered")
	if !f.health(juno).Primary || f.health(vega).Primary {
		t.Fatal("juno is first in the list and still not primary")
	}
}

func TestWatchersFromBeforeTheList(t *testing.T) {
	tests := []struct {
		name    string
		primary bool
		first   bool
		want    []string
	}{
		{"primary first", true, true, nil},
		{"secondary second", false, false, []string{"juno sent pi: backup.service failed"}},
		{"secondary first", false, true, []string{"juno sent pi: backup.service failed"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			f := newEnrolledFleet(t, "juno")
			old := f.rogue("vega", map[string]any{"/health": map[string]any{"name": "vega", "primary": tt.primary, "push": true}})
			f.publish(2, f.nodes...)
			list := []watch.Peer{f.nodes[0].peer, old}
			if tt.first {
				slices.Reverse(list)
			}
			f.put("/watchers", list, f.nodes...)
			f.put("/hosts", f.hosts, f.nodes...)

			f.agent.state = "failed"
			f.expect(f.minutes(20), tt.want...)
		})
	}
}

func TestAWatcherThatWasAwayGetsTheNewestLists(t *testing.T) {
	f := newFleet(t, "vega", "juno", "studio")
	vega, juno, studio := f.nodes[0], f.nodes[1], f.nodes[2]
	f.expect(f.minutes(1))

	f.stop(vega)
	f.publish(3, juno, studio)
	f.put("/watchers", []watch.Peer{vega.peer, studio.peer, juno.peer}, studio)
	hosts := append(slices.Clone(f.hosts), watch.Peer{Name: "atlas", Addr: "127.0.0.1:1", SPKI: keys.ID([]byte("atlas"))})
	f.put("/hosts", hosts, studio)

	f.start(vega)
	f.minutes(1)
	want := f.health(studio)
	for _, n := range []*node{vega, juno} {
		if got := f.health(n); got.KeysetVersion != 3 || got.WatchersTime != want.WatchersTime || got.HostsTime != want.HostsTime {
			t.Fatalf("%s has %+v, want %+v", n.peer.Name, got, want)
		}
		if rec := f.do(n, f.read, "GET", "/hosts", ""); !strings.Contains(rec.Body.String(), "atlas") {
			t.Fatalf("%s follows %s", n.peer.Name, rec.Body)
		}
	}

	var passed signedList
	json.Unmarshal(f.do(vega, f.read, "GET", "/hosts/signed", "").Body.Bytes(), &passed)
	message := sign.Message(studio.peer.SPKI, "PUT", "/hosts", strconv.FormatInt(passed.Time, 10), passed.Nonce, passed.Body)
	if err := f.action.Key.Verify(message, passed.Signature); err != nil || passed.Target != studio.peer.SPKI {
		t.Fatalf("vega passes on a list for %s: %v", passed.Target, err)
	}
}

func (f *fleet) rogue(name string, answers map[string]any) watch.Peer {
	cert, spki := watch.NewIdentity(name)
	web := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		answer, found := answers[r.URL.Path]
		if !found {
			http.NotFound(w, r)
			return
		}
		json.NewEncoder(w).Encode(answer)
	}))
	web.TLS = &tls.Config{Certificates: []tls.Certificate{cert}}
	web.StartTLS()
	f.t.Cleanup(web.Close)
	return watch.Peer{Name: name, Addr: strings.TrimPrefix(web.URL, "https://"), SPKI: spki}
}

func signList(by fleettest.Signer, target, path, body string, at time.Time) signedList {
	nonce := strings.Repeat("A", 22)
	signature := by.Sign(sign.Message(target, "PUT", path, strconv.FormatInt(at.Unix(), 10), nonce, []byte(body)))
	return signedList{Target: target, Key: by.Key.ID, Time: at.Unix(), Nonce: nonce, Signature: signature, Body: []byte(body)}
}

func TestARogueWatcherCannotChangeALIst(t *testing.T) {
	revoked := fleettest.NewSigner(keys.Action, "lost iPhone")
	stranger := keys.ID([]byte("another fleet's watcher"))

	tests := []struct {
		name  string
		taken bool
		list  func(f *fleet, rogue watch.Peer, path, body string) signedList
	}{
		{"newer", true, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			return signList(f.action, rogue.SPKI, path, body, f.now.Add(time.Second))
		}},
		{"older", false, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			return signList(f.action, rogue.SPKI, path, body, f.now.Add(-time.Second))
		}},
		{"same time", false, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			return signList(f.action, rogue.SPKI, path, body, f.now)
		}},
		{"from the future", false, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			return signList(f.action, rogue.SPKI, path, body, f.now.Add(time.Hour))
		}},
		{"revoked key", false, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			return signList(revoked, rogue.SPKI, path, body, f.now.Add(time.Second))
		}},
		{"read key", false, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			return signList(f.read, rogue.SPKI, path, body, f.now.Add(time.Second))
		}},
		{"unknown target", false, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			return signList(f.action, stranger, path, body, f.now.Add(time.Second))
		}},
		{"other target than signed", false, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			list := signList(f.action, stranger, path, body, f.now.Add(time.Second))
			list.Target = rogue.SPKI
			return list
		}},
		{"other path", false, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			return signList(f.action, rogue.SPKI, "/keyset", body, f.now.Add(time.Second))
		}},
		{"changed body", false, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			list := signList(f.action, rogue.SPKI, path, body, f.now.Add(time.Second))
			list.Body = []byte(strings.Replace(body, "fresh", "faked", 1))
			return list
		}},
		{"invalid name", false, func(f *fleet, rogue watch.Peer, path, body string) signedList {
			return signList(f.action, rogue.SPKI, path, strings.Replace(body, "fresh", "a/b", 1), f.now.Add(time.Second))
		}},
	}
	for _, path := range []string{"/hosts", "/watchers"} {
		for _, tt := range tests {
			t.Run(path+" "+tt.name, func(t *testing.T) {
				f := newEnrolledFleet(t, "vega")
				vega := f.nodes[0]
				answers := map[string]any{}
				rogue := f.rogue("juno", answers)
				f.publish(2, vega)
				f.put("/watchers", []watch.Peer{vega.peer, rogue}, vega)
				f.put("/hosts", f.hosts, vega)

				body := fmt.Sprintf(`[{"name":"fresh","addr":"100.64.0.9:7443","spki":%q}]`, keys.ID([]byte("fresh")))
				list := tt.list(f, rogue, path, body)
				answers["/health"] = map[string]any{"name": "juno", "senderSeen": 0, "keysetVersion": 2, strings.TrimPrefix(path, "/") + "Time": list.Time + 1}
				answers[path+"/signed"] = list
				vega.server.CheckWatchers(context.Background())

				var held signedList
				json.Unmarshal(f.do(vega, f.read, "GET", path+"/signed", "").Body.Bytes(), &held)
				if taken := strings.Contains(string(held.Body), "100.64.0.9"); taken != tt.taken {
					t.Fatalf("taken: %v, vega holds %s", taken, held.Body)
				}
			})
		}
	}
}

func TestARogueWatcherCannotChangeTheKeySet(t *testing.T) {
	stranger := fleettest.NewSigner(keys.Action, "stranger")
	tests := map[string]struct {
		taken bool
		set   func(f *fleet) keys.Set
	}{
		"newer":         {true, func(f *fleet) keys.Set { return f.keyset(3) }},
		"older":         {false, func(f *fleet) keys.Set { return f.keyset(1) }},
		"unknown key":   {false, func(f *fleet) keys.Set { return stranger.SignSet(3, stranger) }},
		"changed after": {false, func(f *fleet) keys.Set { set := f.keyset(3); set.Keys = append(set.Keys, stranger.Key); return set }},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			f := newEnrolledFleet(t, "vega")
			rogue := f.rogue("juno", map[string]any{"/health": map[string]any{"name": "juno", "keysetVersion": 9}, "/keyset": tt.set(f)})
			f.publish(2, f.nodes...)
			f.put("/watchers", []watch.Peer{f.nodes[0].peer, rogue}, f.nodes...)

			f.nodes[0].server.CheckWatchers(context.Background())
			if version := f.health(f.nodes[0]).KeysetVersion; version == 3 != tt.taken {
				t.Fatalf("key set v%d", version)
			}
		})
	}
}

func TestAListForAWatcherAddedMeanwhileIsTaken(t *testing.T) {
	f := newEnrolledFleet(t, "vega")
	vega := f.nodes[0]
	added := watch.Peer{Name: "studio", Addr: "127.0.0.1:1", SPKI: keys.ID([]byte("studio"))}
	answers := map[string]any{}
	juno := f.rogue("juno", answers)
	f.publish(2, vega)
	f.put("/watchers", []watch.Peer{vega.peer, juno}, vega)
	f.put("/hosts", f.hosts, vega)

	watchers, _ := json.Marshal([]watch.Peer{vega.peer, juno, added})
	hosts, _ := json.Marshal([]watch.Peer{added})
	at := f.now.Add(time.Second)
	answers["/health"] = map[string]any{"name": "juno", "watchersTime": at.Unix(), "hostsTime": at.Unix()}
	answers["/watchers/signed"] = signList(f.action, added.SPKI, "/watchers", string(watchers), at)
	answers["/hosts/signed"] = signList(f.action, added.SPKI, "/hosts", string(hosts), at)

	vega.server.CheckWatchers(context.Background())
	if got := f.health(vega); got.WatchersTime != at.Unix() || got.HostsTime != at.Unix() {
		t.Fatalf("vega has %+v, want both lists from %d", got, at.Unix())
	}
}

func TestAnOlderListIsNotTakenFromTheAppEither(t *testing.T) {
	f := newFleet(t, "vega")
	f.now = f.now.Add(10 * time.Second)
	f.put("/hosts", f.hosts, f.nodes...)

	f.now = f.now.Add(-5 * time.Second)
	if rec := f.do(f.nodes[0], f.action, "PUT", "/hosts", "[]"); rec.Code != http.StatusConflict {
		t.Fatalf("older list: %d %s", rec.Code, rec.Body)
	}
}

func TestARestartDuringTheTakeoverLosesNothing(t *testing.T) {
	f := newFleet(t, "vega", "juno", "studio")
	juno := f.nodes[1]
	f.expect(f.minutes(2))

	f.stop(f.nodes[0])
	f.agent.state = "failed"
	f.expect(f.minutes(1))
	f.stop(juno)
	f.start(juno)
	f.expect(f.minutes(5), "juno sent pi: backup.service failed", "juno sent vega: Watcher unreachable")
}

func TestAWatcherThatKeepsRestartingStillTakesOver(t *testing.T) {
	f := newFleet(t, "vega", "juno", "studio")
	juno := f.nodes[1]
	f.expect(f.minutes(2))

	f.stop(f.nodes[0])
	f.agent.state = "failed"
	var sent []string
	for range 10 {
		sent = append(sent, f.minutes(2)...)
		f.stop(juno)
		f.start(juno)
	}
	f.expect(sent, "juno sent pi: backup.service failed", "juno sent vega: Watcher unreachable")
}

func TestAnOldSecondaryMissingFromTheFirstListStaysSecond(t *testing.T) {
	f := newEnrolledFleet(t, "vega", "juno")
	vega, juno := f.nodes[0], f.nodes[1]
	f.stop(juno)
	juno.primary = &vega.peer
	f.start(juno)
	f.publish(2, f.nodes...)
	f.put("/hosts", f.hosts, f.nodes...)

	f.put("/watchers", []watch.Peer{vega.peer}, vega)
	f.minutes(2)
	f.agent.state = "failed"
	f.expect(f.minutes(20), "vega sent pi: backup.service failed")
}

func TestOthersSendWhileARemovedWatcherIsStillListed(t *testing.T) {
	f := newFleet(t, "vega", "juno")
	vega, juno := f.nodes[0], f.nodes[1]
	f.expect(f.minutes(1))

	f.nodes = []*node{juno}
	set := f.keyset(3)
	f.nodes = []*node{vega, juno}
	f.put("/keyset", set, vega, juno)
	f.agent.keyset = set

	f.agent.state = "failed"
	f.expect(f.minutes(6), "juno sent pi: backup.service failed")
}

func TestARemovedWatcherSendsNothing(t *testing.T) {
	f := newFleet(t, "vega", "juno")
	vega, juno := f.nodes[0], f.nodes[1]
	f.expect(f.minutes(1))

	f.nodes = []*node{juno}
	set := f.keyset(3)
	f.nodes = []*node{vega, juno}
	f.put("/keyset", set, vega, juno)
	f.put("/watchers", []watch.Peer{juno.peer}, juno)
	f.agent.keyset = set

	f.agent.state = "failed"
	f.expect(f.minutes(6), "juno sent pi: backup.service failed")
}
