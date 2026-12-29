//go:build !darwin

package approvals

import (
	"context"
	"errors"
	"io"
	"os/exec"
)

var errUnsupported = errors.New("approvals need macOS")

func helperCommand(context.Context) (*exec.Cmd, error) { return nil, errUnsupported }

func Help(int, io.Reader, io.Writer) error { return errUnsupported }
