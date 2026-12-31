#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>
#import <libproc.h>
#import "helper_darwin.h"

static NSString *const securityAgent = @"/System/Library/Frameworks/Security.framework/Versions/A/MachServices/SecurityAgent.bundle/Contents/MacOS/SecurityAgent";

static id attribute(id element, NSString *name) {
    CFTypeRef value = NULL;
    AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, (__bridge CFStringRef)name, &value);
    return CFBridgingRelease(value);
}

static id findPasswordField(id element, NSMutableArray *text, int depth) {
    if (depth > 25) return nil;

    id field = nil;
    for (id child in attribute(element, @"AXChildren")) {
        if ([attribute(child, @"AXRole") isEqual:@"AXStaticText"]) [text addObject:attribute(child, @"AXValue") ?: @""];
        id found = [attribute(child, @"AXSubrole") isEqual:@"AXSecureTextField"] ? child : findPasswordField(child, text, depth + 1);
        field = field ?: found;
    }
    return field;
}

static id passwordField(NSMutableArray *text) {
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID));
    for (NSNumber *owner in [NSSet setWithArray:[windows valueForKey:(id)kCGWindowOwnerPID]]) {
        char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
        if (proc_pidpath(owner.intValue, path, sizeof path) <= 0 || ![securityAgent isEqual:@(path)]) continue;

        id field = findPasswordField(CFBridgingRelease(AXUIElementCreateApplication(owner.intValue)), text, 0);
        if (field) return field;
    }
    return nil;
}

const char *login_fill(const char *name, const char *password) {
    @autoreleasepool {
        if (!AXIsProcessTrusted()) return "fleet needs System & App Protection Override (Accessibility) in this Mac's System Settings to log in";

        NSMutableArray *text = [NSMutableArray new];
        id field = passwordField(text);
        if (!field) return LOGIN_NO_FIELD;
        if (![text containsObject:@(name)]) return "the login window shows another account";

        CFStringRef value = CFStringCreateWithCString(NULL, password, kCFStringEncodingUTF8);
        AXError error = AXUIElementSetAttributeValue((__bridge AXUIElementRef)field, kAXValueAttribute, value);
        CFRelease(value);
        if (error != kAXErrorSuccess) return LOGIN_NO_FIELD;
        AXUIElementPerformAction((__bridge AXUIElementRef)field, kAXConfirmAction);
        return "";
    }
}

int login_takes_password(void) {
    @autoreleasepool {
        return [attribute(passwordField([NSMutableArray new]), @"AXEnabled") boolValue];
    }
}
