package amped

import "github.com/gustaferiksson/fleet/internal/desktop"

func Help(uid int, command []string) error {
	if err := desktop.BecomeUser(uid); err != nil {
		return err
	}
	return desktop.Exec(tool, append([]string{tool}, command...)...)
}
