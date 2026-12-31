package agent_test

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"testing"

	"github.com/gustaferiksson/fleet/internal/fleettest"
	"github.com/gustaferiksson/fleet/internal/login"
)

type loginMac struct {
	fakeHost
	attempts []string
	refusal  error
}

func (m *loginMac) Login(_ context.Context, username, password string) error {
	m.attempts = append(m.attempts, username+":"+password)
	return m.refusal
}

func TestLogin(t *testing.T) {
	const right = `{"username":"alex","password":"correct horse"}`
	e := newEnv(t).enrolled()
	if rec := e.do(e.action, "POST", "/login", right); rec.Code != http.StatusNotFound {
		t.Fatalf("a host without a login window: %d", rec.Code)
	}

	mac := &loginMac{}
	e.serve(mac)
	for _, key := range []fleettest.Signer{e.read, e.watcher} {
		if rec := e.do(key, "POST", "/login", right); rec.Code != http.StatusForbidden {
			t.Fatalf("a key without the action role: %d", rec.Code)
		}
	}
	for _, body := range []string{"{", "{}", `{"username":"alex"}`, `{"password":"correct horse"}`} {
		if rec := e.do(e.action, "POST", "/login", body); rec.Code != http.StatusBadRequest {
			t.Fatalf("%s: %d", body, rec.Code)
		}
	}
	if len(mac.attempts) != 0 {
		t.Fatalf("refused requests reached the login window: %d", len(mac.attempts))
	}

	for refusal, want := range map[error]int{
		nil:               http.StatusNoContent,
		login.ErrRejected: http.StatusUnprocessableEntity,
		errors.New("somebody is logged in to this Mac already"): http.StatusConflict,
	} {
		mac.attempts, mac.refusal = nil, refusal
		rec := e.do(e.action, "POST", "/login", right)
		if rec.Code != want || refusal != nil && strings.TrimSpace(rec.Body.String()) != refusal.Error() {
			t.Fatalf("%v: %d %s", refusal, rec.Code, rec.Body)
		}
		if len(mac.attempts) != 1 || mac.attempts[0] != "alex:correct horse" {
			t.Fatalf("%v: %d attempts, want one", refusal, len(mac.attempts))
		}
	}
}
