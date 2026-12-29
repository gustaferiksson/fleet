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
	console, err := os.Stat("/dev/console")
	if err != nil {
		return nil, err
	}
	uid := console.Sys().(*syscall.Stat_t).Uid
	if uid == 0 {
		return nil, nil
	}

	self, err := os.Executable()
	if err != nil {
		return nil, err
	}
	return exec.CommandContext(ctx, "/bin/launchctl", "asuser", strconv.Itoa(int(uid)), self, "approvals-helper", strconv.Itoa(int(uid))), nil
}
