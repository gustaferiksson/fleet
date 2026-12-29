package install

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"strconv"

	"github.com/gustaferiksson/fleet/internal/agent"
)

const polkitd = "/usr/lib/polkit-1/polkitd"

func Install(ctx context.Context, opts Options) error {
	if os.Geteuid() != 0 {
		return errors.New("fleet install must run as root")
	}
	if runtime.GOOS == "darwin" {
		return installDarwin(ctx, opts)
	}
	if opts.Approvals {
		return errors.New("--approvals needs macOS")
	}

	if err := ensurePolkit(ctx); err != nil {
		return err
	}

	name, err := os.Hostname()
	if err != nil {
		return err
	}
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return err
	}
	opts.OS, opts.Root, opts.Name, opts.Addrs = "linux", "/", name, addrs
	if err := WriteFiles(opts); err != nil {
		return err
	}

	if err := ensureUser(ctx); err != nil {
		return err
	}
	if opts.Watch {
		if err := ensureWatchUser(ctx); err != nil {
			return err
		}
		if err := migrateWatchState(ctx); err != nil {
			return err
		}
	}
	if err := installBinary(Binary); err != nil {
		return err
	}

	if err := run(ctx, "systemctl", "daemon-reload"); err != nil {
		return err
	}
	if err := run(ctx, "systemctl", "enable", unit); err != nil {
		return err
	}
	if err := run(ctx, "systemctl", "restart", unit); err != nil {
		return err
	}
	if err := run(ctx, "systemctl", "enable", "--now", updateTimer); err != nil {
		return err
	}
	if !opts.Watch {
		return nil
	}

	if err := run(ctx, "systemctl", "enable", watchUnit); err != nil {
		return err
	}
	config, err := agent.LoadConfig(configPath)
	if err != nil {
		return err
	}
	if config.Watch.APNsKeyID == "" {
		return run(ctx, "systemctl", "restart", watchUnit)
	}
	if _, err := os.Stat(apnsKeyPath); errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("%s is installed but needs the APNs key: copy it to %s (root, 0600) and run fleet install --watch again", watchUnit, apnsKeyPath)
	}
	if err := errors.Join(os.Chown(apnsKeyPath, 0, 0), os.Chmod(apnsKeyPath, 0o600)); err != nil {
		return err
	}
	return run(ctx, "systemctl", "restart", watchUnit)
}

func Uninstall(ctx context.Context) error {
	if os.Geteuid() != 0 {
		return errors.New("fleet uninstall must run as root")
	}
	if runtime.GOOS == "darwin" {
		return uninstallDarwin(ctx)
	}

	for _, name := range []string{unit, watchUnit, updateTimer} {
		if _, err := os.Stat("/etc/systemd/system/" + name); err != nil {
			continue
		}
		if err := run(ctx, "systemctl", "disable", "--now", name); err != nil {
			return err
		}
	}

	if err := RemoveFiles("/", "linux"); err != nil {
		return err
	}
	if err := run(ctx, "systemctl", "daemon-reload"); err != nil {
		return err
	}

	for _, name := range []string{fleetUser, watchUser} {
		_, err := user.Lookup(name)
		if errors.As(err, new(user.UnknownUserError)) {
			continue
		}
		if err != nil {
			return err
		}
		if err := run(ctx, "userdel", name); err != nil {
			return err
		}
	}
	return nil
}

func HasWatcher() bool {
	path := watchUnitPath
	if runtime.GOOS == "darwin" {
		path = plistPath(watchLabel)
	}
	_, err := os.Stat(path)
	return err == nil
}

func Restart(ctx context.Context) error {
	if runtime.GOOS == "darwin" {
		return restartDarwin(ctx)
	}
	if HasWatcher() {
		return run(ctx, "systemctl", "restart", unit, watchUnit)
	}
	return run(ctx, "systemctl", "restart", unit)
}

func ensurePolkit(ctx context.Context) error {
	if _, err := os.Stat(polkitd); err == nil {
		return nil
	}
	if _, err := exec.LookPath("apt-get"); err != nil {
		return errors.New("polkit is missing and there is no apt-get to install it; install polkit first")
	}
	return run(ctx, "apt-get", "install", "-y", "polkitd")
}

func ensureUser(ctx context.Context) error {
	_, err := user.Lookup(fleetUser)
	if errors.As(err, new(user.UnknownUserError)) {
		return run(ctx, "useradd", "--system", "--home-dir", stateDir, "--no-create-home", "--shell", "/usr/sbin/nologin", "--groups", journalGroup, fleetUser)
	}
	if err != nil {
		return err
	}
	return run(ctx, "usermod", "--append", "--groups", journalGroup, fleetUser)
}

func ensureWatchUser(ctx context.Context) error {
	_, err := user.Lookup(watchUser)
	if !errors.As(err, new(user.UnknownUserError)) {
		return err
	}
	return run(ctx, "useradd", "--system", "--home-dir", watchStateDir, "--no-create-home", "--shell", "/usr/sbin/nologin", watchUser)
}

// Watchers installed before the fleet-watch user kept their files in the agent's state directory.
func migrateWatchState(ctx context.Context) error {
	watcher, err := user.Lookup(watchUser)
	if err != nil {
		return err
	}
	uid, uidErr := strconv.Atoi(watcher.Uid)
	gid, gidErr := strconv.Atoi(watcher.Gid)
	if err := errors.Join(uidErr, gidErr); err != nil {
		return err
	}

	exec.CommandContext(ctx, "systemctl", "stop", watchUnit).Run()
	return MoveWatchState("/", uid, gid)
}

func installBinary(path string) error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}

	self, err := os.Stat(exe)
	if err != nil {
		return err
	}
	if current, err := os.Stat(path); err == nil && os.SameFile(self, current) {
		return nil
	}

	src, err := os.Open(exe)
	if err != nil {
		return err
	}
	defer src.Close()

	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	dst, err := os.OpenFile(path+".new", os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o755)
	if err != nil {
		return err
	}
	if _, err := io.Copy(dst, src); err != nil {
		dst.Close()
		return err
	}
	if err := dst.Close(); err != nil {
		return err
	}
	return os.Rename(path+".new", path)
}

func run(ctx context.Context, name string, args ...string) error {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%s: %w", name, err)
	}
	return nil
}
