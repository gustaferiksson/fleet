package agent_test

import (
	"context"
	"iter"
	"net/http"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/clipboard"
	"github.com/gustaferiksson/fleet/internal/fleettest"
)

type fakeClipboard struct {
	fakeHost
	text string
}

func (f *fakeClipboard) Clipboard(context.Context) iter.Seq2[clipboard.Change, error] {
	return func(yield func(clipboard.Change, error) bool) { yield(clipboard.Change{Text: f.text}, nil) }
}

func (f *fakeClipboard) SetClipboard(_ context.Context, text string) error {
	f.text = text
	return nil
}

func TestClipboardNeedsTheActionKey(t *testing.T) {
	e := newEnv(t).enrolled()
	if rec := e.do(e.action, "GET", "/clipboard", ""); rec.Code != http.StatusNotFound {
		t.Fatalf("a host without a desktop: %d", rec.Code)
	}

	host := &fakeClipboard{text: "secret"}
	server, err := agent.NewServer(agent.Options{StateDir: e.state, SPKIID: spkiID, Host: host, Now: func() time.Time { return e.now }})
	if err != nil {
		t.Fatal(err)
	}
	e.server = server

	for _, key := range []fleettest.Signer{e.read, e.watcher} {
		if rec := e.do(key, "GET", "/clipboard", ""); rec.Code != http.StatusForbidden {
			t.Fatalf("a key without the action role read the clipboard: %d %s", rec.Code, rec.Body)
		}
		if rec := e.do(key, "PUT", "/clipboard", `{"text":"mine"}`); rec.Code != http.StatusForbidden || host.text != "secret" {
			t.Fatalf("a key without the action role changed the clipboard: %d", rec.Code)
		}
	}

	if rec := e.do(e.action, "GET", "/clipboard", ""); rec.Code != http.StatusOK || rec.Body.String() != "{\"text\":\"secret\"}\n" {
		t.Fatalf("action key: %d %s", rec.Code, rec.Body)
	}
	if rec := e.do(e.action, "PUT", "/clipboard", `{"text":"mine"}`); rec.Code != http.StatusNoContent || host.text != "mine" {
		t.Fatalf("action key: %d, text %q", rec.Code, host.text)
	}
}
