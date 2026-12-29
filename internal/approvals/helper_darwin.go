package approvals

// #cgo CFLAGS: -fobjc-arc
// #cgo LDFLAGS: -framework AppKit -framework ApplicationServices
// #include <stdlib.h>
// #include <string.h>
// #include "helper_darwin.h"
import "C"

import (
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/user"
	"strconv"
	"syscall"
	"time"
	"unsafe"
)

const readInterval = time.Second

func Help(uid int, in io.Reader, out io.Writer) error {
	if err := becomeUser(uid); err != nil {
		return err
	}
	C.approvals_request_access()

	requests := make(chan request)
	closed := make(chan error, 1)
	go func() {
		decoder := json.NewDecoder(in)
		for {
			var next request
			if err := decoder.Decode(&next); err != nil {
				closed <- err
				return
			}
			requests <- next
		}
	}()

	ticker := time.NewTicker(readInterval)
	defer ticker.Stop()

	encoder := json.NewEncoder(out)
	last := ""
	for {
		if current := read(); current != last {
			last = current
			var state State
			if err := json.Unmarshal([]byte(current), &state); err != nil {
				return err
			}
			if err := encoder.Encode(line{State: &state}); err != nil {
				return err
			}
		}

		select {
		case err := <-closed:
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		case next := <-requests:
			result := "failed"
			if time.Now().Before(next.Before) {
				result = answer(next.Answer)
			}
			if err := encoder.Encode(line{Request: next.Number, Result: result}); err != nil {
				return err
			}
		case <-ticker.C:
			if owner, err := consoleUser(); err != nil || owner != uid {
				return err
			}
		}
	}
}

func becomeUser(uid int) error {
	// Anything else could start this binary to use its Accessibility grant.
	if os.Getuid() != 0 {
		return errors.New("only the agent can start the approvals helper")
	}

	account, err := user.LookupId(strconv.Itoa(uid))
	if err != nil {
		return err
	}
	gid, err := strconv.Atoi(account.Gid)
	if err != nil {
		return err
	}
	return errors.Join(syscall.Setgroups([]int{gid}), syscall.Setgid(gid), syscall.Setuid(uid))
}

func read() string {
	state := C.approvals_read()
	defer C.free(unsafe.Pointer(state))
	return C.GoString(state)
}

func answer(a Answer) string {
	id, button, password := C.CString(a.ID), C.CString(a.Button), C.CString(a.Password)
	defer C.free(unsafe.Pointer(id))
	defer C.free(unsafe.Pointer(button))
	defer func() {
		C.memset(unsafe.Pointer(password), 0, C.strlen(password))
		C.free(unsafe.Pointer(password))
	}()
	return C.GoString(C.approvals_answer(id, button, password))
}
