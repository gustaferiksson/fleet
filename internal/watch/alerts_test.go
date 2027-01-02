package watch

import (
	"encoding/json"
	"fmt"
	"slices"
	"testing"
	"time"
)

type poll struct {
	after  time.Duration
	status string
}

const (
	down     = ""
	shutdown = `{"event":"shutdown"}`
)

var start = time.Date(2026, 12, 20, 3, 0, 0, 0, time.UTC)

func run(t *testing.T, st *hostState, polls []poll) [][]string {
	t.Helper()

	now := start
	var out [][]string
	for _, p := range polls {
		now = now.Add(p.after)

		var events []Event
		if p.status == shutdown {
			var event agentEvent
			if err := json.Unmarshal([]byte(p.status), &event); err != nil {
				t.Fatalf("fixture %s: %v", p.status, err)
			}
			events = st.observeEvent("atlas", event, now)
		} else {
			var status *agentStatus
			if p.status != down {
				status = &agentStatus{}
				if err := json.Unmarshal([]byte(p.status), status); err != nil {
					t.Fatalf("fixture %s: %v", p.status, err)
				}
			}
			events = st.observe("atlas", status, now)
		}

		var got []string
		for _, e := range events {
			n := e.notification()
			got = append(got, fmt.Sprintf("%s %s %s: %s", n.Data["state"], n.CollapseID, n.Level, n.Body))
		}
		out = append(out, got)
	}
	return out
}

func svc(id, state string, restarts int) string {
	return fmt.Sprintf(`{"bootId":"b1","disk":{"usedBytes":50,"totalBytes":100},"services":[{"id":%q,"state":%q,"restarts":%d}]}`, id, state, restarts)
}

func expect(t *testing.T, got [][]string, want ...[]string) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("got %d polls, want %d", len(got), len(want))
	}
	for i := range want {
		if !slices.Equal(got[i], want[i]) {
			t.Fatalf("poll %d: got %q, want %q", i+1, got[i], want[i])
		}
	}
}

func TestServiceFailed(t *testing.T) {
	got := run(t, &hostState{}, []poll{
		{0, svc("caddy.service", "running", 0)},
		{time.Minute, svc("caddy.service", "failed", 0)},
		{time.Minute, svc("caddy.service", "failed", 0)},
		{time.Minute, svc("caddy.service", "starting", 0)},
		{time.Minute, svc("caddy.service", "failed", 0)},
		{time.Minute, `{"bootId":"b1","services":[]}`},
	})
	expect(t, got,
		nil,
		[]string{"firing atlas/caddy.service/service-failed time-sensitive: caddy.service failed"},
		nil,
		[]string{"resolved atlas/caddy.service/service-failed passive: caddy.service recovered"},
		[]string{"firing atlas/caddy.service/service-failed time-sensitive: caddy.service failed"},
		[]string{"resolved atlas/caddy.service/service-failed passive: caddy.service recovered"},
	)
}

func TestNeedsApproval(t *testing.T) {
	got := run(t, &hostState{}, []poll{
		{0, `{"bootId":"b1","needsApproval":false}`},
		{time.Minute, `{"bootId":"b1","needsApproval":true}`},
		{time.Minute, `{"bootId":"b1","needsApproval":true}`},
		{time.Minute, `{"bootId":"b1"}`},
	})
	expect(t, got,
		nil,
		[]string{"firing atlas//needs-approval time-sensitive: Waiting for your approval"},
		nil,
		[]string{"resolved atlas//needs-approval passive: No longer waiting for approval"},
	)
}

func TestAppleDaemonFailuresDoNotAlert(t *testing.T) {
	failed := `{"bootId":"b1","services":[
		{"id":"com.apple.wifiFirmwareLoader","kind":"launchd","group":"system","state":"failed"},
		{"id":"com.example.backup","kind":"launchd","group":"services","state":"failed"},
		{"id":"systemd-resolved.service","kind":"systemd","group":"system","state":"failed"}]}`

	expect(t, run(t, &hostState{}, []poll{{0, failed}}), []string{
		"firing atlas/com.example.backup/service-failed time-sensitive: com.example.backup failed",
		"firing atlas/systemd-resolved.service/service-failed time-sensitive: systemd-resolved.service failed",
	})
}

func TestCrashLoop(t *testing.T) {
	polls := []poll{
		{0, svc("app.service", "running", 0)},
		{time.Minute, svc("app.service", "starting", 1)},
		{time.Minute, svc("app.service", "starting", 2)},
		{time.Minute, svc("app.service", "running", 3)},
	}
	for range 10 {
		polls = append(polls, poll{time.Minute, svc("app.service", "running", 3)})
	}

	want := [][]string{nil, nil, nil, {"firing atlas/app.service/crash-loop time-sensitive: app.service is crash looping"}}
	for range 9 {
		want = append(want, nil)
	}
	want = append(want, []string{"resolved atlas/app.service/crash-loop passive: app.service stopped crash looping"})

	expect(t, run(t, &hostState{}, polls), want...)
}

func TestOnlyNeededRestartCountsAreKept(t *testing.T) {
	var polls []poll
	for count := range 6000 {
		polls = append(polls, poll{100 * time.Millisecond, svc("app.service", "running", count)})
	}

	st := &hostState{}
	run(t, st, polls)
	if kept := len(st.Restarts["app.service"].Samples); kept > crashLoopRestarts+1 {
		t.Fatalf("kept %d restart counts", kept)
	}
}

