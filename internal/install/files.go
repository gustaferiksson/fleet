package install

import (
	"bytes"
	"embed"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"text/template"

	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/watch"
)

const (
	fleetUser      = "fleet"
	watchUser      = "fleet-watch"
	Binary         = "/usr/local/bin/fleet"
	unit           = "fleet-agent.service"
	unitPath       = "/etc/systemd/system/" + unit
	watchUnit      = "fleet-watch.service"
	watchUnitPath  = "/etc/systemd/system/" + watchUnit
	updateTimer    = "fleet-update.timer"
	updateUnits    = "/etc/systemd/system/fleet-update"
	rulePath       = "/etc/polkit-1/rules.d/50-fleet.rules"
	configPath     = "/etc/fleet/config.json"
	apnsKeyPath    = "/etc/fleet/apns.p8"
	stateDir       = "/var/lib/fleet"
	watchStateDir  = "/var/lib/fleet-watch"
	updateStateDir = "/var/lib/fleet-update"
	journalGroup   = "systemd-journal"
	defaultPort    = 7443
	watchPort      = 7444
)

var watchStateFiles = []string{"watch.json", "watch-key.pem", "watch-tls-key.pem"}

//go:embed *.tmpl
var templates embed.FS

var overlay = netip.MustParsePrefix("100.64.0.0/10")

type Options struct {
	OS        string
	Root      string
	Listen    string
	Name      string
	Addrs     []net.Addr
	Watch     bool
	APNsKeyID string
	Approvals bool
}

type unitData struct {
	User    string
	Binary  string
	APNsKey string
	Push    bool
	Label   string
	Command string
	LogDir  string
	Hour    uint32
	Minute  uint32
}

var (
	linuxData = unitData{User: fleetUser, Binary: Binary, APNsKey: apnsKeyPath}
	ruleData  = struct {
		User                                             string
		ProtectedNames, ProtectedPrefixes, ProtectedVPNs []string
	}{fleetUser, agent.ProtectedNames, agent.ProtectedPrefixes, agent.ProtectedVPNs}
)

func WriteFiles(opts Options) error {
	if opts.OS == "darwin" {
		return writeDarwinFiles(opts)
	}

	if err := ensureJournalGroup(opts.Root); err != nil {
		return err
	}
	if err := writeConfig(filepath.Join(opts.Root, configPath), opts); err != nil {
		return err
	}
	if err := render(filepath.Join(opts.Root, unitPath), "fleet-agent.service.tmpl", linuxData); err != nil {
		return err
	}
	if opts.Watch {
		config, err := agent.LoadConfig(filepath.Join(opts.Root, configPath))
		if err != nil {
			return err
		}
		watchData := unitData{User: watchUser, Binary: Binary, APNsKey: apnsKeyPath, Push: config.Watch.APNsKeyID != ""}
		if err := render(filepath.Join(opts.Root, watchUnitPath), "fleet-watch.service.tmpl", watchData); err != nil {
			return err
		}
	}
	if err := render(filepath.Join(opts.Root, updateUnits+".service"), "fleet-update.service.tmpl", linuxData); err != nil {
		return err
	}
	if err := render(filepath.Join(opts.Root, updateUnits+".timer"), "fleet-update.timer.tmpl", linuxData); err != nil {
		return err
	}
	return render(filepath.Join(opts.Root, rulePath), "50-fleet.rules.tmpl", ruleData)
}

func RemoveFiles(root, goos string) error {
	paths := []string{unitPath, watchUnitPath, updateUnits + ".service", updateUnits + ".timer", rulePath, filepath.Dir(configPath), stateDir, watchStateDir, updateStateDir, Binary, Binary + ".prev"}
	if goos == "darwin" {
		paths = []string{plistPath(agentLabel), plistPath(watchLabel), plistPath(updateLabel), darwinDir, darwinLogDir, Binary, Binary + ".prev"}
	}

	for _, path := range paths {
		if err := os.RemoveAll(filepath.Join(root, path)); err != nil {
			return err
		}
	}
	return nil
}

func MoveWatchState(root string, uid, gid int) error {
	to := filepath.Join(root, watchStateDir)
	if err := os.MkdirAll(to, 0o700); err != nil {
		return err
	}
	if err := errors.Join(os.Lchown(to, uid, gid), os.Chmod(to, 0o700)); err != nil {
		return err
	}

	for _, name := range watchStateFiles {
		dest := filepath.Join(to, name)
		if _, err := os.Lstat(dest); err == nil {
			continue
		}

		err := os.Rename(filepath.Join(root, stateDir, name), dest)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}

		info, err := os.Lstat(dest)
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() || info.Sys().(*syscall.Stat_t).Nlink != 1 {
			return fmt.Errorf("%s was a link, not a plain file; check it and move it by hand", dest)
		}
		if err := os.Lchown(dest, uid, gid); err != nil {
			return err
		}
	}
	return nil
}

