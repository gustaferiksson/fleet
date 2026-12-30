package shell

import (
	"errors"
	"os"
	"strconv"
	"syscall"
	"unsafe"
)

const (
	getTermios = syscall.TCGETS
	setTermios = syscall.TCSETS
	tcflsh     = 0x540b
)

func openPTY() (terminal, slave *os.File, err error) {
	terminal, err = os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		return nil, nil, err
	}

	var locked, number int32
	if err := errors.Join(
		ioctl(terminal, syscall.TIOCSPTLCK, unsafe.Pointer(&locked)),
		ioctl(terminal, syscall.TIOCGPTN, unsafe.Pointer(&number)),
	); err != nil {
		return nil, nil, err
	}
	slave, err = os.OpenFile("/dev/pts/"+strconv.Itoa(int(number)), os.O_RDWR|syscall.O_NOCTTY, 0)
	return terminal, slave, err
}

func flushInput(terminal *os.File) error {
	return ioctl(terminal, tcflsh, unsafe.Pointer(nil))
}

func become(shell, name string) error {
	return syscall.Exec(shell, []string{name}, os.Environ())
}
