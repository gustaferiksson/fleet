package watch

import (
	"cmp"
	"fmt"
	"maps"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/gustaferiksson/fleet/internal/apns"
)

const (
	unreachableAfter  = 3
	crashLoopRestarts = 3
	crashLoopWindow   = 10 * time.Minute
	diskFullAt        = 0.90
	diskClearBelow    = 0.85
	rebootGrace       = 10 * time.Minute
	maxFlood          = 60
	floodWindow       = 10 * time.Minute
	maxServices       = 1000
	maxTextLength     = 256
)

type Kind string

const (
	ServiceFailed      Kind = "service-failed"
	CrashLoop          Kind = "crash-loop"
	Unreachable        Kind = "unreachable"
	Rebooted           Kind = "rebooted"
	DiskFull           Kind = "disk"
	UpdateFailed       Kind = "update-failed"
	NeedsApproval      Kind = "needs-approval"
	NeedsUnlock        Kind = "needs-unlock"
	WatcherUnreachable Kind = "watcher-unreachable"
)

var kinds = map[Kind]struct {
	level    apns.Level
	firing   string
	resolved string
}{
	ServiceFailed:      {apns.TimeSensitive, "{service} failed", "{service} recovered"},
	CrashLoop:          {apns.TimeSensitive, "{service} is crash looping", "{service} stopped crash looping"},
	Unreachable:        {apns.TimeSensitive, "Unreachable", "Reachable again"},
	NeedsApproval:      {apns.TimeSensitive, "Waiting for your approval", "No longer waiting for approval"},
	NeedsUnlock:        {apns.TimeSensitive, "Waiting to be unlocked", "Unlocked"},
	WatcherUnreachable: {apns.TimeSensitive, "Watcher unreachable", "Watcher reachable again"},
	Rebooted:           {apns.Passive, "Rebooted", ""},
	DiskFull:           {apns.Active, "Disk {detail} full", "Disk below 85%"},
	UpdateFailed:       {apns.Active, "Update to {detail} failed and was rolled back", "Updated"},
}

type Alert struct {
	Kind    Kind      `json:"kind"`
	Service string    `json:"service,omitempty"`
	Detail  string    `json:"detail,omitempty"`
	Since   time.Time `json:"since"`
}

type Event struct {
	Host     string
	Label    string
	Alert    Alert
	Resolved bool
}

type agentStatus struct {
	BootID        string         `json:"bootId"`
	Disk          diskUsage      `json:"disk"`
	KeysetVersion int            `json:"keysetVersion"`
	FailedUpdate  string         `json:"failedUpdate"`
	NeedsApproval bool           `json:"needsApproval"`
	Services      []agentService `json:"services"`
}

type diskUsage struct {
	UsedBytes  uint64 `json:"usedBytes"`
	TotalBytes uint64 `json:"totalBytes"`
}

type agentService struct {
	ID       string `json:"id"`
	Kind     string `json:"kind"`
	Group    string `json:"group"`
	State    string `json:"state"`
	Restarts int    `json:"restarts"`
}

type agentEvent struct {
	Event   string        `json:"event"`
	Status  *agentStatus  `json:"status"`
	Service *agentService `json:"service"`
}

type hostState struct {
	BootID     string                     `json:"bootId,omitempty"`
	Failures   int                        `json:"failures,omitempty"`
	LastSeen   time.Time                  `json:"lastSeen,omitzero"`
	ShutdownAt time.Time                  `json:"shutdownAt,omitzero"`
	Restarts   map[string]*restartHistory `json:"restarts,omitempty"`
	Alerts     []Alert                    `json:"alerts,omitempty"`

	notified map[Kind][]time.Time
	knocking bool
	knocked  bool
	knockAt  time.Time
}

type restartHistory struct {
	Samples  []restartSample `json:"samples"`
	LastRise time.Time       `json:"lastRise,omitzero"`
}

type restartSample struct {
	At    time.Time `json:"at"`
	Count int       `json:"count"`
}

