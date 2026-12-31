//go:build darwin

package launchd

import (
	"context"

	"github.com/gustaferiksson/fleet/internal/amped"
)

func (h *Host) Amped(ctx context.Context) (amped.State, error) { return amped.Run(ctx, "status") }

func (h *Host) SetAmped(ctx context.Context, setting string, on bool) (amped.State, error) {
	if on {
		return amped.Run(ctx, setting, "on")
	}
	return amped.Run(ctx, setting, "off")
}
