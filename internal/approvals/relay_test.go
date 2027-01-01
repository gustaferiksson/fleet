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

func TestClosedDialogsWorthRemembering(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		relay := NewRelay(filepath.Join(t.TempDir(), "approvals.json"))
		question := func(id string) Dialog { return Dialog{ID: id, Buttons: []string{"Don’t Allow", "Allow"}} }
		crash := Dialog{ID: "crash", Buttons: []string{"Ignore", "Report…"}}
		relay.update(State{Dialogs: []Dialog{question("ignored"), question("answered"), question("open"), crash}}, io.Discard)
		relay.update(State{Dialogs: []Dialog{question("quick"), question("ignored"), question("answered"), question("open"), crash}}, io.Discard)
		if closed := relay.update(State{Dialogs: []Dialog{question("ignored"), question("answered"), question("open"), crash}}, io.Discard); len(closed) != 0 {
			t.Fatalf("a dialog closed on the Mac at once was kept: %+v", closed)
		}

		go relay.Answer(t.Context(), Answer{ID: "answered", Button: "Allow", By: "iPhone"})
		synctest.Wait()
		relay.finish(1, "done")
		time.Sleep(time.Minute)

		got := map[string]Closed{}
		for _, closed := range relay.update(State{Dialogs: []Dialog{question("open")}}, io.Discard) {
			got[closed.Dialog.ID] = closed
		}
		if len(got) != 3 || got["ignored"].Answer != "" || got["answered"].Answer != "Allow" || got["answered"].By != "iPhone" || !got["crash"].Dialog.IsReport {
			t.Fatalf("got %+v", got)
		}
		if waited := got["ignored"].ClosedAt.Sub(got["ignored"].OpenedAt); waited != time.Minute {
			t.Fatalf("waited %s", waited)
		}

		if closed := relay.update(State{}, nil); len(closed) != 0 {
			t.Fatalf("a dialog counts as closed without the helper: %+v", closed)
		}
	})
}

func TestAnOpenDialogIsNotRememberedAsClosed(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		relay := NewRelay(filepath.Join(t.TempDir(), "approvals.json"))
		ticked := func(id string) Dialog {
			return Dialog{ID: id, Window: "w", Buttons: []string{"Don’t Allow", "Allow"}}
		}
		relay.update(State{Dialogs: []Dialog{ticked("a")}}, io.Discard)
		time.Sleep(time.Minute)
		if closed := relay.update(State{Dialogs: []Dialog{ticked("b")}}, io.Discard); len(closed) != 0 {
			t.Fatalf("a dialog whose words changed: %+v", closed)
		}
		closed := relay.update(State{}, io.Discard)
		if len(closed) != 1 || closed[0].Dialog.ID != "b" || closed[0].ClosedAt.Sub(closed[0].OpenedAt) != time.Minute {
			t.Fatalf("closed after a change: %+v", closed)
		}

		relay.update(State{Dialogs: []Dialog{ticked("c")}}, io.Discard)
		time.Sleep(time.Minute)
		if closed := relay.update(State{Locked: true}, io.Discard); len(closed) != 0 {
			t.Fatalf("a dialog behind the locked screen: %+v", closed)
		}

		relay.update(State{Dialogs: []Dialog{ticked("d")}}, io.Discard)
		gone, leave := context.WithCancel(t.Context())
		leave()
		relay.Answer(gone, Answer{ID: "d", Button: "Allow", Password: "secret", By: "iPhone"})
		relay.finish(1, "done")
		closed = relay.update(State{Dialogs: []Dialog{ticked("e")}}, io.Discard)
		if len(closed) != 1 || closed[0].Dialog.ID != "d" || closed[0].Answer != "Allow" || len(relay.answers) != 0 {
			t.Fatalf("an answer whose sender left: %+v", closed)
		}
	})
}

func TestAReportNeedsNoApproval(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		relay := NewRelay(filepath.Join(t.TempDir(), "approvals.json"))
		report := Dialog{ID: "a", Text: []string{"Notes quit unexpectedly."}, Buttons: []string{"Ignore", "Report…"}}
		notice := Dialog{ID: "c", App: "Notes", Text: []string{"Folder Not Found"}, Buttons: []string{"OK"}}
		relay.update(State{Dialogs: []Dialog{report, notice}}, io.Discard)
		time.Sleep(time.Minute)
		if relay.Waiting() || !relay.State().Dialogs[0].IsReport || !relay.State().Dialogs[1].IsReport {
			t.Fatal("a crash report or a dialog with only OK waits for approval")
		}

		relay.update(State{Dialogs: []Dialog{report, {ID: "b", Buttons: []string{"Don’t Allow", "Allow"}}}}, io.Discard)
		time.Sleep(time.Minute)
		if !relay.Waiting() {
			t.Fatal("a permission does not wait next to a crash report")
		}
	})
}
