package watch_test

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/gustaferiksson/fleet/internal/fleettest"
	"github.com/gustaferiksson/fleet/internal/lan"
	"github.com/gustaferiksson/fleet/internal/watch"
)

const studioAddress = "192.168.1.20"

type fakeMac struct {
	ssh    error
	screen error
	knocks int
	shell  func(net.Conn)
}

type socket struct {
	net.Conn
	local netip.AddrPort
}

func (s socket) LocalAddr() net.Addr { return net.UDPAddrFromAddrPort(s.local) }

func (m *fakeMac) dialFrom(local string) lan.DialFunc {
	return func(_ context.Context, network, address string) (net.Conn, error) {
		near, far := net.Pipe()
		if network == "udp4" {
			return socket{near, netip.MustParseAddrPort(local + ":50000")}, nil
		}
		if network == "tcp4" && address == studioAddress+":5900" {
			return near, m.screen
		}
		if network != "tcp4" || address != studioAddress+":22" {
			return nil, errors.New("unexpected connection to " + address)
		}

		m.knocks++
		if m.shell != nil {
			go m.shell(far)
		}
		return near, m.ssh
	}
}

func newLockFleet(t *testing.T, mac *fakeMac, isQuiet bool, addresses ...string) *fleet {
	names := []string{"atlas", "juno", "vega"}[:len(addresses)]
	f := newFleet(t, names...)
	for i, n := range f.nodes {
		n.dial = mac.dialFrom(addresses[i])
		f.stop(n)
		f.start(n)
	}
	f.hosts[0].Unlock = watch.Unlock{Address: netip.MustParsePrefix(studioAddress + "/24")}
	f.hosts[0].Quiet = isQuiet
	f.put("/hosts", f.hosts, f.nodes...)
	f.minutes(3)
	return f
}

func TestALockedMacIsReportedOnceInsteadOfUnreachable(t *testing.T) {
	for _, isQuiet := range []bool{false, true} {
		mac := &fakeMac{screen: syscall.ECONNREFUSED}
		f := newLockFleet(t, mac, isQuiet, "192.168.1.5", "192.168.1.6")

		f.agent.isAway = true
		f.expect(f.minutes(15), "atlas sent pi: Waiting to be unlocked")
		if mac.knocks != 1 {
			t.Fatalf("two watchers looked %d times, want once", mac.knocks)
		}
		if hosts := f.do(f.nodes[0], f.read, "GET", "/hosts", "").Body.String(); !strings.Contains(hosts, `"state":"unreachable"`) || !strings.Contains(hosts, `"kind":"needs-unlock"`) {
			t.Fatalf("hosts: %s", hosts)
		}

		f.agent.isAway = false
		f.expect(f.minutes(5), "atlas sent pi: Unlocked")
	}
}

func TestAWatcherElsewhereLearnsThatAMacIsLocked(t *testing.T) {
	f := newLockFleet(t, &fakeMac{screen: syscall.ECONNREFUSED}, false, "10.0.0.5", "192.168.1.5")
	f.agent.isAway = true
	f.expect(f.minutes(30), "atlas sent pi: Waiting to be unlocked")
	f.agent.isAway = false
	f.expect(f.minutes(5), "atlas sent pi: Unlocked")
}

func TestAMacThatNobodyCanLookAtIsUnreachable(t *testing.T) {
	mac := &fakeMac{screen: syscall.ECONNREFUSED}
	f := newLockFleet(t, mac, false, "10.0.0.5", "10.0.0.6")
	f.agent.isAway = true
	f.expect(f.minutes(30), "atlas sent pi: Unreachable")
	if mac.knocks != 0 {
		t.Fatalf("%d connections from another network", mac.knocks)
	}
}

func TestASleepingMacIsNotWokenAgainAndAgain(t *testing.T) {
	for _, isQuiet := range []bool{false, true} {
		mac := &fakeMac{}
		f := newLockFleet(t, mac, isQuiet, "192.168.1.5")

		for range 4 {
			f.agent.isAway = true
			f.minutes(10)
			f.agent.isAway = false
			f.minutes(3)
		}
		if mac.knocks != 1 {
			t.Fatalf("quiet %v: woken %d times in 52 min, want once", isQuiet, mac.knocks)
		}

		f.agent.isAway = true
		for range 2 {
			f.now = f.now.Add(time.Hour)
			f.minutes(3)
		}
		want := map[bool]int{false: 3, true: 1}[isQuiet]
		if mac.knocks != want {
			t.Fatalf("quiet %v: woken %d times in 3 h, want %d", isQuiet, mac.knocks, want)
		}

		mac.screen = syscall.ECONNREFUSED
		f.now = f.now.Add(24 * time.Hour)
		f.expect(f.minutes(3), "atlas sent pi: Waiting to be unlocked")
	}
}

