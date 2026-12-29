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
	"sync"
	"time"
)

const (
	noticeAfter  = 15 * time.Second
	answerWithin = 30 * time.Second
	restartAfter = 5 * time.Second
)

var (
	ErrGone     = errors.New("that dialog is no longer open")
	ErrRejected = errors.New("the Mac did not accept the password")
	ErrFailed   = errors.New("the Mac did not take the answer")
)

type Dialog struct {
	ID            string   `json:"id"`
	App           string   `json:"app,omitempty"`
	Text          []string `json:"text"`
	Buttons       []string `json:"buttons"`
	NeedsPassword bool     `json:"needsPassword"`
}

type State struct {
	Trusted bool     `json:"trusted"`
	Locked  bool     `json:"locked"`
	InUse   bool     `json:"inUse"`
	Dialogs []Dialog `json:"dialogs"`
}

type Answer struct {
	ID       string `json:"id"`
	Button   string `json:"button"`
	Password string `json:"password,omitempty"`
}

type request struct {
	Answer
	Number int `json:"number"`
}

type line struct {
	State   *State `json:"state,omitempty"`
	Request int    `json:"request,omitempty"`
	Result  string `json:"result,omitempty"`
}

type Relay struct {
	answering sync.Mutex

	mu       sync.Mutex
	request  int
	result   chan string
	state    State
	openedAt map[string]time.Time
	helper   io.Writer
	changed  chan struct{}
}

func NewRelay() *Relay {
	return &Relay{openedAt: map[string]time.Time{}, changed: make(chan struct{})}
}

func (r *Relay) Run(ctx context.Context) {
	for {
		if err := r.follow(ctx); err != nil && ctx.Err() == nil {
			log.Printf("approvals helper: %v", err)
		}
		r.update(State{}, nil)

		select {
		case <-ctx.Done():
			return
		case <-time.After(restartAfter):
		}
	}
}

func (r *Relay) follow(ctx context.Context) error {
	cmd, err := helperCommand(ctx)
	if cmd == nil || err != nil {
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
			r.update(*next.State, stdin)
			continue
		}
		r.finish(next.Request, next.Result)
	}
}

func (r *Relay) finish(number int, result string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if number == r.request && r.result != nil {
		r.result <- result
		r.result = nil
	}
}

func (r *Relay) update(state State, helper io.Writer) {
	r.mu.Lock()
	defer r.mu.Unlock()

	openedAt := map[string]time.Time{}
	for _, dialog := range state.Dialogs {
		at, known := r.openedAt[dialog.ID]
		if !known {
			at = time.Now()
			time.AfterFunc(noticeAfter, r.announce)
		}
		openedAt[dialog.ID] = at
	}

	r.state, r.openedAt, r.helper = state, openedAt, helper
	r.announceLocked()
}

func (r *Relay) announce() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.announceLocked()
}

func (r *Relay) announceLocked() {
	close(r.changed)
	r.changed = make(chan struct{})
}

func (r *Relay) Changed() <-chan struct{} {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.changed
}

func (r *Relay) State() State {
	r.mu.Lock()
	defer r.mu.Unlock()
	return State{Trusted: r.state.Trusted, Locked: r.state.Locked, InUse: r.state.InUse, Dialogs: append([]Dialog{}, r.state.Dialogs...)}
}

func (r *Relay) Waiting() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, at := range r.openedAt {
		if !r.state.InUse && time.Since(at) >= noticeAfter {
			return true
		}
	}
	return false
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
	r.mu.Unlock()
	if !open {
		return ErrGone
	}

	if err := json.NewEncoder(helper).Encode(request{Answer: answer, Number: number}); err != nil {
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
