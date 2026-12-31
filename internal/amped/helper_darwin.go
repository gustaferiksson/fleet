package amped

import (
	"os"
	"syscall"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

func Help(uid int, command []string) error {
	if err := desktop.BecomeUser(uid); err != nil {
		return err
	}
	return syscall.Exec(tool, append([]string{tool}, command...), os.Environ())
}
