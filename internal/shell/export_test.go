package shell

import (
	"os"
	"syscall"
	"unsafe"
)

func OpenPTY(rows, columns uint16) (terminal, slave *os.File, err error) {
	terminal, slave, err = openPTY()
	if err != nil {
		return nil, nil, err
	}
	return terminal, slave, ioctl(terminal, syscall.TIOCSWINSZ, unsafe.Pointer(&size{Rows: rows, Columns: columns}))
}
