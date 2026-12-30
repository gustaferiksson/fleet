//go:build darwin

package launchd

import (
	"context"

	"github.com/gustaferiksson/fleet/internal/display"
)

func (h *Host) Display(ctx context.Context) (display.State, error) { return display.Read(ctx) }

func (h *Host) SetDisplay(ctx context.Context, size display.Size) (display.State, error) {
	return display.Set(ctx, size)
}
