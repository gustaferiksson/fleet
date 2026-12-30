package shell

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
	"unsafe"
)

const (
	nestedVariable = "FLEET_SHELL"
	replayMarker   = 35338
	answerWithin   = 10 * time.Second

	// The app's SwiftTerm keeps focus reports and the mouse format through a full reset.
	clearTerminal = "\x1b[?1049l\x1bc\x1b[?1004l\x1b[?1006l\x1b[3J"
)

func Attach() error {
	if os.Getenv(nestedVariable) != "" {
		return errors.New("this already is the session")
	}
	signal.Reset(os.Interrupt, syscall.SIGTERM)

	resized := make(chan os.Signal, 1)
	signal.Notify(resized, syscall.SIGWINCH)

	conn, replayLength, err := open()
	if err != nil {
		return err
	}

	restore, err := makeRaw(os.Stdin)
	if err != nil {
		return err
	}
	defer restore()

	go sendSizes(conn, resized)
	go sendInput(conn)

	marker := fmt.Sprintf("\x1b]%d;%s\x1b\\", replayMarker, rand.Text())
	os.Stdout.WriteString(marker + clearTerminal)
	io.CopyN(os.Stdout, conn, replayLength)
	os.Stdout.WriteString(marker)
	io.Copy(os.Stdout, conn)
	return nil
}

func sendSizes(conn net.Conn, resized <-chan os.Signal) {
	for range resized {
		var current size
		if err := ioctl(os.Stdin, syscall.TIOCGWINSZ, unsafe.Pointer(&current)); err != nil {
			return
		}
		change, _ := binary.Append([]byte{sizeFrame, 0, byte(binary.Size(current))}, binary.BigEndian, current)
		conn.Write(change)
	}
}

func sendInput(conn net.Conn) {
	defer conn.Close()
	buffer := make([]byte, 32<<10)
	for {
		n, err := os.Stdin.Read(buffer)
		if err != nil {
			return
		}
		conn.Write(append(binary.BigEndian.AppendUint16([]byte{inputFrame}, uint16(n)), buffer[:n]...))
	}
}

func open() (conn net.Conn, replayLength int64, err error) {
	var current size
	if err := ioctl(os.Stdin, syscall.TIOCGWINSZ, unsafe.Pointer(&current)); err != nil {
		return nil, 0, fmt.Errorf("fleet shell needs a terminal: %w", err)
	}
	dir, err := stateDir()
	if err != nil {
		return nil, 0, err
	}

	hello, err := binary.Append([]byte{version}, binary.BigEndian, current)
	if err != nil {
		return nil, 0, err
	}
	deadline := time.Now().Add(answerWithin)
	for range 3 {
		conn, err := connect(dir, current)
		if err != nil {
			return nil, 0, err
		}

		conn.SetDeadline(deadline)
		conn.Write(hello)
		answer := make([]byte, 5)
		if _, err := io.ReadFull(conn, answer); err != nil {
			conn.Close()
			continue
		}
		if answer[0] != version {
			return nil, 0, errors.New("the session was started by another version of Fleet")
		}

		conn.SetDeadline(time.Time{})
		return conn, int64(binary.BigEndian.Uint32(answer[1:])), nil
	}
	return nil, 0, errors.New("the session did not answer")
}

func connect(dir string, current size) (net.Conn, error) {
	lock, err := lockDir(dir)
	if err != nil {
		return nil, err
	}
	defer lock.Close()

	socket := filepath.Join(dir, socketName)
	conn, err := net.Dial("unix", socket)
	if !errors.Is(err, os.ErrNotExist) && !errors.Is(err, syscall.ECONNREFUSED) {
		return conn, err
	}

	os.Remove(socket)
	if err := start(socket, current); err != nil {
		return nil, err
	}
	return net.Dial("unix", socket)
}

func start(socket string, current size) error {
	umask := syscall.Umask(0o177)
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: socket, Net: "unix"})
	syscall.Umask(umask)
	if err != nil {
		return err
	}
	defer listener.Close()
	listener.SetUnlinkOnClose(false)
	listening, err := listener.File()
	if err != nil {
		return err
	}
	defer listening.Close()

	terminal, slave, err := openPTY()
	if err != nil {
		return err
	}
	defer terminal.Close()
	defer slave.Close()
	if err := ioctl(terminal, syscall.TIOCSWINSZ, unsafe.Pointer(&current)); err != nil {
		return err
	}

	self, err := os.Executable()
	if err != nil {
		return err
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	holder := exec.Command(self, "shell-holder")
	holder.Dir = home
	holder.ExtraFiles = []*os.File{listening, terminal, slave}
	holder.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	return holder.Start()
}

func stateDir() (string, error) {
	base := os.Getenv("XDG_STATE_HOME")
	if !filepath.IsAbs(base) {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", err
		}
		base = filepath.Join(home, ".local/state")
	}

	dir := filepath.Join(base, "fleet")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	info, err := os.Stat(dir)
	if err != nil {
		return "", err
	}
	if int(info.Sys().(*syscall.Stat_t).Uid) != os.Geteuid() || info.Mode().Perm()&0o022 != 0 {
		return "", fmt.Errorf("%s belongs to someone else or others can write to it", dir)
	}
	return dir, nil
}

func lockDir(dir string) (*os.File, error) {
	lock, err := os.OpenFile(filepath.Join(dir, "shell.lock"), os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return nil, err
	}
	return lock, syscall.Flock(int(lock.Fd()), syscall.LOCK_EX)
}
