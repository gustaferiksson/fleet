#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <libproc.h>
#import "helper_darwin.h"

static NSString *const notificationCenter = @"/System/Library/CoreServices/UserNotificationCenter.app/Contents/MacOS/UserNotificationCenter";
static NSString *const securityAgent = @"/System/Library/Frameworks/Security.framework/Versions/A/MachServices/SecurityAgent.bundle/Contents/MacOS/SecurityAgent";
static NSString *const onePassword = @"/Applications/1Password.app/Contents/MacOS/1Password";

@interface Dialog : NSObject
@property NSString *identifier;
@property NSString *owner;
@property id window;
@property id passwordField;
@property NSMutableArray<NSString *> *text;
@property NSMutableArray<NSString *> *labels;
@property NSMutableArray *buttons;
@end

@implementation Dialog
@end

static NSArray<Dialog *> *shown;

static id attribute(id element, NSString *name) {
    CFTypeRef value = NULL;
    AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, (__bridge CFStringRef)name, &value);
    return CFBridgingRelease(value);
}

static NSString *string(id element, NSString *name) {
    id value = attribute(element, name);
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static void collect(id element, Dialog *dialog, int depth, int *visited) {
    for (id child in attribute(element, @"AXChildren")) {
        if (depth > 40 || ++*visited > 400) return;

        NSString *role = string(child, @"AXRole");
        if ([role isEqual:@"AXButton"]) {
            NSString *title = string(child, @"AXTitle");
            NSString *label = title.length > 0 ? title : string(child, @"AXDescription");
            if (label.length == 0 || [label isEqual:@"Help"]) continue;
            [dialog.labels addObject:label];
            [dialog.buttons addObject:child];
        } else if ([role isEqual:@"AXStaticText"]) {
            [dialog.text addObject:string(child, @"AXValue")];
        } else if ([string(child, @"AXSubrole") isEqual:@"AXSecureTextField"]) {
            dialog.passwordField = child;
        } else {
            collect(child, dialog, depth + 1, visited);
        }
    }
}

static Dialog *readWindow(id window, NSString *owner) {
    if (![string(window, @"AXRole") isEqual:@"AXWindow"]) return nil;
    if (owner == onePassword && ![string(window, @"AXTitle") isEqual:@"1Password"]) return nil;

    Dialog *dialog = [Dialog new];
    dialog.owner = owner;
    dialog.window = window;
    dialog.text = [NSMutableArray new];
    dialog.labels = [NSMutableArray new];
    dialog.buttons = [NSMutableArray new];
    int visited = 0;
    collect(window, dialog, 0, &visited);

    if (owner == onePassword) {
        NSUInteger cancel = [dialog.labels indexOfObject:@"Cancel"];
        NSUInteger authorize = [dialog.labels indexOfObject:@"Authorize"];
        if (cancel == NSNotFound || authorize == NSNotFound || dialog.passwordField || dialog.text.count < 2) return nil;

        NSString *title = dialog.text[0];
        [dialog.text removeObjectAtIndex:0];
        dialog.text = [@[ title, [dialog.text componentsJoinedByString:@""] ] mutableCopy];
        dialog.buttons = [@[ dialog.buttons[cancel], dialog.buttons[authorize] ] mutableCopy];
        dialog.labels = [@[ @"Cancel", @"Authorize" ] mutableCopy];
    }

    [dialog.text filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *line, id _) {
        return line.length > 0 && ![line hasSuffix:@":"];
    }]];
    BOOL opensSomethingElse = [dialog.labels indexOfObjectPassingTest:^BOOL(NSString *label, NSUInteger _, BOOL *__) {
        return [label hasSuffix:@"…"] || [label containsString:@"System Settings"];
    }] != NSNotFound;
    return dialog.labels.count > 0 && dialog.labels.count < 6 && !opensSomethingElse ? dialog : nil;
}

static NSDictionary<NSNumber *, NSString *> *owners(void) {
    NSMutableDictionary *found = [NSMutableDictionary new];
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    for (NSDictionary *window in windows) {
        NSNumber *pid = window[(id)kCGWindowOwnerPID];
        char buffer[PROC_PIDPATHINFO_MAXSIZE] = {0};
        proc_pidpath(pid.intValue, buffer, sizeof buffer);
        NSString *path = @(buffer);

        if ([path isEqual:notificationCenter]) found[pid] = notificationCenter;
        if ([path isEqual:securityAgent]) found[pid] = securityAgent;
        if ([path isEqual:onePassword] && [window[(id)kCGWindowLayer] intValue] > 0) found[pid] = onePassword;
    }
    return found;
}

