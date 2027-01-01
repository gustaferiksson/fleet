package approvals

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log"
	"os"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/gustaferiksson/fleet/internal/atomicfile"
	"github.com/gustaferiksson/fleet/internal/desktop"
)

const (
	defaultNotifyAfter = 20
	answerWithin       = 30 * time.Second
	restartAfter       = 5 * time.Second
)

var (
	ErrGone     = errors.New("that dialog is no longer open")
	ErrRejected = errors.New("the Mac did not accept the password")
	ErrFailed   = errors.New("the Mac did not take the answer")
)

type Dialog struct {
	ID            string   `json:"id"`
	Window        string   `json:"window,omitempty"`
	App           string   `json:"app,omitempty"`
	Text          []string `json:"text"`
	Buttons       []string `json:"buttons"`
	NeedsPassword bool     `json:"needsPassword"`
	IsReport      bool     `json:"isReport,omitempty"`
}

type State struct {
	Trusted bool     `json:"trusted"`
	Locked  bool     `json:"locked"`
	UsedAt  int64    `json:"usedAt,omitempty"`
	Dialogs []Dialog `json:"dialogs"`
	Settings
}

type Settings struct {
	NotifyAfter int `json:"notifyAfter"`
}

type Answer struct {
	ID       string `json:"id"`
	Button   string `json:"button"`
	Password string `json:"password,omitempty"`
	By       string `json:"-"`
}

type Closed struct {
	Dialog   Dialog
	OpenedAt time.Time
	ClosedAt time.Time
	Answer   string
	By       string
}

type openDialog struct {
	Closed
	waited bool
}

type request struct {
	Answer
	Number int       `json:"number"`
	Before time.Time `json:"before"`
}

type line struct {
	State   *State `json:"state,omitempty"`
	Request int    `json:"request,omitempty"`
	Result  string `json:"result,omitempty"`
}

type Relay struct {
	settingsPath string
	answering    sync.Mutex

	mu       sync.Mutex
	settings Settings
	request  int
	answers  map[int]Answer
	result   chan string
	state    State
	opened   map[string]openDialog
	idleFrom map[string]time.Time
	waiting  bool
	due      *time.Timer
	helper   io.Writer
	changed  chan struct{}
}

func NewRelay(settingsPath string) *Relay {
	settings := Settings{NotifyAfter: defaultNotifyAfter}
	data, err := os.ReadFile(settingsPath)
	if err == nil {
		err = json.Unmarshal(data, &settings)
	}
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		log.Printf("approvals settings: %v", err)
	}

	r := &Relay{settingsPath: settingsPath, settings: settings, answers: map[int]Answer{}, changed: make(chan struct{})}
	r.due = time.AfterFunc(time.Hour, r.recheck)
	return r
}

func (r *Relay) Set(settings Settings) error {
	data, err := json.Marshal(settings)
	if err != nil {
		return err
	}

	r.mu.Lock()
	defer r.mu.Unlock()
	if err := atomicfile.Write(r.settingsPath, data); err != nil {
		return err
	}
	r.settings = settings
	r.recheckLocked()
	return nil
}

func (r *Relay) Run(ctx context.Context, record func(Closed)) {
	for {
		if err := r.follow(ctx, record); err != nil && ctx.Err() == nil {
			log.Printf("approvals helper: %v", err)
		}
		for _, closed := range r.update(State{}, nil) {
			record(closed)
		}

		select {
		case <-ctx.Done():
			return
		case <-time.After(restartAfter):
		}
	}
}

func (r *Relay) follow(ctx context.Context, record func(Closed)) error {
	cmd, err := desktop.Helper(ctx, "approvals-helper")
	if errors.Is(err, desktop.ErrLoggedOut) {
		return nil
	}
	if err != nil {
		return err
	}

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		return err
	}

	decoder := json.NewDecoder(stdout)
	for {
		var next line
		if err := decoder.Decode(&next); err != nil {
			stdin.Close()
			return cmp.Or(cmd.Wait(), err)
		}
		if next.State != nil {
			for _, closed := range r.update(*next.State, stdin) {
				record(closed)
			}
			continue
		}
		r.finish(next.Request, next.Result)
	}
}

func (r *Relay) finish(number int, result string) {
	r.mu.Lock()
	defer r.mu.Unlock()

	answer := r.answers[number]
	delete(r.answers, number)
	for window, dialog := range r.opened {
		if result == "done" && dialog.Dialog.ID == answer.ID {
			dialog.Answer, dialog.By = answer.Button, answer.By
			r.opened[window] = dialog
		}
	}

	if number == r.request && r.result != nil {
		r.result <- result
		r.result = nil
	}
}

