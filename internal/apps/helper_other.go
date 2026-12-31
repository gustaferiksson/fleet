//go:build !darwin

package apps

import "errors"

func Help(int, string, string) error { return errors.New("apps need macOS") }
