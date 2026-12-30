package display

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

const (
	answerTimeout = 10 * time.Second
	changeTries   = 40
	minHeight     = 600
)

type Size struct {
	Width  int  `json:"width"`
	Height int  `json:"height"`
	Retina bool `json:"retina"`
}

type State struct {
	Size    Size   `json:"size"`
	Virtual bool   `json:"virtual"`
	Sizes   []Size `json:"sizes"`
}

var changing sync.Mutex

func (s Size) String() string {
	if s.Retina {
		return fmt.Sprintf("%dx%d@2x", s.Width, s.Height)
	}
	return fmt.Sprintf("%dx%d", s.Width, s.Height)
}

// Each question is a new process, because one without a run loop never hears that the displays have changed.
func Read(ctx context.Context) (State, error) {
	out, err := help(ctx)
	if err != nil {
		return State{}, err
	}

	var state State
	return state, json.Unmarshal(out, &state)
}

func Set(ctx context.Context, size Size) (State, error) {
	changing.Lock()
	defer changing.Unlock()

	// The change can cut the connection it was asked over, and must still be finished or taken back.
	ctx = context.WithoutCancel(ctx)
	before, err := Read(ctx)
	if err != nil {
		return State{}, err
	}
	if _, err := help(ctx, size.String()); err != nil {
		return State{}, err
	}

	for range changeTries {
		state, err := Read(ctx)
		if err == nil && state.Virtual == before.Virtual && state.Size == size {
			return state, nil
		}
		time.Sleep(500 * time.Millisecond)
	}

	_, err = help(ctx, before.Size.String())
	return State{}, errors.Join(fmt.Errorf("the Mac did not take %v", size), err)
}

func help(ctx context.Context, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, answerTimeout)
	defer cancel()

	cmd, err := desktop.Helper(ctx, "display-helper", args...)
	if err != nil {
		return nil, err
	}

	out, err := cmd.Output()
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return nil, errors.New(strings.TrimPrefix(string(bytes.TrimSpace(exit.Stderr)), "fleet: "))
	}
	return out, err
}

func choices(current Size, sizes []Size) []Size {
	best := map[[2]int]Size{{current.Width, current.Height}: current}
	for _, size := range sizes {
		key := [2]int{size.Width, size.Height}
		if known, ok := best[key]; !ok || (size.Retina && !known.Retina && known != current) {
			best[key] = size
		}
	}

	var list []Size
	for _, size := range best {
		list = append(list, size)
	}
	slices.SortFunc(list, func(a, b Size) int { return cmp.Or(b.Width-a.Width, b.Height-a.Height) })
	return list
}
