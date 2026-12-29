package approvals

import (
	"context"
	"errors"
	"io"
	"path/filepath"
	"testing"
	"testing/synctest"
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
