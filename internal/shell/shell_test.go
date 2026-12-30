package shell_test

import (
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/gustaferiksson/fleet/internal/shell"
)

var replay = regexp.MustCompile(`(?s)^\x1b\]35338;(\w+)\x1b\\(.*?)\x1b\]35338;(\w+)\x1b\\`)

func TestMain(m *testing.M) {
	self, err := os.Executable()
	if err != nil {
		panic(err)
	}
	commands := map[string]func() error{
		"shell":        func() error { return shell.Attach(self) },
		"shell-holder": func() error { return shell.Hold(self) },
		"shell-exec":   shell.Exec,
	}
	command := commands[os.Args[min(1, len(os.Args)-1)]]
	if command == nil {
		os.Exit(m.Run())
	}
	if err := command(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

type client struct {
	t        *testing.T
	terminal *os.File
	process  *exec.Cmd

	mu     sync.Mutex
	output []byte
}

func newHome(t *testing.T) string {
	home, err := os.MkdirTemp("", "fleet")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if _, err := os.Stat(socket(home)); err == nil {
			last := attach(t, home, 24, 80)
			last.enter("\x03exit")
			last.process.Wait()
		}
		os.RemoveAll(home)
	})
	return home
}

func socket(home string) string { return filepath.Join(home, "state/fleet/shell.sock") }

func start(t *testing.T, home string, rows, columns uint16) *client {
	terminal, slave, err := shell.OpenPTY(rows, columns)
	if err != nil {
		t.Fatal(err)
	}
	defer slave.Close()

	process := exec.Command(os.Args[0], "shell")
	process.Env = []string{"HOME=" + home, "XDG_STATE_HOME=" + filepath.Join(home, "state"), "SHELL=/bin/sh", "TERM=xterm-256color", "PATH=" + os.Getenv("PATH")}
	process.Stdin, process.Stdout = slave, slave
	process.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true}
	if err := process.Start(); err != nil {
		t.Fatal(err)
	}
	return &client{t: t, terminal: terminal, process: process}
}

func attach(t *testing.T, home string, rows, columns uint16) *client {
	c := start(t, home, rows, columns)
	go c.read()
	return c
}

func (c *client) read() {
	buffer := make([]byte, 32<<10)
	for {
		n, err := c.terminal.Read(buffer)
		if err != nil {
			return
		}
		c.mu.Lock()
		c.output = append(c.output, buffer[:n]...)
		c.mu.Unlock()
	}
}

func (c *client) text() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return string(c.output)
}

func (c *client) enter(line string) {
	c.t.Helper()
	c.expect("\x1b]35338;")
	c.terminal.WriteString(line + "\n")
}

func (c *client) expect(want string) {
	c.t.Helper()
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
		if strings.Contains(c.text(), want) {
			return
		}
	}
	got := c.text()
	c.t.Fatalf("no %q in %q", want, got[max(0, len(got)-2000):])
}

func (c *client) hangUp() {
	c.terminal.Close()
	c.process.Wait()
}

func (c *client) expectExit(code int) {
	c.t.Helper()
	c.process.Wait()
	if got := c.process.ProcessState.ExitCode(); got != code {
		c.t.Fatalf("exit code %d, want %d", got, code)
	}
}

func TestSessionSurvivesItsConnection(t *testing.T) {
	home := newHome(t)
	first := attach(t, home, 24, 80)
	first.enter("X=42; echo first-$X; pwd")
	first.expect("first-42")
	first.hangUp()

	second := attach(t, home, 24, 80)
	second.enter("echo second-$X")
	second.expect("second-42")
	markers := replay.FindStringSubmatch(second.text())
	if markers == nil || markers[1] != markers[3] || !strings.Contains(markers[2], "first-42") {
		t.Fatalf("no replay in %q", second.text())
	}
	if count := strings.Count(second.text(), "first-42"); count != 1 {
		t.Fatalf("%d copies of the old text", count)
	}

	if info, err := os.Stat(socket(home)); err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("socket %v %v", info, err)
	}
	second.enter("exit 3")
	second.expectExit(0)
	if _, err := os.Stat(socket(home)); !os.IsNotExist(err) {
		t.Fatalf("socket after exit: %v", err)
	}

	third := attach(t, home, 24, 80)
	third.enter("echo third-$X-")
	third.expect("third--")
}

func TestTwoClientsShareTheSession(t *testing.T) {
	home := newHome(t)
	large := attach(t, home, 40, 120)
	large.enter("echo large-$((40+2))")
	large.expect("large-42")

	small := attach(t, home, 24, 80)
	small.expect("large-42")
	small.enter("sleep 0.5; echo size-$(stty size)")
	small.expect("size-24 80")
	large.expect("size-24 80")

	small.hangUp()
	large.enter(`until [ "$(stty size)" = "40 120" ]; do sleep 0.05; done; echo restored-$((40+2))`)
	large.expect("restored-42")
	large.enter("yes 0123456789 | head -n 20000; echo last-$((40+2)); exit")
	large.expectExit(0)
	large.expect("last-42")
}

