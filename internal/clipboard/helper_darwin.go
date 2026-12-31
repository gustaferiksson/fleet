package clipboard

// #cgo CFLAGS: -x objective-c
// #cgo LDFLAGS: -framework AppKit
// #include <AppKit/AppKit.h>
//
// static long changeCount(void) {
// 	@autoreleasepool { return NSPasteboard.generalPasteboard.changeCount; }
// }
import "C"

import (
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"time"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

const watchInterval = 250 * time.Millisecond

func Help(uid int, sets bool) error {
	if err := errors.Join(desktop.BecomeUser(uid), os.Setenv("LC_CTYPE", "UTF-8")); err != nil {
		return err
	}

	if sets {
		cmd := exec.Command("/usr/bin/pbcopy")
		cmd.Stdin = os.Stdin
		return cmd.Run()
	}

	// The agent holds the other end, so this also ends the helper when the agent dies.
	go func() {
		io.Copy(io.Discard, os.Stdin)
		os.Exit(0)
	}()

	encoder := json.NewEncoder(os.Stdout)
	seen, change := C.changeCount(), Change{}
	for {
		if err := encoder.Encode(change); err != nil {
			return err
		}
		for C.changeCount() == seen {
			time.Sleep(watchInterval)
			if owner, err := desktop.ConsoleUser(); err != nil || owner != uid {
				return err
			}
		}
		seen = C.changeCount()

		// macOS can ask the user before another program than its own reads the clipboard.
		text, err := exec.Command("/usr/bin/pbpaste").Output()
		if err != nil {
			return err
		}
		if len(text) > maxText {
			text = nil
		}
		change = Change{Text: string(text)}
	}
}
