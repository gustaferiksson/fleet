package apps

// #cgo CFLAGS: -x objective-c -fobjc-arc
// #cgo LDFLAGS: -framework AppKit
// #include <AppKit/AppKit.h>
// #include <sys/sysctl.h>
//
// enum { NOT_AN_APP, ASKED, REFUSED };
//
// static BOOL isListed(NSRunningApplication *app) {
// 	NSString *path = app.bundleURL.path;
// 	if (app.activationPolicy != NSApplicationActivationPolicyAccessory) return app.activationPolicy == NSApplicationActivationPolicyRegular;
// 	return [path hasSuffix:@".app"] && ![path containsString:@".app/"] && ![path hasPrefix:@"/System/"] && ![path hasPrefix:@"/Library/"];
// }
//
// static char *listApps(void) {
// 	@autoreleasepool {
// 		NSMutableArray *list = [NSMutableArray array];
// 		for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
// 			if (isListed(app)) [list addObject:@{@"pid": @(app.processIdentifier), @"name": app.localizedName ?: @"", @"bundleId": app.bundleIdentifier ?: @""}];
// 		}
// 		NSData *json = [NSJSONSerialization dataWithJSONObject:list options:0 error:nil];
// 		return strndup(json.bytes, json.length);
// 	}
// }
//
// static int quitApp(int pid, long start) {
// 	@autoreleasepool {
// 		NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
// 		if (!app || !isListed(app)) return NOT_AN_APP;
//
// 		struct kinfo_proc info;
// 		int name[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
// 		size_t size = sizeof info;
// 		if (sysctl(name, 4, &info, &size, NULL, 0) != 0 || size == 0 || info.kp_proc.p_starttime.tv_sec != start) return NOT_AN_APP;
// 		return [app terminate] ? ASKED : REFUSED;
// 	}
// }
import "C"

import (
	"errors"
	"fmt"
	"strconv"
	"unsafe"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

func Help(uid int, quits, start string) error {
	if err := desktop.BecomeUser(uid); err != nil {
		return err
	}

	if quits == "" {
		list := C.listApps()
		defer C.free(unsafe.Pointer(list))
		fmt.Println(C.GoString(list))
		return nil
	}

	pid, pidErr := strconv.Atoi(quits)
	seconds, startErr := strconv.ParseInt(start, 10, 64)
	if err := errors.Join(pidErr, startErr); err != nil {
		return err
	}

	result := C.quitApp(C.int(pid), C.long(seconds))
	if result == C.REFUSED {
		return errors.New("macOS could not ask the app to quit")
	}
	fmt.Println(result == C.ASKED)
	return nil
}
