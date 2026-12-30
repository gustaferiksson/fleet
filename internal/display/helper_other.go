//go:build !darwin

package display

import "errors"

func Help(int, string, string) error { return errors.New("changing the display needs macOS") }
