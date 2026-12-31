//go:build darwin

package launchd

import (
	"context"

	"github.com/gustaferiksson/fleet/internal/login"
)

func (h *Host) Login(ctx context.Context, username, password string) error {
	return login.Run(ctx, username, password)
}
