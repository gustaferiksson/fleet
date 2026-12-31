package apps

import (
	"context"
	"encoding/json"
	"strconv"
	"time"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

const answerTimeout = 10 * time.Second

type App struct {
	PID      int    `json:"pid"`
	Name     string `json:"name"`
	BundleID string `json:"bundleId"`
}

func List(ctx context.Context) ([]App, error) {
	out, err := desktop.Ask(ctx, answerTimeout, "apps-helper")
	if err != nil {
		return nil, err
	}

	var apps []App
	err = json.Unmarshal(out, &apps)
	return apps, err
}

func Quit(ctx context.Context, pid int, start time.Time) (isApp bool, err error) {
	out, err := desktop.Ask(ctx, answerTimeout, "apps-helper", strconv.Itoa(pid), strconv.FormatInt(start.Unix(), 10))
	if err != nil {
		return false, err
	}
	err = json.Unmarshal(out, &isApp)
	return isApp, err
}
