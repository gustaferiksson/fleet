package apps

import (
	"context"
	"encoding/json"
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
	return apps, json.Unmarshal(out, &apps)
}
