package install_test

import (
	"encoding/json"
	"encoding/xml"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/gustaferiksson/fleet/internal/install"
)

func coreOSRoot(t *testing.T) string {
	root := t.TempDir()
	os.MkdirAll(filepath.Join(root, "etc"), 0o755)
	os.MkdirAll(filepath.Join(root, "usr/lib"), 0o755)
	os.WriteFile(filepath.Join(root, "etc/group"), []byte("root:x:0:\ncore:x:1000:"), 0o644)
	os.WriteFile(filepath.Join(root, "usr/lib/group"), []byte("wheel:x:10:\nsystemd-journal:x:190:\n"), 0o644)
	return root
}

func read(t *testing.T, root, path string) string {
	data, err := os.ReadFile(filepath.Join(root, path))
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func addrs(cidrs ...string) []net.Addr {
	var out []net.Addr
	for _, c := range cidrs {
		ip, network, _ := net.ParseCIDR(c)
		out = append(out, &net.IPNet{IP: ip, Mask: network.Mask})
	}
	return out
}

func TestWriteFilesIsIdempotent(t *testing.T) {
	root := coreOSRoot(t)
	opts := install.Options{Root: root, Name: "atlas", Addrs: addrs("127.0.0.1/8", "192.168.1.10/24", "100.101.102.103/32", "fd7a:115c:a1e0::1/128")}

	for range 2 {
		if err := install.WriteFiles(opts); err != nil {
			t.Fatal(err)
		}
	}

	if got := read(t, root, "etc/group"); got != "root:x:0:\ncore:x:1000:\nsystemd-journal:x:190:\n" {
		t.Fatalf("/etc/group:\n%s", got)
	}

	var config map[string]any
	json.Unmarshal([]byte(read(t, root, "etc/fleet/config.json")), &config)
	if config["name"] != "atlas" || config["listen"] != "100.101.102.103:7443" {
		t.Fatalf("config %v", config)
	}

	unit := read(t, root, "etc/systemd/system/fleet-agent.service")
	for _, line := range []string{"User=fleet", "ExecStart=/usr/local/bin/fleet agent", "Restart=always", "RestartSec=5", "After=network-online.target", "RuntimeDirectory=fleet", "StateDirectory=fleet", "ProtectProc=default", "CapabilityBoundingSet=CAP_KILL", "AmbientCapabilities=CAP_KILL", "WantedBy=multi-user.target"} {
		if !strings.Contains(unit, line+"\n") {
			t.Errorf("unit lacks %s", line)
		}
	}

	updateUnit := read(t, root, "etc/systemd/system/fleet-update.service")
	for _, line := range []string{"Type=oneshot", "ExecStart=/usr/local/bin/fleet update", "After=network-online.target"} {
		if !strings.Contains(updateUnit, line+"\n") {
			t.Errorf("update unit lacks %s", line)
		}
	}
	timer := read(t, root, "etc/systemd/system/fleet-update.timer")
	for _, line := range []string{"OnCalendar=daily", "RandomizedDelaySec=6h", "Persistent=true", "WantedBy=timers.target"} {
		if !strings.Contains(timer, line+"\n") {
			t.Errorf("timer lacks %s", line)
		}
	}

	rule := read(t, root, "etc/polkit-1/rules.d/50-fleet.rules")
	for _, part := range []string{`subject.user !== "fleet"`, `action.lookup("verb") === "restart"`, `restartable(action.lookup("unit"))`, `"dbus-broker"`, `"systemd-"`, `"debug-shell"`, `/^[^@]+\.service$/`, `"tailscale"`, `"fleet-"`, "org.freedesktop.login1.reboot\"", "reboot-multiple-sessions", "reboot-ignore-inhibit"} {
		if !strings.Contains(rule, part) {
			t.Errorf("rule lacks %s", part)
		}
	}
}

func TestWriteFilesKeepsExistingConfig(t *testing.T) {
	root := coreOSRoot(t)
	os.MkdirAll(filepath.Join(root, "etc/fleet"), 0o755)
	existing := `{"name":"atlas","listen":"100.64.0.1:7443","exclude":["noisy.service"],"watch":{"listen":"100.64.0.1:7444"}}`
	os.WriteFile(filepath.Join(root, "etc/fleet/config.json"), []byte(existing), 0o644)

	if err := install.WriteFiles(install.Options{Root: root, Addrs: addrs("100.70.0.9/32")}); err != nil {
		t.Fatal(err)
	}
	if got := read(t, root, "etc/fleet/config.json"); got != existing {
		t.Fatalf("config rewritten without --listen:\n%s", got)
	}

	if err := install.WriteFiles(install.Options{Root: root, Listen: "100.70.0.9:7443"}); err != nil {
		t.Fatal(err)
	}
	var config struct {
		Listen  string
		Exclude []string
		Watch   struct{ Listen string }
	}
	json.Unmarshal([]byte(read(t, root, "etc/fleet/config.json")), &config)
	if config.Listen != "100.70.0.9:7443" || len(config.Exclude) != 1 || config.Watch.Listen != "100.64.0.1:7444" {
		t.Fatalf("config %+v", config)
	}
}

func TestWriteFilesWithWatch(t *testing.T) {
	root := coreOSRoot(t)
	opts := install.Options{Root: root, Name: "atlas", Addrs: addrs("100.101.102.103/32"), Watch: true}

	if err := install.WriteFiles(opts); err != nil {
		t.Fatalf("first --watch without an APNs key id: %v", err)
	}
	if unit := read(t, root, "etc/systemd/system/fleet-watch.service"); strings.Contains(unit, "apns.p8") {
		t.Fatalf("watch unit without a key id needs the key file:\n%s", unit)
	}

	opts.APNsKeyID = "ABC123DEFG"
	if err := install.WriteFiles(opts); err != nil {
		t.Fatal(err)
	}
	opts.APNsKeyID = ""
	if err := install.WriteFiles(opts); err != nil {
		t.Fatalf("rerun without the key id: %v", err)
	}

	var config struct {
		Listen string
		Watch  struct{ Listen, APNsKeyID string }
	}
	json.Unmarshal([]byte(read(t, root, "etc/fleet/config.json")), &config)
	if config.Listen != "100.101.102.103:7443" || config.Watch.Listen != "100.101.102.103:7444" || config.Watch.APNsKeyID != "ABC123DEFG" {
		t.Fatalf("config %+v", config)
	}

	unit := read(t, root, "etc/systemd/system/fleet-watch.service")
	for _, line := range []string{"User=fleet-watch", "ExecStart=/usr/local/bin/fleet watch", "LoadCredential=apns.p8:/etc/fleet/apns.p8", "AssertPathExists=/etc/fleet/apns.p8", "RuntimeDirectory=fleet-watch", "StateDirectory=fleet-watch", "StateDirectoryMode=0700", "UMask=0077", "ProtectSystem=strict", "ProtectProc=invisible", "CapabilityBoundingSet=", "WantedBy=multi-user.target"} {
		if !strings.Contains(unit, line+"\n") {
			t.Errorf("watch unit lacks %s", line)
		}
	}
}

func TestWatchAddedToExistingConfig(t *testing.T) {
	root := coreOSRoot(t)
	os.MkdirAll(filepath.Join(root, "etc/fleet"), 0o755)
	os.WriteFile(filepath.Join(root, "etc/fleet/config.json"), []byte(`{"name":"atlas","listen":"100.64.0.1:7443","exclude":["noisy.service"]}`), 0o644)

	if err := install.WriteFiles(install.Options{Root: root, Watch: true}); err != nil {
		t.Fatalf("--watch without an APNs key id: %v", err)
	}
	if err := install.WriteFiles(install.Options{Root: root, Watch: true, APNsKeyID: "ABC123DEFG"}); err != nil {
		t.Fatal(err)
	}

	var config struct {
		Exclude []string
		Watch   struct{ Listen, APNsKeyID string }
	}
	json.Unmarshal([]byte(read(t, root, "etc/fleet/config.json")), &config)
	if len(config.Exclude) != 1 || config.Watch.Listen != "100.64.0.1:7444" || config.Watch.APNsKeyID != "ABC123DEFG" {
		t.Fatalf("config %+v", config)
	}
}

func TestWriteFilesRejects(t *testing.T) {
	tests := []struct {
		name string
		opts install.Options
	}{
		{"no overlay address", install.Options{Addrs: addrs("192.168.1.10/24")}},
		{"two overlay addresses", install.Options{Addrs: addrs("100.64.0.1/32", "100.100.0.2/32")}},
		{"wildcard listen", install.Options{Listen: "0.0.0.0:7443"}},
		{"listen without port", install.Options{Listen: "100.64.0.1"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			root := coreOSRoot(t)
			tt.opts.Root = root
			if err := install.WriteFiles(tt.opts); err == nil {
				t.Fatal("accepted")
			}
			if _, err := os.Stat(filepath.Join(root, "etc/fleet/config.json")); err == nil {
				t.Fatal("wrote a config")
			}
		})
	}
}

func TestRemoveFiles(t *testing.T) {
	root := coreOSRoot(t)
	if err := install.WriteFiles(install.Options{Root: root, Listen: "100.64.0.1:7443", Watch: true, APNsKeyID: "ABC123DEFG"}); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{"var/lib/fleet", "var/lib/fleet-watch", "var/lib/fleet-update"} {
		os.MkdirAll(filepath.Join(root, dir), 0o700)
	}

	if err := install.RemoveFiles(root, "linux"); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"etc/systemd/system/fleet-agent.service", "etc/systemd/system/fleet-watch.service", "etc/systemd/system/fleet-update.service", "etc/systemd/system/fleet-update.timer", "etc/polkit-1/rules.d/50-fleet.rules", "etc/fleet", "var/lib/fleet", "var/lib/fleet-watch", "var/lib/fleet-update"} {
		if _, err := os.Stat(filepath.Join(root, path)); err == nil {
			t.Errorf("%s still exists", path)
		}
	}
}

