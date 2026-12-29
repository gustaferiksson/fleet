package agent_test

import (
	"bufio"
	"context"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"

	"github.com/gustaferiksson/fleet/internal/approvals"
)

type fakeApprover struct {
	dialogs []approvals.Dialog
	waiting bool
	changed chan struct{}
	answers []approvals.Answer
}

func (a *fakeApprover) State() approvals.State {
	return approvals.State{Trusted: true, Dialogs: a.dialogs}
}

func (a *fakeApprover) Waiting() bool { return a.waiting }

func (a *fakeApprover) Changed() <-chan struct{} { return a.changed }

func (a *fakeApprover) Answer(_ context.Context, answer approvals.Answer) error {
	a.answers = append(a.answers, answer)
	if answer.ID != "d1" {
		return approvals.ErrGone
	}
	if answer.Password == "wrong" {
		return approvals.ErrRejected
	}
	return nil
}

func newApprovalsEnv(t *testing.T) (*env, *fakeApprover) {
	approver := &fakeApprover{
		dialogs: []approvals.Dialog{{ID: "d1", Text: []string{"Allow “Example” to access your camera?"}, Buttons: []string{"Don’t Allow", "Allow"}}},
		changed: make(chan struct{}, 1),
	}
	e := newEnv(t).enrolled()
	e.approver = approver
	e.restart()
	return e, approver
}

func TestApprovalsAccess(t *testing.T) {
	e, approver := newApprovalsEnv(t)

	if rec := e.do(e.read, "GET", "/approvals", ""); rec.Code != http.StatusOK {
		t.Fatalf("read key: %d %s", rec.Code, rec.Body)
	}
	if rec := e.do(e.watcher, "GET", "/approvals", ""); rec.Code != http.StatusForbidden {
		t.Fatalf("the watcher read the dialogs: %d", rec.Code)
	}

	answer := `{"id":"d1","button":"Allow"}`
	if rec := e.do(e.read, "POST", "/approvals", answer); rec.Code != http.StatusForbidden {
		t.Fatalf("read key answered: %d", rec.Code)
	}
	if rec := e.do(e.watcher, "POST", "/approvals", answer); rec.Code != http.StatusForbidden {
		t.Fatalf("watcher answered: %d", rec.Code)
	}
	if len(approver.answers) != 0 {
		t.Fatalf("answers reached the Mac: %+v", approver.answers)
	}
}

func TestApprovalsAnswer(t *testing.T) {
	e, approver := newApprovalsEnv(t)

	for body, want := range map[string]int{
		`{"id":"d1","button":"Allow","password":"right"}`: http.StatusNoContent,
		`{"id":"d1","button":"Allow","password":"wrong"}`: http.StatusUnprocessableEntity,
		`{"id":"closed","button":"Allow"}`:                http.StatusConflict,
		`{`:                                               http.StatusBadRequest,
	} {
		if rec := e.do(e.action, "POST", "/approvals", body); rec.Code != want {
			t.Fatalf("%s: got %d %s, want %d", body, rec.Code, rec.Body, want)
		}
	}
	if !slices.Contains(approver.answers, approvals.Answer{ID: "d1", Button: "Allow", Password: "right"}) {
		t.Fatalf("answers %+v", approver.answers)
	}
}

func TestApprovalsOff(t *testing.T) {
	e := newEnv(t).enrolled()

	if rec := e.do(e.read, "GET", "/approvals", ""); rec.Code != http.StatusNotFound {
		t.Fatalf("read: %d", rec.Code)
	}
	if rec := e.do(e.action, "POST", "/approvals", `{"id":"d1","button":"Allow"}`); rec.Code != http.StatusNotFound {
		t.Fatalf("answer: %d", rec.Code)
	}
}

func TestEventsReportAWaitingDialog(t *testing.T) {
	e, approver := newApprovalsEnv(t)
	ts := httptest.NewServer(e.server.Handler())
	t.Cleanup(ts.Close)
	lines := bufio.NewScanner(e.openEvents(ts, e.watcher).Body)

	first := nextEvent(t, lines, "snapshot")
	if first.Status.NeedsApproval == nil || *first.Status.NeedsApproval {
		t.Fatalf("needsApproval %v before the dialog", first.Status.NeedsApproval)
	}

	approver.waiting = true
	approver.changed <- struct{}{}
	next := nextEvent(t, lines, "snapshot")
	if next.Status.NeedsApproval == nil || !*next.Status.NeedsApproval {
		t.Fatalf("needsApproval %v while a dialog waits", next.Status.NeedsApproval)
	}
}