func (st *hostState) observe(host string, status *agentStatus, now time.Time) []Event {
	if status == nil {
		return st.fail(host, Unreachable, now)
	}

	// An agent that was broken into must not fill the watcher's disk.
	if len(status.BootID) > maxTextLength || len(status.FailedUpdate) > maxTextLength || len(status.Services) > maxServices || slices.ContainsFunc(status.Services, func(svc agentService) bool { return len(svc.ID) > maxTextLength }) {
		return st.fail(host, Unreachable, now)
	}

	events := st.succeed(host, Unreachable, now)
	if st.BootID != "" && status.BootID != st.BootID {
		events = append(events, Event{Host: host, Alert: Alert{Kind: Rebooted, Since: now}})
		st.ShutdownAt = time.Time{}
		for _, history := range st.Restarts {
			history.Samples = nil
		}
	}
	st.BootID = status.BootID

	events = append(events, st.observeServices(host, status.Services, now)...)
	events = append(events, st.observeDisk(host, status.Disk, now)...)
	events = append(events, st.observeApproval(host, status.NeedsApproval, now)...)
	return append(events, st.observeUpdate(host, status.FailedUpdate, now)...)
}

func (st *hostState) observeEvent(host string, event agentEvent, now time.Time) []Event {
	if event.Status != nil {
		return st.observe(host, event.Status, now)
	}

	events := st.succeed(host, Unreachable, now)
	if event.Event == "shutdown" {
		st.ShutdownAt = now
	}
	if event.Service != nil && st.Restarts[event.Service.ID] != nil {
		events = append(events, st.observeService(host, *event.Service, now)...)
	}
	return events
}

func (st *hostState) fail(host string, kind Kind, now time.Time) []Event {
	st.Failures++
	if st.Failures < unreachableAfter || now.Sub(st.ShutdownAt) < rebootGrace {
		return nil
	}
	return st.open(host, Alert{Kind: kind, Since: now})
}

func (st *hostState) succeed(host string, kind Kind, now time.Time) []Event {
	st.Failures = 0
	st.LastSeen = now
	return append(st.close(host, kind, ""), st.close(host, NeedsUnlock, "")...)
}

func (st *hostState) floods(kind Kind, now time.Time) bool {
	if st.notified == nil {
		st.notified = map[Kind][]time.Time{}
	}
	st.notified[kind] = slices.DeleteFunc(st.notified[kind], func(at time.Time) bool { return now.Sub(at) > floodWindow })
	if len(st.notified[kind]) >= maxFlood {
		return true
	}

	st.notified[kind] = append(st.notified[kind], now)
	return false
}

func (st *hostState) observeServices(host string, services []agentService, now time.Time) []Event {
	var events []Event
	present := map[string]bool{}
	for _, svc := range services {
		present[svc.ID] = true
		events = append(events, st.observeService(host, svc, now)...)
	}

	for _, alert := range slices.Clone(st.Alerts) {
		if alert.Service != "" && !present[alert.Service] {
			events = append(events, st.close(host, alert.Kind, alert.Service)...)
		}
	}
	maps.DeleteFunc(st.Restarts, func(id string, _ *restartHistory) bool { return !present[id] })
	return events
}

func (st *hostState) observeService(host string, svc agentService, now time.Time) []Event {
	appleDaemon := svc.Kind == "launchd" && svc.Group == "system"

	var events []Event
	if svc.State == "failed" && !appleDaemon {
		events = st.open(host, Alert{Kind: ServiceFailed, Service: svc.ID, Since: now})
	} else {
		events = st.close(host, ServiceFailed, svc.ID)
	}
	return append(events, st.observeRestarts(host, svc, now)...)
}

func (st *hostState) observeRestarts(host string, svc agentService, now time.Time) []Event {
	if st.Restarts == nil {
		st.Restarts = map[string]*restartHistory{}
	}
	history := st.Restarts[svc.ID]
	if history == nil {
		history = &restartHistory{}
		st.Restarts[svc.ID] = history
	}

	last := len(history.Samples) - 1
	if last >= 0 && svc.Restarts > history.Samples[last].Count {
		history.LastRise = now
	}
	if last >= 0 && svc.Restarts < history.Samples[last].Count {
		history.Samples = nil
	}

	recent := slices.DeleteFunc(history.Samples, func(s restartSample) bool {
		return now.Sub(s.At) > crashLoopWindow || s.Count == svc.Restarts
	})
	for len(recent) > 1 && svc.Restarts-recent[1].Count >= crashLoopRestarts {
		recent = recent[1:]
	}
	history.Samples = append(recent, restartSample{At: now, Count: svc.Restarts})

	if svc.Restarts-history.Samples[0].Count >= crashLoopRestarts {
		return st.open(host, Alert{Kind: CrashLoop, Service: svc.ID, Since: now})
	}
	if now.Sub(history.LastRise) < crashLoopWindow {
		return nil
	}
	return st.close(host, CrashLoop, svc.ID)
}

