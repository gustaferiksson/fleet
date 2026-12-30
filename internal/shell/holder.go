package shell

import (
	"bytes"
	"cmp"
	"encoding/binary"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

const (
	version    = 1
	inputFrame = 'i'
	sizeFrame  = 's'
	socketName = "shell.sock"

	keptOutput   = 256 << 10
	keptModes    = 64
	repaintAfter = 250 * time.Millisecond
	drainWithin  = 500 * time.Millisecond
	flushWithin  = 10 * time.Second
	endSequence  = "\x18"
)

var modeChange = regexp.MustCompile(`\x1b(?:c|\[\?([0-9;]+)([hl]))`)

type mode struct{ number, state string }

type holder struct {
	terminal *os.File

	mu      sync.Mutex
	size    size
	start   int
	output  []byte
	modes   []mode
	changed chan struct{}
	ended   bool
}

func Hold() error {
	signal.Reset(os.Interrupt, syscall.SIGTERM)
	for _, fd := range []int{3, 4, 5} {
		syscall.CloseOnExec(fd)
	}
	listener, err := net.FileListener(os.NewFile(3, "listener"))
	if err != nil {
		return err
	}
	terminal, slave := os.NewFile(4, "terminal"), os.NewFile(5, "slave")

	self, err := os.Executable()
	if err != nil {
		return err
	}
	shell := exec.Command(self, "shell-exec")
	shell.Env = append(os.Environ(), nestedVariable+"=1")
	shell.Stdin, shell.Stdout, shell.Stderr = slave, slave, slave
	shell.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true}
	if err := shell.Start(); err != nil {
		return err
	}
	slave.Close()

	h := &holder{terminal: terminal, changed: make(chan struct{})}
	drained, flushed := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(drained)
		h.read()
	}()
	go func() {
		defer close(flushed)
		h.accept(listener)
	}()

	shell.Wait()
	select {
	case <-drained:
	case <-time.After(drainWithin):
	}

	err = removeSocket()
	listener.Close()
	h.end()
	select {
	case <-flushed:
	case <-time.After(flushWithin):
	}
	return err
}

func Exec() error {
	shell := cmp.Or(os.Getenv("SHELL"), "/bin/sh")
	return become(shell, "-"+filepath.Base(shell))
}

func removeSocket() error {
	dir, err := stateDir()
	if err != nil {
		return err
	}
	lock, err := lockDir(dir)
	if err != nil {
		return err
	}
	defer lock.Close()
	return os.Remove(filepath.Join(dir, socketName))
}

func (h *holder) read() {
	buffer := make([]byte, 32<<10)
	for {
		n, err := h.terminal.Read(buffer)
		if err != nil {
			return
		}

		h.mu.Lock()
		h.output = append(h.output, buffer[:n]...)
		if len(h.output) > 2*keptOutput {
			h.discard()
		}
		close(h.changed)
		h.changed = make(chan struct{})
		h.mu.Unlock()
	}
}

func (h *holder) end() {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.ended = true
	close(h.changed)
	h.changed = make(chan struct{})
}

func (h *holder) discard() {
	cut := len(h.output) - keptOutput
	if cut <= 0 {
		return
	}
	if lineEnd := bytes.IndexByte(h.output[cut:], '\n'); lineEnd >= 0 {
		cut += lineEnd + 1
	} else if escape := bytes.IndexByte(h.output[cut:], '\x1b'); escape >= 0 {
		cut += escape
	}

	for _, change := range modeChange.FindAllSubmatch(h.output[:cut], -1) {
		if change[1] == nil {
			h.modes = nil
			continue
		}
		for number := range strings.SplitSeq(string(change[1]), ";") {
			h.modes = slices.DeleteFunc(h.modes, func(m mode) bool { return m.number == number })
			h.modes = append(h.modes, mode{number, string(change[2])})
		}
	}
	h.modes = h.modes[max(0, len(h.modes)-keptModes):]

	// A client may still be sending the old slice.
	h.output = slices.Clone(h.output[cut:])
	h.start += cut
}

func (h *holder) accept(listener net.Listener) {
	var clients sync.WaitGroup
	defer clients.Wait()
	for {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		clients.Go(func() { h.serve(conn) })
	}
}

func (h *holder) serve(conn net.Conn) {
	defer conn.Close()
	hello := make([]byte, 1+binary.Size(size{}))
	if _, err := io.ReadFull(conn, hello); err != nil {
		return
	}
	h.resize(hello[1:])

	gone := make(chan struct{})
	defer close(gone)
	go h.send(conn, gone)

	for {
		header := make([]byte, 3)
		if _, err := io.ReadFull(conn, header); err != nil {
			return
		}
		payload := make([]byte, binary.BigEndian.Uint16(header[1:]))
		if _, err := io.ReadFull(conn, payload); err != nil {
			return
		}

		switch header[0] {
		case inputFrame:
			h.terminal.Write(payload)
		case sizeFrame:
			h.resize(payload)
		}
	}
}

func (h *holder) send(conn net.Conn, gone <-chan struct{}) {
	defer conn.Close()
	replay, position, _, _ := h.after(-1)
	if _, err := conn.Write(append(binary.BigEndian.AppendUint32([]byte{version}, uint32(len(replay))), replay...)); err != nil {
		return
	}

	for {
		output, end, changed, ended := h.after(position)
		if len(output) > 0 {
			if _, err := conn.Write(output); err != nil {
				return
			}
			position = end
			continue
		}
		if ended {
			return
		}

		select {
		case <-changed:
		case <-gone:
			return
		}
	}
}

func (h *holder) after(position int) (output []byte, end int, changed <-chan struct{}, ended bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	end = h.start + len(h.output)
	if position >= h.start {
		return h.output[position-h.start:], end, h.changed, h.ended
	}

	h.discard()
	if end > 0 {
		h.repaint()
	}
	restored := endSequence
	for _, m := range h.modes {
		restored += "\x1b[?" + m.number + m.state
	}
	return append([]byte(restored), h.output...), end, h.changed, h.ended
}

func (h *holder) resize(encoded []byte) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if _, err := binary.Decode(encoded, binary.BigEndian, &h.size); err != nil {
		return
	}
	ioctl(h.terminal, syscall.TIOCSWINSZ, unsafe.Pointer(&h.size))
}

func (h *holder) repaint() {
	smaller := h.size
	smaller.Rows = max(smaller.Rows, 2) - 1
	ioctl(h.terminal, syscall.TIOCSWINSZ, unsafe.Pointer(&smaller))

	time.AfterFunc(repaintAfter, func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		ioctl(h.terminal, syscall.TIOCSWINSZ, unsafe.Pointer(&h.size))
	})
}
