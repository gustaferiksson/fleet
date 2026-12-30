package shell

import (
	"os"
	"syscall"
	"unsafe"
)

type size struct{ Rows, Columns, Width, Height uint16 }

func makeRaw(terminal *os.File) (restore func(), err error) {
	var before syscall.Termios
	if err := ioctl(terminal, getTermios, unsafe.Pointer(&before)); err != nil {
		return nil, err
	}

	raw := before
	raw.Iflag &^= syscall.IGNBRK | syscall.BRKINT | syscall.PARMRK | syscall.ISTRIP | syscall.INLCR | syscall.IGNCR | syscall.ICRNL | syscall.IXON
	raw.Oflag &^= syscall.OPOST
	raw.Lflag &^= syscall.ECHO | syscall.ECHONL | syscall.ICANON | syscall.ISIG | syscall.IEXTEN
	raw.Cflag &^= syscall.CSIZE | syscall.PARENB
	raw.Cflag |= syscall.CS8
	raw.Cc[syscall.VMIN], raw.Cc[syscall.VTIME] = 1, 0
	return func() { ioctl(terminal, setTermios, unsafe.Pointer(&before)) }, ioctl(terminal, setTermios, unsafe.Pointer(&raw))
}

func ioctl(terminal *os.File, request uintptr, argument unsafe.Pointer) error {
	conn, err := terminal.SyscallConn()
	if err != nil {
		return err
	}

	var errno syscall.Errno
	err = conn.Control(func(fd uintptr) {
		_, _, errno = syscall.Syscall(syscall.SYS_IOCTL, fd, request, uintptr(argument))
	})
	if errno != 0 {
		return errno
	}
	return err
}
