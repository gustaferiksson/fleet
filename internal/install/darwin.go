package install

import (
	"context"
	"errors"
	"fmt"
	"hash/fnv"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/gustaferiksson/fleet/internal/agent"
)

const (
	darwinDir     = "/Library/Application Support/fleet"
	darwinLogDir  = "/Library/Logs/fleet"
	daemonDir     = "/Library/LaunchDaemons"
	agentLabel    = "dev.gustaf.fleet.agent"
	watchLabel    = "dev.gustaf.fleet.watch"
	updateLabel   = "dev.gustaf.fleet.update"
	darwinAPNsKey = darwinDir + "/apns.p8"
	DarwinBinary  = darwinDir + "/bin/fleet"
)

func plistPath(label string) string {
	return filepath.Join(daemonDir, label+".plist")
}

func writeDarwinFiles(opts Options) error {
	if err := writeConfig(filepath.Join(opts.Root, darwinDir, "config.json"), opts); err != nil {
		return err
	}

	hash := fnv.New32a()
	hash.Write([]byte(opts.Name))
	sum := hash.Sum32()
	data := unitData{Binary: DarwinBinary, LogDir: darwinLogDir, Hour: sum % 6, Minute: sum / 6 % 60}

	agentDaemon, watchDaemon, updateDaemon := data, data, data
	agentDaemon.Label, agentDaemon.Command = agentLabel, "agent"
	watchDaemon.Label, watchDaemon.Command = watchLabel, "watch"
	updateDaemon.Label = updateLabel

	if err := render(filepath.Join(opts.Root, plistPath(agentLabel)), "daemon.plist.tmpl", agentDaemon); err != nil {
		return err
	}
	if opts.Watch {
		if err := render(filepath.Join(opts.Root, plistPath(watchLabel)), "daemon.plist.tmpl", watchDaemon); err != nil {
			return err
		}
	}
	return render(filepath.Join(opts.Root, plistPath(updateLabel)), "update.plist.tmpl", updateDaemon)
}

func installDarwin(ctx context.Context, opts Options) error {
	name, err := os.Hostname()
	if err != nil {
		return err
	}
	addrs, err := tunnelAddrs()
	if err != nil {
		return err
	}
	opts.OS, opts.Root, opts.Name, opts.Addrs = "darwin", "/", strings.TrimSuffix(name, ".local"), addrs
	if err := WriteFiles(opts); err != nil {
		return err
	}

	if err := os.MkdirAll(darwinLogDir, 0o755); err != nil {
		return err
	}
	if err := installBinary(DarwinBinary); err != nil {
		return err
	}
	for _, path := range []string{Binary, Binary + ".prev"} {
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	if err := os.MkdirAll(filepath.Dir(Binary), 0o755); err != nil {
		return err
	}
	if err := os.Symlink(DarwinBinary, Binary); err != nil {
		return err
	}

	if err := load(ctx, agentLabel); err != nil {
		return err
	}
	if err := load(ctx, updateLabel); err != nil {
		return err
	}
	if !opts.Watch {
		return nil
	}

	config, err := agent.LoadConfig(filepath.Join(darwinDir, "config.json"))
	if err != nil {
		return err
	}
	if config.Watch.APNsKeyID == "" {
		return load(ctx, watchLabel)
	}
	if _, err := os.Stat(darwinAPNsKey); errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("%s is installed but needs the APNs key: copy it to %s (root, 0600) and run fleet install --watch again", watchLabel, darwinAPNsKey)
	}
	if err := errors.Join(os.Chown(darwinAPNsKey, 0, 0), os.Chmod(darwinAPNsKey, 0o600)); err != nil {
		return err
	}
	return load(ctx, watchLabel)
}

func uninstallDarwin(ctx context.Context) error {
	for _, label := range []string{agentLabel, watchLabel, updateLabel} {
		exec.CommandContext(ctx, "launchctl", "bootout", "system/"+label).Run()
	}
	return RemoveFiles("/", "darwin")
}

func restartDarwin(ctx context.Context) error {
	if err := run(ctx, "launchctl", "kickstart", "-k", "system/"+agentLabel); err != nil {
		return err
	}
	if !HasWatcher() {
		return nil
	}
	return run(ctx, "launchctl", "kickstart", "-k", "system/"+watchLabel)
}

// bootout returns before launchd has fully released the label, so the first bootstrap can fail with EIO.
func load(ctx context.Context, label string) error {
	exec.CommandContext(ctx, "launchctl", "bootout", "system/"+label).Run()

	var err error
	for range 5 {
		err = exec.CommandContext(ctx, "launchctl", "bootstrap", "system", plistPath(label)).Run()
		if err == nil {
			return nil
		}
		time.Sleep(time.Second)
	}
	return fmt.Errorf("launchctl bootstrap %s: %w", label, err)
}

func tunnelAddrs() ([]net.Addr, error) {
	interfaces, err := net.Interfaces()
	if err != nil {
		return nil, err
	}

	var out []net.Addr
	for _, iface := range interfaces {
		if !strings.HasPrefix(iface.Name, "utun") {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			return nil, err
		}
		out = append(out, addrs...)
	}
	return out, nil
}
