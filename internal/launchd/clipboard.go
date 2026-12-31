//go:build darwin

package launchd

import (
	"context"
	"iter"

	"github.com/gustaferiksson/fleet/internal/clipboard"
)

func (h *Host) Clipboard(ctx context.Context) iter.Seq2[clipboard.Change, error] {
	return clipboard.Watch(ctx)
}

func (h *Host) SetClipboard(ctx context.Context, text string) error { return clipboard.Set(ctx, text) }
