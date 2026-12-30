package desktop

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"os/user"
	"strconv"
	"syscall"
)

// The helper is started by the root agent instead of by launchd, so no other program can pose as it and ask for a password.
func Helper(ctx context.Context, name string, args ...string) (*exec.Cmd, error) {
	uid, err := ConsoleUser()
	if err != nil {
		return nil, err
	}
	if uid == 0 {
		return nil, ErrLoggedOut
	}

	self, err := os.Executable()
	if err != nil {
		return nil, err
	}
	return exec.CommandContext(ctx, "/bin/launchctl", append([]string{"asuser", strconv.Itoa(uid), self, name, strconv.Itoa(uid)}, args...)...), nil
}

func ConsoleUser() (int, error) {
	console, err := os.Stat("/dev/console")
	if err != nil {
		return 0, err
	}
	return int(console.Sys().(*syscall.Stat_t).Uid), nil
}

func BecomeUser(uid int) error {
	// Anything else could start this binary to use its Accessibility grant.
	if os.Getuid() != 0 {
		return errors.New("only the agent can start a helper")
	}

	account, err := user.LookupId(strconv.Itoa(uid))
	if err != nil {
		return err
	}
	gid, err := strconv.Atoi(account.Gid)
	if err != nil {
		return err
	}
	return errors.Join(os.Setenv("HOME", account.HomeDir), syscall.Setgroups([]int{gid}), syscall.Setgid(gid), syscall.Setuid(uid))
}