func DetectListen(addrs []net.Addr) (string, error) {
	var found []netip.Addr
	for _, a := range addrs {
		prefix, err := netip.ParsePrefix(a.String())
		if err == nil && overlay.Contains(prefix.Addr()) {
			found = append(found, prefix.Addr())
		}
	}

	if len(found) == 0 {
		return "", fmt.Errorf("no address in %s; pass --listen <addr:port>", overlay)
	}
	if len(found) > 1 {
		return "", fmt.Errorf("several addresses in %s (%v); pass --listen <addr:port>", overlay, found)
	}
	return netip.AddrPortFrom(found[0], defaultPort).String(), nil
}

func writeConfig(path string, opts Options) error {
	if opts.Listen != "" {
		addr, err := netip.ParseAddrPort(opts.Listen)
		if err != nil || addr.Addr().IsUnspecified() {
			return fmt.Errorf("--listen %q: want a specific overlay address and port, like 100.64.0.1:7443", opts.Listen)
		}
	}

	existing, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return writeNewConfig(path, opts)
	}
	if err != nil {
		return err
	}
	return updateConfig(path, existing, opts)
}

func writeNewConfig(path string, opts Options) error {
	listen := opts.Listen
	if listen == "" {
		detected, err := DetectListen(opts.Addrs)
		if err != nil {
			return err
		}
		listen = detected
	}

	config := agent.Config{Name: opts.Name, Listen: listen, Include: []string{}, Exclude: []string{}, Approvals: opts.Approvals}
	if opts.Watch {
		config.Watch = &watch.Config{Listen: watchListen(listen), APNsKeyID: opts.APNsKeyID}
	}

	data, err := json.MarshalIndent(config, "", "  ")
	if err != nil {
		return err
	}
	return writeFile(path, append(data, '\n'))
}

func updateConfig(path string, existing []byte, opts Options) error {
	if opts.Listen == "" && !opts.Watch && !opts.Approvals {
		return nil
	}

	var current agent.Config
	var raw map[string]json.RawMessage
	if err := errors.Join(json.Unmarshal(existing, &current), json.Unmarshal(existing, &raw)); err != nil {
		return fmt.Errorf("%s: %w", path, err)
	}

	if opts.Listen != "" {
		current.Listen = opts.Listen
		raw["listen"], _ = json.Marshal(opts.Listen)
	}
	if opts.Approvals {
		raw["approvals"] = json.RawMessage("true")
	}
	if opts.Watch {
		section, err := watchSection(raw["watch"], current, opts.APNsKeyID)
		if err != nil {
			return fmt.Errorf("%s: %w", path, err)
		}
		raw["watch"] = section
	}

	data, err := json.MarshalIndent(raw, "", "  ")
	if err != nil {
		return err
	}
	return writeFile(path, append(data, '\n'))
}

func watchSection(raw json.RawMessage, current agent.Config, apnsKeyID string) (json.RawMessage, error) {
	section := map[string]json.RawMessage{}
	if current.Watch != nil {
		if err := json.Unmarshal(raw, &section); err != nil {
			return nil, fmt.Errorf("watch: %w", err)
		}
	}

	if current.Watch == nil || current.Watch.Listen == "" {
		if _, err := netip.ParseAddrPort(current.Listen); err != nil {
			return nil, fmt.Errorf("listen %q: %w", current.Listen, err)
		}
		section["listen"], _ = json.Marshal(watchListen(current.Listen))
	}
	if apnsKeyID != "" {
		section["apnsKeyId"], _ = json.Marshal(apnsKeyID)
	}
	return json.Marshal(section)
}

func watchListen(agentListen string) string {
	return netip.AddrPortFrom(netip.MustParseAddrPort(agentListen).Addr(), watchPort).String()
}

func render(path, name string, data any) error {
	tmpl, err := template.New(name).Funcs(template.FuncMap{"json": func(v any) (string, error) {
		data, err := json.Marshal(v)
		return string(data), err
	}}).ParseFS(templates, name)
	if err != nil {
		return err
	}

	var out bytes.Buffer
	if err := tmpl.Execute(&out, data); err != nil {
		return err
	}
	return writeFile(path, out.Bytes())
}

func writeFile(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	if err := os.WriteFile(path+".tmp", data, 0o644); err != nil {
		return err
	}
	return os.Rename(path+".tmp", path)
}

// Fedora CoreOS keeps systemd-journal in /usr/lib/group, where useradd and usermod cannot see it.
func ensureJournalGroup(root string) error {
	etcPath := filepath.Join(root, "etc/group")
	etc, err := os.ReadFile(etcPath)
	if err != nil {
		return err
	}
	if groupLine(etc, journalGroup) != "" {
		return nil
	}

	lib, err := os.ReadFile(filepath.Join(root, "usr/lib/group"))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	line := groupLine(lib, journalGroup)
	if line == "" {
		return fmt.Errorf("no %s group in /etc/group or /usr/lib/group", journalGroup)
	}

	if len(etc) > 0 && !bytes.HasSuffix(etc, []byte("\n")) {
		line = "\n" + line
	}
	f, err := os.OpenFile(etcPath, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		return err
	}
	if _, err := f.WriteString(line + "\n"); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

func groupLine(data []byte, name string) string {
	for line := range strings.Lines(string(data)) {
		if strings.HasPrefix(line, name+":") {
			return strings.TrimRight(line, "\n")
		}
	}
	return ""
}
