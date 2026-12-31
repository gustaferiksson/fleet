//go:build !darwin

package clipboard

import "errors"

func Help(int, bool) error { return errors.New("the clipboard needs macOS") }
