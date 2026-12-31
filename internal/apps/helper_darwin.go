package apps

// #cgo CFLAGS: -x objective-c -fobjc-arc
// #cgo LDFLAGS: -framework AppKit
// #include <AppKit/AppKit.h>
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
import "C"

import (
	"fmt"
	"unsafe"

	"github.com/gustaferiksson/fleet/internal/desktop"
)

func Help(uid int) error {
	if err := desktop.BecomeUser(uid); err != nil {
		return err
	}

	list := C.listApps()
	defer C.free(unsafe.Pointer(list))
	fmt.Println(C.GoString(list))
	return nil
}