func TestASilentStreamOfALockedMacIsNotUnreachable(t *testing.T) {
	e := newPollEnv(t, nil)
	agent, addr := newFakeAgent(t, e.signedSet(1, e.read.Key, e.action.Key, e.statusKey), func() time.Time { return e.now })
	agent.state = "running"
	e.setHosts(watch.Peer{Name: "studio", Addr: addr, SPKI: agent.spki, Unlock: watch.Unlock{Address: netip.MustParsePrefix(studioAddress + "/24")}})

	mac := &fakeMac{screen: syscall.ECONNREFUSED}
	server, err := watch.NewServer(watch.Options{Name: "atlas", StateDir: e.state, Now: func() time.Time { return e.now }, Dial: mac.dialFrom("192.168.1.5")}, watchSPKI, e.push)
	if err != nil {
		t.Fatal(err)
	}
	e.server = server
	e.monitor(100*time.Millisecond, 50*time.Millisecond)

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		for _, push := range e.push.take() {
			if push.body == "studio: Unreachable" {
				t.Fatal("a locked Mac was reported as unreachable")
			}
			if push.body == "studio: Waiting to be unlocked" {
				return
			}
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("no push for a locked Mac")
}

func TestTheUnlockAddressStaysInTheSignedList(t *testing.T) {
	e := newEnv(t).enrolled()
	host := func(unlock string) string {
		return `[{"name":"studio","addr":"100.64.0.2:7443","spki":"` + strings.Repeat("A", 43) + `","unlock":` + unlock + `,"later":1}]`
	}
	for _, unlock := range []string{`"192.168.1.20/24"`, `{"address":"192.168.1.20"}`, `{"address":"203.0.113.20/24"}`, `{"address":"127.0.0.1/8"}`, `{"address":"192.168.1.20/0"}`, `{"address":"fd00::20/64"}`} {
		if rec := e.do(&e.action, "PUT", "/hosts", host(unlock)); rec.Code != http.StatusBadRequest {
			t.Errorf("%s: %d", unlock, rec.Code)
		}
	}

	body := host(`{"address":"192.168.1.20/24"}`)
	if rec := e.do(&e.action, "PUT", "/hosts", body); rec.Code != http.StatusNoContent {
		t.Fatalf("%d %s", rec.Code, rec.Body)
	}

	path := filepath.Join(e.state, "watch.json")
	stored, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	older := strings.Replace(string(stored), `,"unlock":{"address":"192.168.1.20/24"}`, "", 1)
	if older == string(stored) {
		t.Fatalf("the address is not in the state: %s", stored)
	}
	os.WriteFile(path, []byte(older), 0o600)
	e.restart()

	var signed struct{ Body []byte }
	json.Unmarshal(e.do(&e.read, "GET", "/hosts/signed", "").Body.Bytes(), &signed)
	if string(signed.Body) != body {
		t.Fatalf("signed list %s", signed.Body)
	}
	if rec := e.do(&e.read, "GET", "/hosts", ""); !strings.Contains(rec.Body.String(), `"unlock":{"address":"192.168.1.20/24"}`) {
		t.Fatalf("after an update of the watcher: %s", rec.Body)
	}
}

func newSSHEnv(t *testing.T, mac *fakeMac, local string) *env {
	e := newEnv(t).enrolled()
	hosts := `[{"name":"studio","addr":"100.64.0.2:7443","spki":"` + strings.Repeat("A", 43) + `","unlock":{"address":"192.168.1.20/24"}},
		{"name":"juno","addr":"100.64.0.3:7443","spki":"` + strings.Repeat("B", 42) + `A"}]`
	if rec := e.do(&e.action, "PUT", "/hosts", hosts); rec.Code != http.StatusNoContent {
		t.Fatalf("hosts: %d %s", rec.Code, rec.Body)
	}

	server, err := watch.NewServer(watch.Options{Name: "atlas", StateDir: e.state, Now: func() time.Time { return e.now }, Dial: mac.dialFrom(local)}, watchSPKI, nil)
	if err != nil {
		t.Fatal(err)
	}
	e.server = server
	return e
}

func TestSSHRefusals(t *testing.T) {
	studio := `{"spki":"` + strings.Repeat("A", 43) + `"}`
	synctest.Test(t, func(t *testing.T) {
		mac := &fakeMac{ssh: syscall.EHOSTUNREACH}
		e := newSSHEnv(t, mac, "192.168.1.5")
		for _, key := range []*fleettest.Signer{&e.read, &e.secondary} {
			if rec := e.do(key, "POST", "/ssh", studio); rec.Code != http.StatusForbidden {
				t.Errorf("a key without the action role: %d", rec.Code)
			}
		}
		if rec := e.do(&e.action, "POST", "/ssh", "{"); rec.Code != http.StatusBadRequest {
			t.Errorf("a broken body: %d", rec.Code)
		}
		for _, spki := range []string{strings.Repeat("B", 42) + "A", strings.Repeat("C", 43), studioAddress, ""} {
			if rec := e.do(&e.action, "POST", "/ssh", `{"spki":"`+spki+`"}`); rec.Code != http.StatusNotFound {
				t.Errorf("host %q without an address: %d", spki, rec.Code)
			}
		}
		if mac.knocks != 0 {
			t.Fatalf("refused requests opened %d connections", mac.knocks)
		}

		start := time.Now()
		if rec := e.do(&e.action, "POST", "/ssh", studio); rec.Code != http.StatusGatewayTimeout || time.Since(start) != 20*time.Second {
			t.Errorf("a Mac that is off: %d after %s", rec.Code, time.Since(start))
		}

		away := newSSHEnv(t, mac, "10.0.0.5")
		if rec := away.do(&away.action, "POST", "/ssh", studio); rec.Code != http.StatusConflict {
			t.Errorf("a watcher on another network: %d", rec.Code)
		}
	})
}

func TestSSHIsPassedOnToTheMac(t *testing.T) {
	mac := &fakeMac{shell: func(conn net.Conn) {
		io.WriteString(conn, "SSH-2.0-Mac\r\n")
		line, _ := bufio.NewReader(conn).ReadString('\n')
		io.WriteString(conn, "got "+line)
		conn.Close()
	}}
	e := newSSHEnv(t, mac, "192.168.1.5")
	web := httptest.NewUnstartedServer(e.server.Handler())
	web.EnableHTTP2 = true
	web.StartTLS()
	defer web.Close()

	open := func() (*tls.Conn, *bufio.Reader, *http.Response) {
		conn, err := tls.Dial("tcp", web.Listener.Addr().String(), &tls.Config{InsecureSkipVerify: true})
		if err != nil {
			t.Fatal(err)
		}
		r, _ := http.NewRequest("POST", web.URL+"/ssh", strings.NewReader(`{"spki":"`+strings.Repeat("A", 43)+`"}`))
		r.Header.Set("Connection", "Upgrade")
		r.Header.Set("Upgrade", "ssh")
		e.action.SignRequest(r, watchSPKI, e.now)
		r.Write(conn)

		reader := bufio.NewReader(conn)
		resp, err := http.ReadResponse(reader, r)
		if err != nil {
			t.Fatal(err)
		}
		return conn, reader, resp
	}

	for range 2 {
		conn, reader, resp := open()
		if resp.StatusCode != http.StatusSwitchingProtocols || resp.Header.Get("Upgrade") != "ssh" {
			t.Fatalf("%s %v", resp.Status, resp.Header)
		}
		if _, _, second := open(); second.StatusCode != http.StatusTooManyRequests {
			t.Fatalf("a second connection to the same Mac: %s", second.Status)
		}

		banner, _ := reader.ReadString('\n')
		io.WriteString(conn, "hello\n")
		rest, err := io.ReadAll(reader)
		if banner != "SSH-2.0-Mac\r\n" || string(rest) != "got hello\n" || err != nil {
			t.Fatalf("got %q, then %q, %v", banner, rest, err)
		}
		time.Sleep(50 * time.Millisecond)
	}
	if mac.knocks != 2 {
		t.Fatalf("%d connections to the Mac, want 2", mac.knocks)
	}
}
