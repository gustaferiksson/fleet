package agent_test

import (
	"context"
	"net/http"
	"os"
	"slices"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/desktop"
	"github.com/gustaferiksson/fleet/internal/display"
	"github.com/gustaferiksson/fleet/internal/fleettest"
)

type fakeMac struct {
	fakeHost
	state     display.State
	loggedOut bool
}

func (m *fakeMac) Display(context.Context) (display.State, error) {
	if m.loggedOut {
		return display.State{}, desktop.ErrLoggedOut
	}
	return m.state, nil
}

func (m *fakeMac) SetDisplay(ctx context.Context, size display.Size) (display.State, error) {
	m.state.Size = size
	return m.Display(ctx)
}

func TestDisplay(t *testing.T) {
	e := newEnv(t).enrolled()
	if rec := e.do(e.read, "GET", "/display", ""); rec.Code != http.StatusNotFound {
		t.Fatalf("a host without a desktop: %d", rec.Code)
	}

	big, small := display.Size{Width: 2560, Height: 1440}, display.Size{Width: 1280, Height: 720, Retina: true}
	mac := &fakeMac{state: display.State{Size: display.Size{Width: 1920, Height: 1080, Retina: true}, Virtual: true}}
	mac.state.Sizes = []display.Size{big, mac.state.Size, small}
	server, err := agent.NewServer(agent.Options{StateDir: e.state, SPKIID: spkiID, Host: mac, Now: func() time.Time { return e.now }})
	if err != nil {
		t.Fatal(err)
	}
	e.server = server

	fixture, err := os.ReadFile("../../protocol/fixtures/display.json")
	if err != nil {
		t.Fatal(err)
	}
	if rec := e.do(e.read, "GET", "/display", ""); rec.Code != http.StatusOK || !slices.Equal(rec.Body.Bytes(), fixture) {
		t.Fatalf("read key: %d %s", rec.Code, rec.Body)
	}

	for _, key := range []fleettest.Signer{e.read, e.watcher} {
		if rec := e.do(key, "PUT", "/display", `{"width":1280,"height":720,"retina":true}`); rec.Code != http.StatusForbidden || mac.state.Size == small {
			t.Fatalf("a key without the action role changed the display: %d", rec.Code)
		}
	}
	if rec := e.do(e.watcher, "GET", "/display", ""); rec.Code != http.StatusForbidden {
		t.Fatalf("the watcher read the display: %d", rec.Code)
	}

	for _, body := range []string{"{", "{}", `{"width":100,"height":720}`, `{"width":1280,"height":99999}`} {
		if rec := e.do(e.action, "PUT", "/display", body); rec.Code != http.StatusBadRequest {
			t.Fatalf("%s: %d", body, rec.Code)
		}
	}
	if rec := e.do(e.action, "PUT", "/display", `{"width":1280,"height":720,"retina":true}`); rec.Code != http.StatusOK || mac.state.Size != small {
		t.Fatalf("action key: %d %s, size %v", rec.Code, rec.Body, mac.state.Size)
	}

	mac.loggedOut = true
	if rec := e.do(e.read, "GET", "/display", ""); rec.Code != http.StatusNotFound {
		t.Fatalf("nobody is logged in: %d", rec.Code)
	}
}
