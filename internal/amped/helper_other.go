//go:build !darwin

package amped

import "errors"

func Help(int, []string) error { return errors.New("Amped needs macOS") }
