package agent_test

import (
	"context"
	"errors"
	"net/http"
	"testing"

	"github.com/gustaferiksson/fleet/internal/amped"
	"github.com/gustaferiksson/fleet/internal/desktop"
	"github.com/gustaferiksson/fleet/internal/fleettest"
)

type fakeAmped struct {
	fakeHost
	state amped.State
	err   error
}

func (f *fakeAmped) Amped(context.Context) (amped.State, error) { return f.state, f.err }

func (f *fakeAmped) SetAmped(_ context.Context, setting string, on bool) (amped.State, error) {
	if f.err != nil {
		return amped.State{}, f.err
	}
	if setting == "awake" {
		f.state.KeepAwake = on
	}
	if setting == "lid" {
		f.state.LidClosed = on
	}
	return f.state, nil
}

func TestAmped(t *testing.T) {
	e := newEnv(t).enrolled()
	if rec := e.do(e.read, "GET", "/amped", ""); rec.Code != http.StatusNotFound {
		t.Fatalf("a host without a desktop: %d", rec.Code)
	}

	host := &fakeAmped{state: amped.State{KeepAwake: true}}
	e.serve(host)
	if rec := e.do(e.read, "GET", "/amped", ""); rec.Code != http.StatusOK || rec.Body.String() != "{\"keepAwake\":true,\"lidClosed\":false}\n" {
		t.Fatalf("read key: %d %s", rec.Code, rec.Body)
	}
	for _, key := range []fleettest.Signer{e.read, e.watcher} {
		if rec := e.do(key, "PUT", "/amped", `{"keepAwake":false}`); rec.Code != http.StatusForbidden || !host.state.KeepAwake {
			t.Fatalf("a key without the action role changed Amped: %d", rec.Code)
		}
	}
	for _, body := range []string{"{", "{}", `{"keepAwake":true,"lidClosed":true}`, `{"lidClosed":"on"}`} {
		if rec := e.do(e.action, "PUT", "/amped", body); rec.Code != http.StatusBadRequest {
			t.Fatalf("%s: %d", body, rec.Code)
		}
	}

	if rec := e.do(e.action, "PUT", "/amped", `{"lidClosed":true}`); rec.Code != http.StatusOK || rec.Body.String() != "{\"keepAwake\":true,\"lidClosed\":true}\n" {
		t.Fatalf("lidClosed: %d %s", rec.Code, rec.Body)
	}
	if rec := e.do(e.action, "PUT", "/amped", `{"keepAwake":false}`); rec.Code != http.StatusOK || rec.Body.String() != "{\"keepAwake\":false,\"lidClosed\":true}\n" {
		t.Fatalf("keepAwake: %d %s", rec.Code, rec.Body)
	}

	host.err = errors.New("Amped did not answer.")
	if rec := e.do(e.action, "PUT", "/amped", `{"keepAwake":true}`); rec.Code != http.StatusConflict || rec.Body.String() != "Amped did not answer.\n" {
		t.Fatalf("the tool failed: %d %s", rec.Code, rec.Body)
	}
	for _, missing := range []error{amped.ErrMissing, desktop.ErrLoggedOut} {
		host.err = missing
		if rec := e.do(e.read, "GET", "/amped", ""); rec.Code != http.StatusNotFound {
			t.Fatalf("%v: %d", missing, rec.Code)
		}
	}
}
