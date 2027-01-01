package agent_test

import (
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/approvals"
)

func TestHistory(t *testing.T) {
	e := newEnv(t).enrolled()
	os.WriteFile(filepath.Join(e.state, "history.json"), []byte(`{"version":"0.0.9","entries":[]}`), 0o600)
	e.restart()
	e.server.RecordVersion()

	question := approvals.Dialog{ID: "d1", Text: []string{"“node” would like to access files in your Downloads folder."}, Buttons: []string{"Don’t Allow", "Allow"}}
	e.server.RecordDialog(approvals.Closed{Dialog: question, OpenedAt: e.now.Add(time.Minute), ClosedAt: e.now.Add(90 * time.Second), Answer: "Allow", By: "iPhone"})

	e.now = e.now.Add(2 * time.Minute)
	e.do(e.action, "POST", "/restart", `{"service":"caddy.service"}`)
	e.do(e.action, "POST", "/reboot", "")

	e.restart()
	e.server.RecordVersion()
	checkGolden(t, e.do(e.read, "GET", "/history", ""), "host-history.json")
	if rec := e.do(e.watcher, "GET", "/history", ""); rec.Code != http.StatusForbidden || strings.Contains(rec.Body.String(), "node") {
		t.Fatalf("the watcher read what the dialogs said: %d", rec.Code)
	}
}