func (r *Relay) hasWaited(dialog openDialog) bool {
	from, asks := r.idleFrom[dialog.Dialog.ID]
	if !asks {
		from = dialog.OpenedAt
	}
	return dialog.waited || r.untilNotice(from) <= 0
}

// update returns the closed dialogs that Fleet answered or that stayed open for as long as notifyAfter.
func (r *Relay) update(state State, helper io.Writer) []Closed {
	r.mu.Lock()
	defer r.mu.Unlock()

	opened, idleFrom := map[string]openDialog{}, map[string]time.Time{}
	for i, dialog := range state.Dialogs {
		// macOS says that an app or the Mac crashed: Ignore, and Report… to send the details to Apple.
		isCrash := dialog.App == "" && slices.Contains(dialog.Buttons, "Ignore") && slices.ContainsFunc(dialog.Buttons, func(b string) bool { return strings.HasPrefix(b, "Report") })
		isReport := isCrash || len(dialog.Buttons) == 1 && !dialog.NeedsPassword
		state.Dialogs[i].IsReport = isReport

		// A dialog whose words change gets another id in the same window.
		window := cmp.Or(dialog.Window, dialog.ID)
		current := openDialog{Closed: Closed{Dialog: state.Dialogs[i], OpenedAt: time.Now()}}
		if earlier, known := r.opened[window]; known && earlier.Dialog.ID == dialog.ID {
			current = earlier
		} else if known && earlier.Answer == "" {
			current.OpenedAt, current.waited = earlier.OpenedAt, r.hasWaited(earlier)
		}
		opened[window] = current

		if isReport {
			continue
		}

		from, known := r.idleFrom[dialog.ID]
		if !known {
			from = time.Now()
		}
		if usedAt := time.Unix(state.UsedAt, 0); r.untilNotice(from) > 0 && usedAt.After(from) {
			from = usedAt
		}
		idleFrom[dialog.ID] = from
	}

	var closed []Closed
	for window, dialog := range r.opened {
		if current, isOpen := opened[window]; isOpen && (dialog.Answer == "" || current.Dialog.ID == dialog.Dialog.ID) {
			continue
		}
		// Without the helper, or behind a locked screen, nothing tells whether an unanswered dialog is still open.
		if dialog.Answer == "" && (helper == nil || state.Locked || !r.hasWaited(dialog)) {
			continue
		}
		dialog.ClosedAt = time.Now()
		closed = append(closed, dialog.Closed)
	}
	if helper == nil {
		clear(r.answers)
	}

	r.state, r.opened, r.idleFrom, r.helper = state, opened, idleFrom, helper
	r.recheckLocked()
	return closed
}

func (r *Relay) untilNotice(idleFrom time.Time) time.Duration {
	return time.Duration(r.settings.NotifyAfter)*time.Second - time.Since(idleFrom)
}

func (r *Relay) recheck() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.recheckLocked()
}

func (r *Relay) recheckLocked() {
	waiting, next := false, time.Hour
	for _, from := range r.idleFrom {
		left := r.untilNotice(from)
		if left <= 0 {
			waiting = true
			continue
		}
		next = min(next, left)
	}
	r.due.Reset(next)

	if waiting != r.waiting {
		r.waiting = waiting
		close(r.changed)
		r.changed = make(chan struct{})
	}
}

func (r *Relay) Changed() <-chan struct{} {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.changed
}

func (r *Relay) State() State {
	r.mu.Lock()
	defer r.mu.Unlock()
	// At the login window there is no helper, so nothing tells whether it has access.
	isTrusted := r.helper == nil || r.state.Trusted
	return State{Trusted: isTrusted, Locked: r.state.Locked, Dialogs: append([]Dialog{}, r.state.Dialogs...), Settings: r.settings}
}

func (r *Relay) Waiting() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.waiting
}

func (r *Relay) Answer(ctx context.Context, answer Answer) error {
	r.answering.Lock()
	defer r.answering.Unlock()

	r.mu.Lock()
	open := slices.ContainsFunc(r.state.Dialogs, func(d Dialog) bool { return d.ID == answer.ID })
	helper := r.helper
	r.request++
	number, finished := r.request, make(chan string, 1)
	r.result = finished
	if open {
		r.answers[number] = Answer{ID: answer.ID, Button: answer.Button, By: answer.By}
	}
	r.mu.Unlock()
	if !open {
		return ErrGone
	}

	if err := json.NewEncoder(helper).Encode(request{Answer: answer, Number: number, Before: time.Now().Add(answerWithin)}); err != nil {
		return err
	}

	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(answerWithin):
		return ErrFailed
	case result := <-finished:
		switch result {
		case "done":
			return nil
		case "gone":
			return ErrGone
		case "rejected":
			return ErrRejected
		}
		return ErrFailed
	}
}
