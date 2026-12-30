package shell

// #include <spawn.h>
// #include <stdlib.h>
// #include <sys/fcntl.h>
// #include <sys/resource.h>
//
// extern char **environ;
// int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t *attributes, int disclaim);
//
// static struct rlimit files;
//
// // Go raises the limit when it starts, and only its own exec puts it back.
// __attribute__((constructor)) static void remember_files(void) { getrlimit(RLIMIT_NOFILE, &files); }
//
// static int become(const char *shell, char *name) {
// 	posix_spawnattr_t attributes;
// 	int failure = posix_spawnattr_init(&attributes);
// 	if (!failure) failure = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETEXEC);
// 	if (!failure) failure = responsibility_spawnattrs_setdisclaim(&attributes, 1);
// 	if (failure) return failure;
// 	setrlimit(RLIMIT_NOFILE, &files);
// 	return posix_spawn(NULL, shell, NULL, &attributes, (char *[]){name, NULL}, environ);
// }
import "C"

import (
	"bytes"
	"errors"
	"os"
	"syscall"
	"unsafe"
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

// macOS would count everything in the shell as Fleet and give it the Accessibility access of the approvals helper.
func become(shell, name string) error {
	return syscall.Errno(C.become(C.CString(shell), C.CString(name)))
}
