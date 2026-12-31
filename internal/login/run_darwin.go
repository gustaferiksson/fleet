package login

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strconv"
	"sync"
	"time"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

const (
	label = "dev.gustaf.fleet.login"
	job   = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>` + label + `</string>
<key>ProgramArguments</key><array><string>%s</string><string>login-helper</string><string>%s</string></array>
<key>LimitLoadToSessionType</key><string>LoginWindow</string>
<key>RunAtLoad</key><true/>
</dict></plist>
`
)

var attempt sync.Mutex

func Run(ctx context.Context, username, password string) error {
	attempt.Lock()
	defer attempt.Unlock()

	account, err := user.Lookup(username)
	if err != nil {
		return fmt.Errorf("this Mac has no account named %s", username)
	}
	console, err := desktop.ConsoleUser()
	if err != nil {
		return err
	}
	if console != 0 {
		return errors.New("somebody is logged in to this Mac already")
	}

	// Only root can open the directory, so no other program can pose as the helper.
	dir, err := os.MkdirTemp("", "fleet-login")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)

	socket, err := net.ListenUnix("unix", &net.UnixAddr{Name: filepath.Join(dir, "socket"), Net: "unix"})
	if err != nil {
		return err
	}
	defer socket.Close()

	before := time.Now().Add(windowTimeout)
	if err := startHelper(ctx, dir, before); err != nil {
		return err
	}
	socket.SetDeadline(before)
	helper, err := socket.Accept()
	if err != nil {
		return fmt.Errorf("the login helper did not start: %w", err)
	}
	defer helper.Close()

	helper.SetDeadline(before.Add(answerTimeout))
	if err := json.NewEncoder(helper).Encode(request{Name: account.Name, Password: password, Before: before}); err != nil {
		return err
	}

	// macOS ends the helper when the login window closes, so no answer can mean that it worked.
	var refusal string
	json.NewDecoder(helper).Decode(&refusal)
	if refusal == ErrRejected.Error() {
		return ErrRejected
	}
	if refusal != "" {
		return errors.New(refusal)
	}

	for range 20 {
		console, err := desktop.ConsoleUser()
		if err == nil && strconv.Itoa(console) == account.Uid {
			return nil
		}
		time.Sleep(500 * time.Millisecond)
	}
	return errors.New("the password was filled in, but nobody was logged in")
}

func startHelper(ctx context.Context, dir string, before time.Time) error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	plist := filepath.Join(dir, label+".plist")
	if err := os.WriteFile(plist, fmt.Appendf(nil, job, self, filepath.Join(dir, "socket")), 0o600); err != nil {
		return err
	}

	// A job from an earlier attempt stays loaded for as long as the login window is open.
	exec.CommandContext(ctx, "/bin/launchctl", "bootout", "loginwindow/"+label).Run()
	for {
		out, err := exec.CommandContext(ctx, "/bin/launchctl", "bootstrap", "loginwindow", plist).CombinedOutput()
		if err == nil {
			return nil
		}
		if ctx.Err() != nil || time.Now().After(before) {
			return fmt.Errorf("this Mac shows no login window: %s", out)
		}
		time.Sleep(time.Second)
	}
}
