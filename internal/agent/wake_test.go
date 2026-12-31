package agent_test

import (
	"bytes"
	"context"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"syscall"
	"testing"
	"testing/synctest"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/fleettest"
)

type fakeNetwork struct {
	net.Conn
	local     netip.AddrPort
	broadcast string
	packets   [][]byte
	knocks    int
	awakeAt   int
	answer    error
}

func (n *fakeNetwork) dial(_ context.Context, network, address string) (net.Conn, error) {
	if network == "udp4" {
		n.broadcast = address
		return n, nil
	}
	if network != "tcp4" || address != "192.168.1.20:22" {
		return nil, errors.New("unexpected connection to " + address)
	}
	n.knocks++
	if n.knocks < n.awakeAt {
		return nil, syscall.EHOSTUNREACH
	}
	return n, n.answer
}

func (n *fakeNetwork) LocalAddr() net.Addr { return net.UDPAddrFromAddrPort(n.local) }

func (n *fakeNetwork) Write(packet []byte) (int, error) {
	n.packets = append(n.packets, slices.Clone(packet))
	return len(packet), nil
}

func (n *fakeNetwork) Close() error { return nil }

func wakeEnv(t *testing.T) (*env, *fakeNetwork) {
	e := newEnv(t).enrolled()
	lan := &fakeNetwork{local: netip.MustParseAddrPort("192.168.1.5:50000"), awakeAt: 1000}
	server, err := agent.NewServer(agent.Options{StateDir: e.state, SPKIID: spkiID, Host: e.host, Now: func() time.Time { return e.now }, Dial: lan.dial})
	if err != nil {
		t.Fatal(err)
	}
	e.server = server
	return e, lan
}

const studio = `{"mac":"02:00:5e:10:20:30","address":"192.168.1.20/24"}`

func TestWakeRefusals(t *testing.T) {
	e, lan := wakeEnv(t)

	for _, key := range []fleettest.Signer{e.read, e.watcher} {
		if rec := e.do(key, "POST", "/wake", studio); rec.Code != http.StatusForbidden {
			t.Errorf("a key without the action role: %d", rec.Code)
		}
	}
	for _, body := range []string{
		"{", "{}",
		`{"mac":"02:00:5e:10:20","address":"192.168.1.20/24"}`,
		`{"mac":"02:00:5e:10:20:30:40:50","address":"192.168.1.20/24"}`,
		`{"mac":"02:00:5e:10:20:30"}`,
		`{"mac":"02:00:5e:10:20:30","address":"192.168.1.20"}`,
		`{"mac":"02:00:5e:10:20:30","address":"203.0.113.20/24"}`,
		`{"mac":"02:00:5e:10:20:30","address":"127.0.0.1/8"}`,
		`{"mac":"02:00:5e:10:20:30","address":"fd00::20/64"}`,
		`{"mac":"02:00:5e:10:20:30","address":"192.168.1.20/0"}`,
	} {
		if rec := e.do(e.action, "POST", "/wake", body); rec.Code != http.StatusBadRequest {
			t.Errorf("%s: %d", body, rec.Code)
		}
	}

	lan.local = netip.MustParseAddrPort("100.64.0.1:50000")
	if rec := e.do(e.action, "POST", "/wake", studio); rec.Code != http.StatusConflict {
		t.Errorf("an agent on another network: %d", rec.Code)
	}
	if len(lan.packets) != 0 || lan.knocks != 0 {
		t.Errorf("refused requests sent %d packets and opened %d connections", len(lan.packets), lan.knocks)
	}
}

func TestWakeRepeatsForAMinute(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		e, lan := wakeEnv(t)
		for range 2 {
			lan.packets, lan.knocks = nil, 0
			for range 2 {
				if rec := e.do(e.action, "POST", "/wake", studio); rec.Code != http.StatusNoContent {
					t.Fatalf("%d %s", rec.Code, rec.Body)
				}
			}
			time.Sleep(time.Hour)
			synctest.Wait()

			want := append(bytes.Repeat([]byte{0xff}, 6), bytes.Repeat([]byte{0x02, 0x00, 0x5e, 0x10, 0x20, 0x30}, 16)...)
			if lan.broadcast != "192.168.1.255:9" || !bytes.Equal(lan.packets[0], want) {
				t.Fatalf("sent %x to %s", lan.packets[0], lan.broadcast)
			}
			if min(len(lan.packets), lan.knocks) < 30 || max(len(lan.packets), lan.knocks) > 31 {
				t.Fatalf("%d packets and %d connections in a minute, want one of each every 2 s", len(lan.packets), lan.knocks)
			}
		}
	})
}

func TestWakeStopsWhenTheAddressAnswers(t *testing.T) {
	for _, answer := range []error{nil, syscall.ECONNREFUSED} {
		synctest.Test(t, func(t *testing.T) {
			e, lan := wakeEnv(t)
			lan.awakeAt, lan.answer = 4, answer
			e.do(e.action, "POST", "/wake", studio)
			time.Sleep(time.Hour)
			synctest.Wait()
			if len(lan.packets) != 4 || lan.knocks != 4 {
				t.Fatalf("answer %v: %d packets and %d connections, want 4 of each", answer, len(lan.packets), lan.knocks)
			}
		})
	}
}