func TestClientThatStopsReadingBlocksNobody(t *testing.T) {
	home := newHome(t)
	stuck := start(t, home, 24, 80)
	stuck.terminal.Read(make([]byte, 1))
	working := attach(t, home, 24, 80)
	working.enter("yes 0123456789 | head -n 400000; echo done-$((40+2))")
	working.expect("done-42")

	go stuck.read()
	stuck.expect("done-42")
	if len(stuck.text()) > 3<<20 {
		t.Fatalf("%d bytes kept for a client that did not read", len(stuck.text()))
	}
	stuck.terminal.WriteString("echo back-$((40+2))\n")
	working.expect("back-42")
}

func TestInterruptReachesAProgramThatDoesNotRead(t *testing.T) {
	paste := strings.Repeat("echo pasted\n", 10000)
	for _, mode := range []string{"icanon", "-icanon"} {
		home := newHome(t)
		first := attach(t, home, 24, 80)
		first.enter("stty " + mode + "; echo ready-$((40+2)); sleep 1000")
		first.expect("ready-42")
		go first.terminal.WriteString(paste + "\x03echo same-$((40+2))\n")
		first.expect("same-42")

		first.enter("stty " + mode + "; echo again-$((40+2)); sleep 1000")
		first.expect("again-42")
		go first.terminal.WriteString(paste)
		time.Sleep(200 * time.Millisecond)
		first.hangUp()

		second := attach(t, home, 24, 80)
		second.enter("\x03echo new-$((40+2))")
		second.expect("new-42")
		if strings.Contains(first.text()+second.text(), "\npasted\r") {
			t.Fatal("the paste ran after it was interrupted")
		}
	}
}

func TestModesSurviveOutputThatWasCut(t *testing.T) {
	home := newHome(t)
	first := attach(t, home, 24, 80)
	first.enter(`printf '\033[?1002h\033c\033[?1049;25h\033[?2004h\033[?25l\033[?1006h\033[?2004l'; yes 0123456789 | head -n 100000; echo done-$((40+2))`)
	first.expect("done-42")
	first.hangUp()

	second := attach(t, home, 24, 80)
	second.expect("done-42")
	text := replay.FindStringSubmatch(second.text())[2]
	if want := "\x18\x1b[?1049h\x1b[?25l\x1b[?1006h\x1b[?2004l0123456789\r\n0123456789\r\n"; !strings.Contains(text, want) {
		t.Fatalf("replay starts with %q", text[:200])
	}
	if len(text) < 200<<10 || len(text) > 300<<10 {
		t.Fatalf("replay of %d bytes", len(text))
	}
}

func TestAttachingRepaintsAFullScreenProgram(t *testing.T) {
	home := newHome(t)
	first := attach(t, home, 24, 80)
	first.enter(`sh -c 'trap "echo painted-\$(stty size)" WINCH; echo ready-$((40+2)); while :; do sleep 0.05; done'`)
	first.expect("ready-42")
	first.hangUp()

	second := attach(t, home, 24, 80)
	second.expect("painted-23 80")
	second.expect("painted-24 80")
}

func TestSimultaneousFirstAttachesShareOneSession(t *testing.T) {
	home := newHome(t)
	clients := make([]*client, 8)
	for i := range clients {
		clients[i] = attach(t, home, 24, 80)
	}
	for i, c := range clients {
		c.enter(fmt.Sprintf("echo from-%d-$((40+2))", i))
	}
	for _, c := range clients {
		for i := range clients {
			c.expect(fmt.Sprintf("from-%d-42", i))
		}
	}

	clients[0].enter("exit")
	for _, c := range clients {
		c.expectExit(0)
	}
}

func TestStaleSocketIsReplaced(t *testing.T) {
	home := newHome(t)
	os.MkdirAll(filepath.Dir(socket(home)), 0o700)
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: socket(home), Net: "unix"})
	if err != nil {
		t.Fatal(err)
	}
	listener.SetUnlinkOnClose(false)
	listener.Close()

	c := attach(t, home, 24, 80)
	c.enter("echo fresh-$((40+2))")
	c.expect("fresh-42")
}

func TestRefusals(t *testing.T) {
	home := newHome(t)
	os.MkdirAll(filepath.Dir(socket(home)), 0o700)
	os.Chmod(filepath.Dir(socket(home)), 0o770)
	shared := attach(t, home, 24, 80)
	shared.expectExit(1)
	if output := shared.text(); output != "" {
		t.Fatalf("output %q", output)
	}

	os.Chmod(filepath.Dir(socket(home)), 0o700)
	c := attach(t, home, 24, 80)
	c.enter(os.Args[0] + " shell; echo nested-$?")
	c.expect("nested-1")
}