func TestSlowRestartsAreNoCrashLoop(t *testing.T) {
	var polls []poll
	for minute := range 31 {
		polls = append(polls, poll{time.Minute, svc("app.service", "running", minute/5)})
	}

	for i, events := range run(t, &hostState{}, polls) {
		if events != nil {
			t.Fatalf("minute %d: %q", i, events)
		}
	}
}

func TestCrashLoopIgnoresCounterResetAndReboot(t *testing.T) {
	got := run(t, &hostState{}, []poll{
		{0, svc("app.service", "running", 2)},
		{time.Minute, svc("app.service", "running", 0)},
		{time.Minute, svc("app.service", "running", 2)},
		{time.Minute, `{"bootId":"b2","services":[{"id":"app.service","state":"running","restarts":0}]}`},
		{time.Minute, `{"bootId":"b2","services":[{"id":"app.service","state":"running","restarts":2}]}`},
	})
	expect(t, got, nil, nil, nil, []string{"firing atlas//rebooted passive: Rebooted"}, nil)
}

func TestUnreachableAndReboot(t *testing.T) {
	up := svc("caddy.service", "running", 0)
	rebooted := `{"bootId":"b2","services":[{"id":"caddy.service","state":"running","restarts":0}]}`

	got := run(t, &hostState{}, []poll{
		{0, up},
		{time.Minute, down},
		{time.Minute, down},
		{time.Minute, rebooted},
		{time.Minute, down},
		{time.Minute, down},
		{time.Minute, down},
		{time.Minute, down},
		{time.Minute, rebooted},
	})
	expect(t, got,
		nil,
		nil,
		nil,
		[]string{"firing atlas//rebooted passive: Rebooted"},
		nil,
		nil,
		[]string{"firing atlas//unreachable time-sensitive: Unreachable"},
		nil,
		[]string{"resolved atlas//unreachable passive: Reachable again"},
	)
}

func TestPlannedReboot(t *testing.T) {
	up := svc("caddy.service", "running", 0)
	rebooted := `{"bootId":"b2","services":[{"id":"caddy.service","state":"running","restarts":0}]}`

	polls := []poll{{0, up}, {time.Minute, shutdown}}
	for range 9 {
		polls = append(polls, poll{time.Minute, down})
	}
	st := &hostState{}
	got := run(t, st, polls)
	for i, events := range got {
		if events != nil {
			t.Fatalf("poll %d during the reboot: %q", i+1, events)
		}
	}
	if state := st.overall(start.Add(10 * time.Minute)); state != "rebooting" {
		t.Fatalf("state %s, want rebooting", state)
	}

	got = run(t, st, []poll{{10*time.Minute + 30*time.Second, rebooted}})
	expect(t, got, []string{"firing atlas//rebooted passive: Rebooted"})
	if state := st.overall(start.Add(11 * time.Minute)); state != "ok" {
		t.Fatalf("state %s after the reboot, want ok", state)
	}
}

func TestPlannedRebootThatNeverReturns(t *testing.T) {
	polls := []poll{{0, svc("caddy.service", "running", 0)}, {time.Minute, shutdown}}
	for range 11 {
		polls = append(polls, poll{time.Minute, down})
	}
	polls = append(polls, poll{time.Minute, `{"bootId":"b2"}`})

	want := make([][]string, 11)
	want = append(want,
		[]string{"firing atlas//unreachable time-sensitive: Unreachable"},
		nil,
		[]string{"resolved atlas//unreachable passive: Reachable again", "firing atlas//rebooted passive: Rebooted"},
	)
	expect(t, run(t, &hostState{}, polls), want...)
}

func TestDiskHysteresis(t *testing.T) {
	disk := func(used int) string {
		return fmt.Sprintf(`{"bootId":"b1","disk":{"usedBytes":%d,"totalBytes":100}}`, used)
	}

	got := run(t, &hostState{}, []poll{
		{0, disk(89)},
		{time.Minute, disk(90)},
		{time.Minute, disk(95)},
		{time.Minute, disk(86)},
		{time.Minute, disk(91)},
		{time.Minute, disk(84)},
	})
	expect(t, got,
		nil,
		[]string{"firing atlas//disk active: Disk 90% full"},
		nil,
		nil,
		nil,
		[]string{"resolved atlas//disk passive: Disk below 85%"},
	)
}

func TestUpdateFailed(t *testing.T) {
	got := run(t, &hostState{}, []poll{
		{0, `{"bootId":"b1","failedUpdate":"0.2.0"}`},
		{time.Minute, `{"bootId":"b1","failedUpdate":"0.2.0"}`},
		{time.Minute, `{"bootId":"b1"}`},
	})
	expect(t, got,
		[]string{"firing atlas//update-failed active: Update to 0.2.0 failed and was rolled back"},
		nil,
		[]string{"resolved atlas//update-failed passive: Updated"},
	)
}

func TestStateSurvivesRestart(t *testing.T) {
	st := &hostState{}
	run(t, st, []poll{{0, svc("caddy.service", "failed", 0)}})

	data, _ := json.Marshal(st)
	var restored hostState
	json.Unmarshal(data, &restored)

	got := run(t, &restored, []poll{{time.Minute, svc("caddy.service", "failed", 0)}})
	expect(t, got, nil)
}
