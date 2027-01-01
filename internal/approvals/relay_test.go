package approvals

import (
	"context"
	"errors"
	"io"
	"path/filepath"
	"testing"
	"testing/synctest"
	"time"
)

func TestAnswerIgnoresTheResultOfAnAbandonedOne(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		relay := NewRelay(filepath.Join(t.TempDir(), "approvals.json"))
		relay.update(State{Dialogs: []Dialog{{ID: "a"}, {ID: "b"}}}, io.Discard)

		gone, leave := context.WithCancel(t.Context())
		leave()
		if err := relay.Answer(gone, Answer{ID: "a", Button: "Allow"}); !errors.Is(err, context.Canceled) {
			t.Fatalf("abandoned answer: %v", err)
		}

		answered := make(chan error)
		go func() { answered <- relay.Answer(t.Context(), Answer{ID: "b", Button: "Allow", Password: "wrong"}) }()
		synctest.Wait()
		relay.finish(1, "done")
		relay.finish(2, "rejected")
		if err := <-answered; !errors.Is(err, ErrRejected) {
			t.Fatalf("got %v, want %v", err, ErrRejected)
		}
	})
}

func TestAMacAtTheLoginWindowIsNotCalledUntrusted(t *testing.T) {
	relay := NewRelay(filepath.Join(t.TempDir(), "approvals.json"))
	relay.update(State{}, io.Discard)
	if relay.State().Trusted {
		t.Fatal("a helper without access counts as trusted")
	}

	relay.update(State{}, nil)
	if !relay.State().Trusted {
		t.Fatal("a Mac without a helper counts as untrusted")
	}
}

func TestACrashReportNeedsNoApproval(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		relay := NewRelay(filepath.Join(t.TempDir(), "approvals.json"))
		report := Dialog{ID: "a", Text: []string{"Notes quit unexpectedly."}, Buttons: []string{"Ignore", "Report…"}}
		relay.update(State{Dialogs: []Dialog{report}}, io.Discard)
		time.Sleep(time.Minute)
		if relay.Waiting() || !relay.State().Dialogs[0].IsReport {
			t.Fatal("a crash report waits for approval")
		}

		relay.update(State{Dialogs: []Dialog{report, {ID: "b", Buttons: []string{"Don’t Allow", "Allow"}}}}, io.Discard)
		time.Sleep(time.Minute)
		if !relay.Waiting() {
			t.Fatal("a permission does not wait next to a crash report")
		}
	})
}
