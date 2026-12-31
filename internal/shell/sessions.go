package shell

import (
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

const MaxNumber = 99

func List(out io.Writer) error {
	dir, err := stateDir()
	if err != nil {
		return err
	}

	for number := 1; number <= MaxNumber; number++ {
		conn, err := dial(socketPath(dir, number))
		if err != nil {
			return err
		}
		if conn == nil {
			continue
		}
		conn.Close()
		fmt.Fprintln(out, number)
	}
	return nil
}

func Close(number int) error {
	dir, err := stateDir()
	if err != nil {
		return err
	}
	conn, err := dial(socketPath(dir, number))
	if conn == nil {
		return err
	}
	defer conn.Close()

	conn.SetDeadline(time.Now().Add(answerWithin))
	conn.Write([]byte{closeRequest})
	if _, err := conn.Read(make([]byte, 1)); errors.Is(err, os.ErrDeadlineExceeded) {
		return errors.New("the session did not close, an older version of Fleet may have started it")
	}
	return nil
}

func socketPath(dir string, number int) string {
	if number == 1 {
		return filepath.Join(dir, "shell.sock")
	}
	return filepath.Join(dir, fmt.Sprintf("shell-%d.sock", number))
}

func dial(socket string) (net.Conn, error) {
	conn, err := net.Dial("unix", socket)
	if errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ECONNREFUSED) {
		return nil, nil
	}
	return conn, err
}