func wellFormed(t *testing.T, path, data string) {
	decoder := xml.NewDecoder(strings.NewReader(data))
	for {
		_, err := decoder.Token()
		if err == io.EOF {
			return
		}
		if err != nil {
			t.Fatalf("%s: %v", path, err)
		}
	}
}

func TestWriteDarwinFiles(t *testing.T) {
	root := t.TempDir()
	opts := install.Options{OS: "darwin", Root: root, Name: "mac-mini", Addrs: addrs("100.88.1.2/32"), Watch: true, APNsKeyID: "ABC123DEFG"}
	if err := install.WriteFiles(opts); err != nil {
		t.Fatal(err)
	}

	var config struct {
		Name, Listen string
		Watch        struct{ Listen, APNsKeyID string }
	}
	json.Unmarshal([]byte(read(t, root, "Library/Application Support/fleet/config.json")), &config)
	if config.Name != "mac-mini" || config.Listen != "100.88.1.2:7443" || config.Watch.Listen != "100.88.1.2:7444" || config.Watch.APNsKeyID != "ABC123DEFG" {
		t.Fatalf("config %+v", config)
	}

	for label, command := range map[string]string{"dev.gustaf.fleet.agent": "agent", "dev.gustaf.fleet.watch": "watch"} {
		path := "Library/LaunchDaemons/" + label + ".plist"
		plist := read(t, root, path)
		wellFormed(t, path, plist)
		for _, part := range []string{"<string>" + label + "</string>", "<string>/Library/Application Support/fleet/bin/fleet</string>\n\t\t<string>" + command + "</string>", "<key>KeepAlive</key>\n\t<true/>", "<key>RunAtLoad</key>\n\t<true/>", "/Library/Logs/fleet/" + command + ".log"} {
			if !strings.Contains(plist, part) {
				t.Errorf("%s lacks %s", label, part)
			}
		}
		if strings.Contains(plist, "UserName") {
			t.Errorf("%s does not run as root", label)
		}
	}

	path := "Library/LaunchDaemons/dev.gustaf.fleet.update.plist"
	update := read(t, root, path)
	wellFormed(t, path, update)
	if !strings.Contains(update, "<string>/Library/Application Support/fleet/bin/fleet</string>\n\t\t<string>update</string>") || !strings.Contains(update, "<key>StartCalendarInterval</key>") || strings.Contains(update, "KeepAlive") {
		t.Errorf("update plist:\n%s", update)
	}

	other := t.TempDir()
	opts.Root, opts.Name = other, "another-host"
	if err := install.WriteFiles(opts); err != nil {
		t.Fatal(err)
	}
	if read(t, other, path) == update {
		t.Error("two host names got the same update time")
	}
	opts.Root, opts.Name = t.TempDir(), "mac-mini"
	if err := install.WriteFiles(opts); err != nil {
		t.Fatal(err)
	}
	if read(t, opts.Root, path) != update {
		t.Error("the update time is not stable for a host name")
	}

	os.MkdirAll(filepath.Join(root, "Library/Logs/fleet"), 0o755)
	if err := install.RemoveFiles(root, "darwin"); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"Library/LaunchDaemons/dev.gustaf.fleet.agent.plist", "Library/LaunchDaemons/dev.gustaf.fleet.watch.plist", path, "Library/Application Support/fleet", "Library/Logs/fleet"} {
		if _, err := os.Stat(filepath.Join(root, path)); err == nil {
			t.Errorf("%s still exists", path)
		}
	}
}

