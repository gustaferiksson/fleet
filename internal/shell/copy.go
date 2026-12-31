package shell

import (
	"encoding/base64"
	"fmt"
	"io"
	"os"
)

// The device that shows the terminal puts the text of an OSC 52 sequence on its clipboard.
func Copy(in io.Reader) error {
	text, err := io.ReadAll(in)
	if err != nil {
		return err
	}
	terminal, err := os.OpenFile("/dev/tty", os.O_WRONLY, 0)
	if err != nil {
		return err
	}
	defer terminal.Close()

	_, err = fmt.Fprintf(terminal, "\x1b]52;c;%s\a", base64.StdEncoding.EncodeToString(text))
	return err
}
