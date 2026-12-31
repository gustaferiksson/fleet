package login

// #cgo CFLAGS: -fobjc-arc
// #cgo LDFLAGS: -framework ApplicationServices -framework Foundation
// #include <stdlib.h>
// #include <string.h>
// #include "helper_darwin.h"
import "C"

import (
	"encoding/json"
	"errors"
	"net"
	"os"
	"time"
	"unsafe"
)

func Help(socket string) error {
	// Anything else could start this binary to use its Accessibility grant.
	if os.Getuid() != 0 {
		return errors.New("only the agent can start a helper")
	}
	agent, err := net.Dial("unix", socket)
	if err != nil {
		return err
	}
	defer agent.Close()

	var next request
	if err := json.NewDecoder(agent).Decode(&next); err != nil {
		return err
	}
	return json.NewEncoder(agent).Encode(logIn(next))
}

func logIn(next request) (refusal string) {
	name, password := C.CString(next.Name), C.CString(next.Password)
	defer C.free(unsafe.Pointer(name))
	defer func() {
		C.memset(unsafe.Pointer(password), 0, C.strlen(password))
		C.free(unsafe.Pointer(password))
	}()

	refusal = C.GoString(C.login_fill(name, password))
	for refusal == C.LOGIN_NO_FIELD && time.Now().Before(next.Before) {
		time.Sleep(500 * time.Millisecond)
		refusal = C.GoString(C.login_fill(name, password))
	}
	if refusal != "" {
		return refusal
	}

	isChecking := false
	for deadline := time.Now().Add(answerTimeout); time.Now().Before(deadline); time.Sleep(100 * time.Millisecond) {
		takesPassword := C.login_takes_password() != 0
		if isChecking && takesPassword {
			return ErrRejected.Error()
		}
		isChecking = isChecking || !takesPassword
	}
	return ""
}
