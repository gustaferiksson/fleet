//go:build !darwin

package desktop

import (
	"context"
	"errors"
	"os/exec"
)

func Helper(context.Context, string, ...string) (*exec.Cmd, error) {
	return nil, errors.New("this needs macOS")
}