func TestDarwinWatchWithoutWatchPlist(t *testing.T) {
	root := t.TempDir()
	if err := install.WriteFiles(install.Options{OS: "darwin", Root: root, Name: "mac-mini", Listen: "100.88.1.2:7443"}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(root, "Library/LaunchDaemons/dev.gustaf.fleet.watch.plist")); err == nil {
		t.Error("watch plist written without --watch")
	}
	if _, err := os.Stat(filepath.Join(root, "Library/LaunchDaemons/dev.gustaf.fleet.update.plist")); err != nil {
		t.Error("update plist missing")
	}
}

func TestMoveWatchState(t *testing.T) {
	root := t.TempDir()
	agentState := filepath.Join(root, "var/lib/fleet")
	os.MkdirAll(agentState, 0o700)
	for _, name := range []string{"watch.json", "watch-key.pem", "keyset.json", "tls-key.pem"} {
		os.WriteFile(filepath.Join(agentState, name), []byte(name), 0o600)
	}

	for range 2 {
		if err := install.MoveWatchState(root, os.Getuid(), os.Getgid()); err != nil {
			t.Fatal(err)
		}
		os.WriteFile(filepath.Join(agentState, "watch.json"), []byte("planted"), 0o600)
	}
	os.Remove(filepath.Join(agentState, "watch.json"))

	for _, name := range []string{"watch.json", "watch-key.pem"} {
		if got := read(t, root, "var/lib/fleet-watch/"+name); got != name {
			t.Errorf("%s moved as %q", name, got)
		}
		if _, err := os.Stat(filepath.Join(agentState, name)); err == nil {
			t.Errorf("%s left in the agent's state", name)
		}
	}
	for _, name := range []string{"keyset.json", "tls-key.pem"} {
		if read(t, root, "var/lib/fleet/"+name) != name {
			t.Errorf("agent's %s moved", name)
		}
	}
	if info, _ := os.Stat(filepath.Join(root, "var/lib/fleet-watch")); info.Mode().Perm() != 0o700 {
		t.Errorf("watch state mode %v", info.Mode())
	}
}

func TestMoveWatchStateRefusesLinks(t *testing.T) {
	for name, plant := range map[string]func(target, path string) error{"symlink": os.Symlink, "hard link": os.Link} {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			victim := filepath.Join(root, "shadow")
			os.WriteFile(victim, []byte("root:x:0:0"), 0o644)
			os.MkdirAll(filepath.Join(root, "var/lib/fleet"), 0o700)
			if err := plant(victim, filepath.Join(root, "var/lib/fleet/watch-tls-key.pem")); err != nil {
				t.Fatal(err)
			}

			if err := install.MoveWatchState(root, os.Getuid(), os.Getgid()); err == nil {
				t.Fatal("moved a link")
			}
			if read(t, root, "shadow") != "root:x:0:0" {
				t.Fatal("the link target changed")
			}
		})
	}
}
