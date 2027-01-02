package desktop

// #include <spawn.h>
// #include <stdlib.h>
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
// static int become(const char *path, char **arguments) {
// 	posix_spawnattr_t attributes;
// 	int failure = posix_spawnattr_init(&attributes);
// 	if (!failure) failure = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETEXEC);
// 	if (!failure) failure = responsibility_spawnattrs_setdisclaim(&attributes, 1);
// 	if (failure) return failure;
// 	setrlimit(RLIMIT_NOFILE, &files);
// 	return posix_spawn(NULL, path, NULL, &attributes, arguments, environ);
// }
import "C"

import "syscall"

// After a plain exec macOS would count the program as Fleet and give it the Accessibility access of the approvals helper.
func Exec(path string, args ...string) error {
	arguments := make([]*C.char, len(args)+1)
	for i, arg := range args {
		arguments[i] = C.CString(arg)
	}
	return syscall.Errno(C.become(C.CString(path), &arguments[0]))
}