// 1Password only describes its windows while this is on, and starts over each time it is set.
static void describeOnePassword(NSDictionary<NSNumber *, NSString *> *owners) {
    static NSNumber *described;
    NSNumber *prompting = [owners allKeysForObject:onePassword].firstObject;
    if (prompting == described || [prompting isEqual:described]) return;

    id app = CFBridgingRelease(AXUIElementCreateApplication((prompting ?: described).intValue));
    AXUIElementSetAttributeValue((__bridge AXUIElementRef)app, CFSTR("AXManualAccessibility"), prompting ? kCFBooleanTrue : kCFBooleanFalse);
    described = prompting;
}

static NSArray<Dialog *> *readDialogs(void) {
    NSDictionary<NSNumber *, NSString *> *found = owners();
    describeOnePassword(found);

    NSMutableArray<Dialog *> *dialogs = [NSMutableArray new];
    for (NSNumber *pid in found) {
        id app = CFBridgingRelease(AXUIElementCreateApplication(pid.intValue));
        AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)app, 1);
        for (id window in attribute(app, @"AXWindows")) {
            Dialog *dialog = readWindow(window, found[pid]);
            if (!dialog) continue;

            NSUInteger known = [shown indexOfObjectPassingTest:^BOOL(Dialog *old, NSUInteger _, BOOL *__) {
                return CFEqual((__bridge CFTypeRef)old.window, (__bridge CFTypeRef)window) && [old.text isEqual:dialog.text] && [old.labels isEqual:dialog.labels];
            }];
            dialog.identifier = known < shown.count ? shown[known].identifier : NSUUID.UUID.UUIDString;
            [dialogs addObject:dialog];
        }
    }
    return dialogs;
}

static BOOL isLocked(void) {
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return [session[@"CGSSessionScreenIsLocked"] boolValue];
}

char *approvals_read(void) {
    @autoreleasepool {
        shown = readDialogs();

        NSMutableArray *dialogs = [NSMutableArray new];
        for (Dialog *dialog in shown) {
            [dialogs addObject:@{ @"id" : dialog.identifier, @"text" : dialog.text, @"buttons" : dialog.labels, @"needsPassword" : @((BOOL)(dialog.passwordField != nil)) }];
        }
        NSDictionary *state = @{ @"trusted" : @((BOOL)AXIsProcessTrusted()), @"locked" : @(isLocked()), @"dialogs" : dialogs };
        NSData *json = [NSJSONSerialization dataWithJSONObject:state options:NSJSONWritingSortedKeys error:nil];
        return strndup(json.bytes, json.length);
    }
}

const char *approvals_answer(const char *identifier, const char *label, const char *password) {
    @autoreleasepool {
        shown = readDialogs();
        NSUInteger index = [shown indexOfObjectPassingTest:^BOOL(Dialog *dialog, NSUInteger _, BOOL *__) { return [dialog.identifier isEqual:@(identifier)]; }];
        if (index == NSNotFound) return "gone";

        Dialog *dialog = shown[index];
        NSUInteger button = [dialog.labels indexOfObject:@(label)];
        if (button == NSNotFound) return "gone";

        if (password[0] != 0) {
            if (dialog.owner != securityAgent || !dialog.passwordField) return "failed";
            if (AXUIElementSetAttributeValue((__bridge AXUIElementRef)dialog.passwordField, kAXValueAttribute, (__bridge CFStringRef)@(password)) != kAXErrorSuccess) return "failed";
            usleep(300000);
        }

        AXUIElementRef target = (__bridge AXUIElementRef)dialog.buttons[button];
        if (AXUIElementPerformAction(target, kAXPressAction) != kAXErrorSuccess) return "failed";

        for (int tenths = 0; tenths < 100; tenths++) {
            usleep(100000);
            CFTypeRef role = NULL;
            AXError error = AXUIElementCopyAttributeValue((__bridge AXUIElementRef)dialog.window, kAXRoleAttribute, &role);
            if (role) CFRelease(role);
            if (error == kAXErrorInvalidUIElement || error == kAXErrorCannotComplete) return "done";
            if (tenths > 10 && password[0] != 0 && [attribute(dialog.buttons[button], @"AXEnabled") boolValue]) return "rejected";
        }
        return "failed";
    }
}

void approvals_request_access(void) {
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{ (__bridge id)kAXTrustedCheckOptionPrompt : @YES });
}
