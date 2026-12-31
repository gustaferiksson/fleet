package desktop

import (
	"bytes"
	"context"
	"errors"
	"os/exec"
	"strings"
	"time"
)

var ErrLoggedOut = errors.New("nobody is logged in to this Mac")

func Ask(ctx context.Context, limit time.Duration, name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, limit)
	defer cancel()

	cmd, err := Helper(ctx, name, args...)
	if err != nil {
		return nil, err
	}

	cmd.WaitDelay = time.Second
	out, err := cmd.Output()
	if err != nil && ctx.Err() != nil {
		return nil, errors.New("this Mac did not answer in time")
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) && len(exit.Stderr) > 0 {
		return nil, errors.New(strings.TrimPrefix(string(bytes.TrimSpace(exit.Stderr)), "fleet: "))
	}
	return out, err
}
