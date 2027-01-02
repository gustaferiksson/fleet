package shell

// #include <sys/fcntl.h>
import "C"

import (
	"bytes"
	"errors"
	"os"
	"syscall"
	"unsafe"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

const (
	getTermios = syscall.TIOCGETA
	setTermios = syscall.TIOCSETA
)

func openPTY() (terminal, slave *os.File, err error) {
	terminal, err = os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		return nil, nil, err
	}

	name := make([]byte, 128)
	if err := errors.Join(
		ioctl(terminal, syscall.TIOCPTYGRANT, nil),
		ioctl(terminal, syscall.TIOCPTYUNLK, nil),
		ioctl(terminal, syscall.TIOCPTYGNAME, unsafe.Pointer(&name[0])),
	); err != nil {
		return nil, nil, err
	}
	slave, err = os.OpenFile(string(name[:bytes.IndexByte(name, 0)]), os.O_RDWR|syscall.O_NOCTTY, 0)
	return terminal, slave, err
}

func flushInput(terminal *os.File) error {
	queue := int32(C.FREAD)
	return ioctl(terminal, syscall.TIOCFLUSH, unsafe.Pointer(&queue))
}

func become(shell, name string) error {
	return desktop.Exec(shell, name)
}
