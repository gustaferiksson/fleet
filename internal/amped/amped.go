package amped

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"time"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

const (
	tool          = "/Applications/Amped.app/Contents/Helpers/amped"
	answerTimeout = 45 * time.Second
)

var ErrMissing = errors.New("Amped 0.4.3 or newer is not installed on this Mac")

type State struct {
	KeepAwake bool `json:"keepAwake"`
	LidClosed bool `json:"lidClosed"`
}

func Run(ctx context.Context, command ...string) (State, error) {
	if _, err := os.Stat(tool); err != nil {
		return State{}, ErrMissing
	}

	out, err := desktop.Ask(ctx, answerTimeout, "amped-helper", append(command, "--json")...)
	if err != nil {
		return State{}, err
	}

	var state State
	err = json.Unmarshal(out, &state)
	return state, err
}
