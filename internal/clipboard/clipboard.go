package clipboard

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"iter"
	"strings"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

const maxText = 1 << 20

type Change struct {
	Text string `json:"text"`
}

// The first change is empty and says that the clipboard is being watched.
func Watch(ctx context.Context) iter.Seq2[Change, error] {
	return func(yield func(Change, error) bool) {
		ctx, cancel := context.WithCancel(ctx)
		defer cancel()

		cmd, err := desktop.Helper(ctx, "clipboard-helper")
		if err != nil {
			yield(Change{}, err)
			return
		}
		out, err := cmd.StdoutPipe()
		if err != nil {
			yield(Change{}, err)
			return
		}
		if _, err := cmd.StdinPipe(); err != nil {
			yield(Change{}, err)
			return
		}
		if err := cmd.Start(); err != nil {
			yield(Change{}, err)
			return
		}
		defer func() {
			cancel()
			cmd.Wait()
		}()

		decoder := json.NewDecoder(out)
		for {
			var change Change
			err := decoder.Decode(&change)
			if ctx.Err() != nil || !yield(change, err) || err != nil {
				return
			}
		}
	}
}

func Set(ctx context.Context, text string) error {
	cmd, err := desktop.Helper(ctx, "clipboard-helper", "set")
	if err != nil {
		return err
	}

	cmd.Stdin = strings.NewReader(text)
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("setting the clipboard: %w: %s", err, bytes.TrimSpace(out))
	}
	return nil
}
