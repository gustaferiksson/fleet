//go:build !darwin

package approvals

import (
	"errors"
	"io"
)

func Help(int, io.Reader, io.Writer) error { return errors.New("approvals need macOS") }
