package main

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"runtime"
	"slices"
	"strconv"
	"syscall"
	"time"

	"github.com/skip2/go-qrcode"

	"github.com/gustaferiksson/fleet/internal/agent"
	"github.com/gustaferiksson/fleet/internal/amped"
	"github.com/gustaferiksson/fleet/internal/approvals"
	"github.com/gustaferiksson/fleet/internal/apps"
	"github.com/gustaferiksson/fleet/internal/clipboard"
	"github.com/gustaferiksson/fleet/internal/display"
	"github.com/gustaferiksson/fleet/internal/install"
	"github.com/gustaferiksson/fleet/internal/login"
	"github.com/gustaferiksson/fleet/internal/shell"
	"github.com/gustaferiksson/fleet/internal/update"
	"github.com/gustaferiksson/fleet/internal/watch"
)

var version = "dev"

const usage = "usage: fleet agent | watch | shell [n | --list | --close n] | copy | update [--now] [--check] | enroll [--watch] | reset-keys | install [--listen addr:port] [--watch [--apns-key-id id]] [--approvals] | uninstall"

type paths struct {
	binary      string
	config      string
	state       string
	watchState  string
	updateState string
	agentSocket string
	watchSocket string
	apnsKey     string
}

var (
	linuxPaths  = paths{binary: install.Binary, config: "/etc/fleet/config.json", state: "/var/lib/fleet", watchState: "/var/lib/fleet-watch", updateState: "/var/lib/fleet-update", agentSocket: "/run/fleet/agent.sock", watchSocket: "/run/fleet-watch/watch.sock", apnsKey: "/etc/fleet/apns.p8"}
	darwinPaths = paths{binary: install.DarwinBinary, config: "/Library/Application Support/fleet/config.json", state: "/Library/Application Support/fleet", watchState: "/Library/Application Support/fleet", updateState: "/Library/Application Support/fleet", agentSocket: "/var/run/fleet/agent.sock", watchSocket: "/var/run/fleet/watch.sock", apnsKey: "/Library/Application Support/fleet/apns.p8"}
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	if err := run(ctx, os.Args[1], os.Args[2:]); err != nil {
		fmt.Fprintln(os.Stderr, "fleet:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, command string, args []string) error {
	p := linuxPaths
	if runtime.GOOS == "darwin" {
		p = darwinPaths
	}

	if command == "install" {
		return runInstall(ctx, args, p)
	}
	if command == "update" {
		return runUpdate(ctx, args, p)
	}
	if command == "verify-manifest" && len(args) == 2 {
		return verifyManifest(args[0], args[1])
	}
	if command == "enroll" && slices.Equal(args, []string{"--watch"}) {
		link, err := openEnrollment(ctx, p.watchSocket, "/enroll")
		if err != nil {
			return err
		}
		return printQR(link)
	}
	if command == "approvals-helper" && len(args) == 1 {
		uid, err := strconv.Atoi(args[0])
		if err != nil {
			return err
		}
		return approvals.Help(uid, os.Stdin, os.Stdout)
	}
	if command == "display-helper" && (len(args) == 1 || len(args) == 3) {
		uid, err := strconv.Atoi(args[0])
		if err != nil {
			return err
		}
		kind, size := "", ""
		if len(args) == 3 {
			kind, size = args[1], args[2]
		}
		return display.Help(uid, kind, size)
	}
	if command == "amped-helper" && len(args) > 1 {
		uid, err := strconv.Atoi(args[0])
		if err != nil {
			return err
		}
		return amped.Help(uid, args[1:])
	}
	if command == "apps-helper" && (len(args) == 1 || len(args) == 3) {
		uid, err := strconv.Atoi(args[0])
		if err != nil {
			return err
		}
		quits, start := "", ""
		if len(args) == 3 {
			quits, start = args[1], args[2]
		}
		return apps.Help(uid, quits, start)
	}
	if command == "login-helper" && len(args) == 1 {
		return login.Help(args[0])
	}
	if command == "clipboard-helper" && (len(args) == 1 || slices.Equal(args[1:], []string{"set"})) {
		uid, err := strconv.Atoi(args[0])
		if err != nil {
			return err
		}
		return clipboard.Help(uid, len(args) == 2)
	}
	if command == "shell" && len(args) > 0 {
		return runShell(args, p)
	}
	if len(args) > 0 {
		return errors.New(usage)
	}

	if command == "agent" {
		return runAgent(ctx, p)
	}
	if command == "watch" {
		return runWatch(ctx, p)
	}
	if command == "enroll" {
		return printHostEnrollment(ctx, p, "/enroll")
	}
	if command == "reset-keys" {
		return printHostEnrollment(ctx, p, "/reset-keys")
	}
	if command == "uninstall" {
		return install.Uninstall(ctx)
	}
	if command == "shell" {
		return shell.Attach(p.binary, 1)
	}
	if command == "copy" {
		return shell.Copy(os.Stdin)
	}
	if command == "shell-holder" {
		return shell.Hold(p.binary)
	}
	if command == "shell-exec" {
		return shell.Exec()
	}
	return errors.New(usage)
}

func runAgent(ctx context.Context, p paths) error {
	cfg, err := agent.LoadConfig(p.config)
	if err != nil {
		return err
	}
	return agent.Run(ctx, cfg, agent.Paths{State: p.state, UpdateState: p.updateState, Socket: p.agentSocket}, newHost(cfg), version)
}

func runWatch(ctx context.Context, p paths) error {
	cfg, err := agent.LoadConfig(p.config)
	if err != nil {
		return err
	}
	if cfg.Watch == nil || cfg.Watch.Listen == "" {
		return errors.New(p.config + ": watch needs listen")
	}

	// systemd sets it; a fleet-watch.service from before the fleet-watch user still points at /var/lib/fleet.
	stateDir := cmp.Or(os.Getenv("STATE_DIRECTORY"), p.watchState)

	return watch.Run(ctx, watch.Options{
		Name:        cfg.Name,
		Version:     version,
		Listen:      cfg.Watch.Listen,
		StateDir:    stateDir,
		Socket:      p.watchSocket,
		APNsKeyPath: p.apnsKey,
		APNsKeyID:   cfg.Watch.APNsKeyID,
		Primary:     cfg.Watch.Primary,
		Now:         time.Now,
		Dial:        new(net.Dialer).DialContext,
	})
}

func runShell(args []string, p paths) error {
	if slices.Equal(args, []string{"--list"}) {
		return shell.List(os.Stdout)
	}

	last := args[len(args)-1]
	number, _ := strconv.Atoi(last)
	if number < 1 || number > shell.MaxNumber || strconv.Itoa(number) != last {
		return errors.New(usage)
	}
	if len(args) == 1 {
		return shell.Attach(p.binary, number)
	}
	if len(args) == 2 && args[0] == "--close" {
		return shell.Close(number)
	}
	return errors.New(usage)
}

func runInstall(ctx context.Context, args []string, p paths) error {
	flags := flag.NewFlagSet("install", flag.ContinueOnError)
	listen := flags.String("listen", "", "overlay address and port to listen on (default: the one address in 100.64.0.0/10, port 7443)")
	withWatch := flags.Bool("watch", false, "also install the watcher (listens on the agent's address, port 7444)")
	apnsKeyID := flags.String("apns-key-id", "", "id of the APNs key at "+p.apnsKey+" (only needed to send pushes)")
	withApprovals := flags.Bool("approvals", false, "answer this Mac's permission and password dialogs from the app (macOS)")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() > 0 {
		return errors.New(usage)
	}

	if err := install.Install(ctx, install.Options{Listen: *listen, Watch: *withWatch, APNsKeyID: *apnsKeyID, Approvals: *withApprovals}); err != nil {
		return err
	}

	deadline := time.Now().Add(15 * time.Second)
	link, err := awaitEnrollment(ctx, p.agentSocket, deadline)
	if err != nil {
		return err
	}
	if !*withWatch {
		return printLink(link, "")
	}

	watchLink, err := awaitEnrollment(ctx, p.watchSocket, deadline)
	if err != nil {
		return fmt.Errorf("watcher: %w", err)
	}
	return printLink(link, watchLink)
}

func awaitEnrollment(ctx context.Context, socket string, deadline time.Time) (string, error) {
	for {
		link, err := openEnrollment(ctx, socket, "/enroll")
		if err == nil || time.Now().After(deadline) {
			return link, err
		}
		time.Sleep(500 * time.Millisecond)
	}
}

func runUpdate(ctx context.Context, args []string, p paths) error {
	flags := flag.NewFlagSet("update", flag.ContinueOnError)
	now := flags.Bool("now", false, "install the latest release without waiting for it to age (also retries a rolled-back version)")
	check := flags.Bool("check", false, "only report whether an update is due")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if flags.NArg() > 0 {
		return errors.New(usage)
	}
	if os.Geteuid() != 0 && !*check {
		return errors.New("fleet update must run as root")
	}

	binary := p.binary
	if _, err := os.Stat(binary); errors.Is(err, os.ErrNotExist) {
		fmt.Printf("%s is missing, updating %s; run fleet install again to move it\n", binary, install.Binary)
		binary = install.Binary
	}

	watcher := install.HasWatcher()
	err := update.Run(ctx, update.Options{
		Binary:        binary,
		StateDir:      p.updateState,
		Version:       version,
		Watcher:       watcher,
		Immediately:   *now,
		CheckOnly:     *check,
		BaseURL:       update.LatestURL,
		Key:           update.PublicKey,
		Client:        &http.Client{Timeout: 5 * time.Minute},
		Now:           time.Now,
		Restart:       install.Restart,
		Healthy:       func(ctx context.Context, want string) error { return checkHealth(ctx, p, watcher, want) },
		HealthTimeout: 30 * time.Second,
		Log:           os.Stdout,
	})
	if errors.Is(err, update.ErrSkip) {
		fmt.Println(err)
		return nil
	}
	return err
}

func checkHealth(ctx context.Context, p paths, watcher bool, want string) error {
	sockets := []string{p.agentSocket}
	if watcher {
		sockets = append(sockets, p.watchSocket)
	}

	for _, socket := range sockets {
		var health struct {
			Version string `json:"version"`
		}
		if err := control(ctx, socket, http.MethodGet, "/health", &health); err != nil {
			return err
		}
		if health.Version != want {
			return fmt.Errorf("%s runs %s, want %s", socket, health.Version, want)
		}
	}
	return nil
}

func verifyManifest(manifestPath, signaturePath string) error {
	manifest, err := os.ReadFile(manifestPath)
	if err != nil {
		return err
	}
	signature, err := os.ReadFile(signaturePath)
	if err != nil {
		return err
	}

	m, err := update.Verify(manifest, signature, update.PublicKey)
	if err != nil {
		return err
	}
	fmt.Printf("manifest %s verifies: %d binaries, published %s\n", m.Version, len(m.Binaries), m.Published.Format(time.RFC3339))
	return nil
}

func printHostEnrollment(ctx context.Context, p paths, path string) error {
	link, err := openEnrollment(ctx, p.agentSocket, path)
	if err != nil {
		return err
	}
	if _, err := os.Stat(p.watchSocket); err != nil {
		return printLink(link, "")
	}

	watchLink, err := openEnrollment(ctx, p.watchSocket, path)
	if err != nil {
		return fmt.Errorf("watcher: %w", err)
	}
	return printLink(link, watchLink)
}

func printLink(agentLink, watchLink string) error {
	link, err := joinLinks(agentLink, watchLink)
	if err != nil {
		return err
	}
	return printQR(link)
}

// An agent that was taken over could put a watcher of its own in its link, so only its address, key and token count.
func joinLinks(agentLink, watchLink string) (string, error) {
	query := url.Values{}
	for prefix, link := range map[string]string{"": agentLink, "w": watchLink} {
		parsed, err := url.Parse(link)
		if err != nil {
			return "", err
		}
		for _, key := range []string{"addr", "spki", "token"} {
			if value := parsed.Query().Get(key); value != "" {
				query.Set(prefix+key, value)
			}
		}
	}
	return "fleet://enroll?" + query.Encode(), nil
}

func openEnrollment(ctx context.Context, socket, path string) (string, error) {
	var body struct {
		URL string `json:"url"`
	}
	err := control(ctx, socket, http.MethodPost, path, &body)
	return body.URL, err
}

func control(ctx context.Context, socket, method, path string, out any) error {
	client := &http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", socket)
		},
	}}

	req, err := http.NewRequestWithContext(ctx, method, "http://fleet"+path, nil)
	if err != nil {
		return err
	}

	resp, err := client.Do(req)
	if err != nil {
		return fmt.Errorf("is the service running? %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%s answered %s", socket, resp.Status)
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

func printQR(link string) error {
	code, err := qrcode.New(link, qrcode.Medium)
	if err != nil {
		return err
	}

	fmt.Print(code.ToSmallString(false))
	fmt.Printf("\nScan with the fleet app within 10 minutes, or paste:\n%s\n", link)
	return nil
}
