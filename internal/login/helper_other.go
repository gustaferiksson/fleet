//go:build !darwin

package login

import "errors"

func Help(string) error { return errors.New("logging in needs macOS") }
