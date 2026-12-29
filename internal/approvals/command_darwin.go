package approvals

import (
	"context"
	"os"
	"os/exec"
	"strconv"
	"syscall"
)

// The helper is started by the root agent instead of by launchd, so no other program can pose as it and ask for a password.
func helperCommand(ctx context.Context) (*exec.Cmd, error) {
	uid, err := consoleUser()
	if uid == 0 || err != nil {
		return nil, err
	}

	self, err := os.Executable()
	if err != nil {
		return nil, err
	}
	return exec.CommandContext(ctx, "/bin/launchctl", "asuser", strconv.Itoa(uid), self, "approvals-helper", strconv.Itoa(uid)), nil
}

func consoleUser() (int, error) {
	console, err := os.Stat("/dev/console")
	if err != nil {
		return 0, err
	}
	return int(console.Sys().(*syscall.Stat_t).Uid), nil
}
