//go:build !darwin

package apps

import "errors"

func Help(int) error { return errors.New("listing apps needs macOS") }