func (st *hostState) observeDisk(host string, disk diskUsage, now time.Time) []Event {
	if disk.TotalBytes == 0 {
		return nil
	}

	used := float64(disk.UsedBytes) / float64(disk.TotalBytes)
	if used >= diskFullAt {
		return st.open(host, Alert{Kind: DiskFull, Detail: fmt.Sprintf("%d%%", int(used*100)), Since: now})
	}
	if used < diskClearBelow {
		return st.close(host, DiskFull, "")
	}
	return nil
}

func (st *hostState) observeUpdate(host, failedVersion string, now time.Time) []Event {
	if failedVersion != "" {
		return st.open(host, Alert{Kind: UpdateFailed, Detail: failedVersion, Since: now})
	}
	return st.close(host, UpdateFailed, "")
}

func (st *hostState) observeApproval(host string, waiting bool, now time.Time) []Event {
	if waiting {
		return st.open(host, Alert{Kind: NeedsApproval, Since: now})
	}
	return st.close(host, NeedsApproval, "")
}

func (st *hostState) open(host string, alert Alert) []Event {
	if slices.ContainsFunc(st.Alerts, func(a Alert) bool { return a.Kind == alert.Kind && a.Service == alert.Service }) {
		return nil
	}
	st.Alerts = append(st.Alerts, alert)
	return []Event{{Host: host, Alert: alert}}
}

func (st *hostState) close(host string, kind Kind, service string) []Event {
	i := slices.IndexFunc(st.Alerts, func(a Alert) bool { return a.Kind == kind && a.Service == service })
	if i < 0 {
		return nil
	}

	alert := st.Alerts[i]
	st.Alerts = slices.Delete(st.Alerts, i, i+1)
	return []Event{{Host: host, Alert: alert, Resolved: true}}
}

func (st *hostState) isLocked() bool {
	return slices.ContainsFunc(st.Alerts, func(a Alert) bool { return a.Kind == NeedsUnlock })
}

func (st *hostState) overall(now time.Time) string {
	if st.isLocked() || slices.ContainsFunc(st.Alerts, func(a Alert) bool { return a.Kind == Unreachable }) {
		return "unreachable"
	}
	if now.Sub(st.ShutdownAt) < rebootGrace {
		return "rebooting"
	}
	if len(st.Alerts) > 0 {
		return "degraded"
	}
	if st.LastSeen.IsZero() {
		return "unknown"
	}
	return "ok"
}

func (e Event) notification() apns.Notification {
	kind := kinds[e.Alert.Kind]
	link := "fleet://host/" + url.PathEscape(e.Host)
	if e.Alert.Service != "" {
		link += "/service/" + url.PathEscape(e.Alert.Service)
	}

	text, level, state := kind.firing, kind.level, "firing"
	if e.Resolved {
		text, level, state = kind.resolved, apns.Passive, "resolved"
	}

	return apns.Notification{
		Title:      cmp.Or(e.Label, e.Host),
		Body:       strings.NewReplacer("{service}", e.Alert.Service, "{detail}", e.Alert.Detail).Replace(text),
		Level:      level,
		CollapseID: e.Host + "/" + e.Alert.Service + "/" + string(e.Alert.Kind),
		WakesApp:   e.Resolved && (e.Alert.Kind == NeedsApproval || e.Alert.Kind == NeedsUnlock),
		Data: map[string]string{
			"host":    e.Host,
			"service": e.Alert.Service,
			"alert":   string(e.Alert.Kind),
			"state":   state,
			"link":    link,
		},
	}
}
