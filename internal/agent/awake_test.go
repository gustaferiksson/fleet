package agent_test

import (
	"context"
	"net/http"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/fleettest"
)

type fakeAwake struct {
	fakeHost
	seconds int
}

func (f *fakeAwake) KeepAwake(_ context.Context, seconds int) error {
	f.seconds = seconds
	return nil
}

func TestAwake(t *testing.T) {
	e := newEnv(t).enrolled()
	if rec := e.do(e.action, "POST", "/awake", `{"seconds":600}`); rec.Code != http.StatusNotFound {
		t.Fatalf("a host that is not a Mac: %d", rec.Code)
	}

	mac := &fakeAwake{}
	server, err := agent.NewServer(agent.Options{StateDir: e.state, SPKIID: spkiID, Host: mac, Now: func() time.Time { return e.now }})
	if err != nil {
		t.Fatal(err)
	}
	e.server = server

	for _, key := range []fleettest.Signer{e.read, e.watcher} {
		if rec := e.do(key, "POST", "/awake", `{"seconds":600}`); rec.Code != http.StatusForbidden {
			t.Fatalf("a key without the action role: %d", rec.Code)
		}
	}
	for _, body := range []string{"{", "{}", `{"seconds":-1}`, `{"seconds":3601}`} {
		if rec := e.do(e.action, "POST", "/awake", body); rec.Code != http.StatusBadRequest {
			t.Fatalf("%s: %d", body, rec.Code)
		}
	}
	if mac.seconds != 0 {
		t.Fatalf("a refused request kept the Mac awake for %d s", mac.seconds)
	}

	if rec := e.do(e.action, "POST", "/awake", `{"seconds":3600}`); rec.Code != http.StatusNoContent || mac.seconds != 3600 {
		t.Fatalf("action key: %d %s, %d s", rec.Code, rec.Body, mac.seconds)
	}
}
