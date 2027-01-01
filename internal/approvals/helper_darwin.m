#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <libproc.h>
#import "helper_darwin.h"

static NSString *const notificationCenter = @"/System/Library/CoreServices/UserNotificationCenter.app/Contents/MacOS/UserNotificationCenter";
static NSString *const downloadWarning = @"/System/Library/CoreServices/CoreServicesUIAgent.app/Contents/MacOS/CoreServicesUIAgent";
static NSString *const settingsWarning = @"/System/Library/PrivateFrameworks/UniversalAccess.framework/Versions/A/Resources/universalAccessAuthWarn.app/Contents/MacOS/universalAccessAuthWarn";
static NSString *const securityAgent = @"/System/Library/Frameworks/Security.framework/Versions/A/MachServices/SecurityAgent.bundle/Contents/MacOS/SecurityAgent";
static NSString *const localAuthentication = @"/System/Library/Frameworks/LocalAuthentication.framework/Support/coreautha.bundle/Contents/MacOS/coreautha";
static NSString *const systemSettings = @"/System/Applications/System Settings.app/Contents/MacOS/System Settings";
static NSString *const settingsPages = @"/System/Library/ExtensionKit/Extensions/";
static NSString *const onePassword = @"/Applications/1Password.app/Contents/MacOS/1Password";

static NSString *const openSettings = @"Open System Settings";
static NSString *const allowInSettings = @"Allow in System Settings";

@interface Dialog : NSObject
@property NSString *identifier;
@property NSString *windowIdentifier;
@property NSString *owner;
@property NSString *app;
@property id window;
@property id passwordField;
@property BOOL hasOtherControls;
@property BOOL hasForeignParts;
@property BOOL showsProgress;
@property NSMutableArray<NSString *> *text;
@property NSMutableArray<NSString *> *labels;
@property NSMutableArray *buttons;
@property NSMutableArray *lines;
@end

@implementation Dialog
@end

static NSArray<Dialog *> *shown;

static id attribute(id element, NSString *name) {
    CFTypeRef value = NULL;
    AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, (__bridge CFStringRef)name, &value);
    return CFBridgingRelease(value);
}

// The JSON encoder refuses broken UTF-16, which another app can put in its window.
static NSString *string(id element, NSString *name) {
    id value = attribute(element, name);
    if (![value isKindOfClass:NSString.class]) return @"";
    return [[NSString alloc] initWithData:[value dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES] encoding:NSUTF8StringEncoding] ?: @"";
}

static BOOL isOn(id element, NSString *name) {
    id value = attribute(element, name);
    return [value isKindOfClass:NSNumber.class] && [value boolValue];
}

static NSArray *elements(id element, NSString *name) {
    id value = attribute(element, name);
    if (![value isKindOfClass:NSArray.class]) return @[];
    return [value filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id item, id _) {
        return CFGetTypeID((__bridge CFTypeRef)item) == AXUIElementGetTypeID();
    }]];
}

static pid_t processOf(id element) {
    pid_t pid = 0;
    AXUIElementGetPid((__bridge AXUIElementRef)element, &pid);
    return pid;
}

static NSString *programOf(pid_t pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    return proc_pidpath(pid, path, sizeof path) > 0 ? @(path) : nil;
}

static CGPoint positionOf(id element) {
    CGPoint position = CGPointZero;
    CFTypeRef value = NULL;
    AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, kAXPositionAttribute, &value);
    if (value && CFGetTypeID(value) == AXValueGetTypeID()) AXValueGetValue(value, kAXValueTypeCGPoint, &position);
    if (value) CFRelease(value);
    return position;
}

// Accessibility lists a dialog's title last, and often OK before the Cancel on its left.
static NSMutableArray *sortedAsShown(NSArray *values, NSArray *shownElements) {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray new];
    for (NSUInteger index = 0; index < values.count; index++) {
        CGPoint position = positionOf(shownElements[index]);
        [items addObject:@{ @"value" : values[index], @"x" : @(position.x), @"y" : @(position.y) }];
    }
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL isSameRow = fabs([a[@"y"] doubleValue] - [b[@"y"] doubleValue]) < 10;
        return isSameRow ? [a[@"x"] compare:b[@"x"]] : [a[@"y"] compare:b[@"y"]];
    }];
    return [[items valueForKey:@"value"] mutableCopy];
}

static BOOL press(id element) {
    AXError error = AXUIElementPerformAction((__bridge AXUIElementRef)element, kAXPressAction);
    return error == kAXErrorSuccess || error == kAXErrorCannotComplete;
}

static BOOL showsOnlyDialogs(NSString *owner) {
    return [@[ notificationCenter, downloadWarning, settingsWarning, securityAgent, localAuthentication ] containsObject:owner];
}

// Other apps' password fields are never offered: any app can draw one.
static BOOL takesPassword(Dialog *dialog) {
    if ([dialog.owner isEqual:systemSettings]) return [dialog.labels containsObject:@"Modify Settings"] && [programOf(processOf(dialog.passwordField)) hasPrefix:settingsPages];
    return [@[ securityAgent, localAuthentication ] containsObject:dialog.owner];
}

static void collect(id element, Dialog *dialog, int depth, int *visited) {
    for (id child in elements(element, @"AXChildren")) {
        if (depth > 40 || ++*visited > 400) return;
        if (processOf(child) != processOf(dialog.window)) dialog.hasForeignParts = YES;

        NSString *role = string(child, @"AXRole");
        if ([role isEqual:@"AXButton"]) {
            NSString *title = string(child, @"AXTitle");
            NSString *label = title.length > 0 ? title : string(child, @"AXDescription");
            if (label.length == 0 || [label isEqual:@"Help"]) continue;
            [dialog.labels addObject:[dialog.owner isEqual:settingsWarning] && [label isEqual:openSettings] ? allowInSettings : label];
            [dialog.buttons addObject:child];
        } else if ([role isEqual:@"AXStaticText"]) {
            [dialog.text addObject:string(child, @"AXValue")];
            [dialog.lines addObject:child];
        } else if ([role isEqual:@"AXCheckBox"]) {
            NSString *title = string(child, @"AXTitle");
            [dialog.text addObject:[isOn(child, @"AXValue") ? @"☑ " : @"☐ " stringByAppendingString:title.length > 0 ? title : string(child, @"AXDescription")]];
            [dialog.lines addObject:child];
        } else if ([string(child, @"AXSubrole") isEqual:@"AXSecureTextField"]) {
            dialog.passwordField = child;
        } else {
            if (![@[ @"AXGroup", @"AXImage" ] containsObject:role]) dialog.hasOtherControls = YES;
            if ([role isEqual:@"AXProgressIndicator"]) dialog.showsProgress = YES;
            collect(child, dialog, depth + 1, visited);
        }
    }
}

static Dialog *readWindow(id window, NSString *owner) {
    BOOL isOnePassword = [owner isEqual:onePassword] && [string(window, @"AXTitle") isEqual:@"1Password"];
    BOOL isDialog = [string(window, @"AXRole") isEqual:@"AXSheet"] || [@[ @"AXDialog", @"AXSystemDialog" ] containsObject:string(window, @"AXSubrole")];
    if (!showsOnlyDialogs(owner) && !isOnePassword && !isDialog) return nil;

    Dialog *dialog = [Dialog new];
    dialog.owner = owner;
    dialog.window = window;
    dialog.text = [NSMutableArray new];
    dialog.labels = [NSMutableArray new];
    dialog.buttons = [NSMutableArray new];
    dialog.lines = [NSMutableArray new];
    int visited = 0;
    collect(window, dialog, 0, &visited);
    // An app can list the button of a macOS dialog as its own, next to harmless words. Only System Settings is really made of several processes.
    if (dialog.hasForeignParts && ![owner isEqual:systemSettings]) return nil;
    if (dialog.showsProgress && [owner isEqual:downloadWarning]) return nil;

    if (isOnePassword) {
        NSUInteger cancel = [dialog.labels indexOfObject:@"Cancel"];
        NSUInteger authorize = [dialog.labels indexOfObject:@"Authorize"];
        if (cancel == NSNotFound || authorize == NSNotFound || dialog.passwordField || dialog.text.count < 2) return nil;

        NSString *title = dialog.text[0];
        [dialog.text removeObjectAtIndex:0];
        dialog.text = [@[ title, [dialog.text componentsJoinedByString:@""] ] mutableCopy];
        dialog.buttons = [@[ dialog.buttons[cancel], dialog.buttons[authorize] ] mutableCopy];
        dialog.labels = [@[ @"Cancel", @"Authorize" ] mutableCopy];
    } else if (dialog.passwordField ? !takesPassword(dialog) : dialog.hasOtherControls && !showsOnlyDialogs(owner)) {
        return nil;
    } else {
        dialog.text = sortedAsShown(dialog.text, dialog.lines);
        dialog.labels = sortedAsShown(dialog.labels, dialog.buttons);
        dialog.buttons = sortedAsShown(dialog.buttons, dialog.buttons);
    }

    [dialog.text filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *line, id _) {
        return line.length > 0 && ![line isEqual:@"Password:"];
    }]];
    if ([dialog.text componentsJoinedByString:@""].length > 10000) return nil;
    return dialog.text.count > 0 && dialog.labels.count > 0 && dialog.labels.count < 6 ? dialog : nil;
}

static NSArray<NSDictionary *> *windowsOnScreen(void) {
    return CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
}

static NSDictionary<NSNumber *, NSString *> *ownersOf(NSArray<NSDictionary *> *windows) {
    NSMutableDictionary *found = [NSMutableDictionary new];
    for (NSNumber *pid in [NSSet setWithArray:[windows valueForKey:(id)kCGWindowOwnerPID]]) found[pid] = programOf(pid.intValue);
    return found;
}

// 1Password only describes its windows while this is on, and starts over each time it is set.
static BOOL describeOnePassword(NSArray<NSDictionary *> *windows, NSDictionary<NSNumber *, NSString *> *owners) {
    static NSNumber *described;
    NSNumber *prompting = nil;
    for (NSDictionary *window in windows) {
        NSNumber *pid = window[(id)kCGWindowOwnerPID];
        if ([owners[pid] isEqual:onePassword] && [window[(id)kCGWindowLayer] intValue] > 0) prompting = pid;
    }
    if (prompting == described || [prompting isEqual:described]) return prompting != nil;

    id app = CFBridgingRelease(AXUIElementCreateApplication((prompting ?: described).intValue));
    AXUIElementSetAttributeValue((__bridge AXUIElementRef)app, CFSTR("AXManualAccessibility"), prompting ? kCFBooleanTrue : kCFBooleanFalse);
    described = prompting;
    return prompting != nil;
}

static NSArray<Dialog *> *readDialogs(void) {
    static NSSet *known;
    static NSDate *changedAt;
    NSArray<NSDictionary *> *windows = windowsOnScreen();
    NSDictionary<NSNumber *, NSString *> *owners = ownersOf(windows);
    BOOL isPrompting = describeOnePassword(windows, owners);

    NSSet *numbers = [NSSet setWithArray:[windows valueForKey:(id)kCGWindowNumber]];
    if (![numbers isEqual:known]) changedAt = NSDate.date;
    known = numbers;
    if (shown.count == 0 && !isPrompting && changedAt.timeIntervalSinceNow < -10) return @[];

    NSMutableArray<Dialog *> *dialogs = [NSMutableArray new];
    for (NSNumber *pid in owners) {
        id app = CFBridgingRelease(AXUIElementCreateApplication(pid.intValue));
        for (id window in elements(app, @"AXWindows")) {
            NSMutableArray *candidates = [NSMutableArray new];
            for (id child in showsOnlyDialogs(owners[pid]) ? @[] : elements(window, @"AXChildren")) {
                if ([string(child, @"AXRole") isEqual:@"AXSheet"]) [candidates addObject:child];
            }
            if (candidates.count == 0) [candidates addObject:window];

            for (id candidate in candidates) {
                Dialog *dialog = processOf(candidate) == pid.intValue ? readWindow(candidate, owners[pid]) : nil;
                if (!dialog) continue;

                NSUInteger previous = [shown indexOfObjectPassingTest:^BOOL(Dialog *old, NSUInteger _, BOOL *__) {
                    return CFEqual((__bridge CFTypeRef)old.window, (__bridge CFTypeRef)candidate);
                }];
                Dialog *old = previous < shown.count ? shown[previous] : nil;
                BOOL isUnchanged = [old.text isEqual:dialog.text] && [old.labels isEqual:dialog.labels];
                dialog.identifier = isUnchanged ? old.identifier : NSUUID.UUID.UUIDString;
                dialog.windowIdentifier = old.windowIdentifier ?: NSUUID.UUID.UUIDString;
                BOOL needsName = !showsOnlyDialogs(dialog.owner) && ![dialog.owner isEqual:onePassword];
                dialog.app = needsName ? [NSRunningApplication runningApplicationWithProcessIdentifier:pid.intValue].localizedName : nil;
                [dialogs addObject:dialog];
            }
        }
    }

    // Keeps a card from moving under a finger when another dialog opens.
    NSArray *order = [shown valueForKey:@"identifier"];
    [dialogs sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(Dialog *a, Dialog *b) {
        return [@([order indexOfObject:a.identifier]) compare:@([order indexOfObject:b.identifier])];
    }];
    return dialogs;
}

static BOOL isLocked(void) {
    NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    return [session[@"CGSSessionScreenIsLocked"] boolValue];
}

static long long usedAt(void) {
    return NSDate.date.timeIntervalSince1970 - CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState, kCGAnyInputEventType);
}

static BOOL isTrusted(void) {
    if (AXIsProcessTrusted()) return YES;
    // AXIsProcessTrusted keeps answering NO when access is given while the process runs.
    pid_t dock = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"].firstObject.processIdentifier;
    return string(CFBridgingRelease(AXUIElementCreateApplication(dock)), @"AXRole").length > 0;
}

char *approvals_read(void) {
    @autoreleasepool {
        shown = readDialogs();

        NSMutableArray *dialogs = [NSMutableArray new];
        for (Dialog *dialog in shown) {
            [dialogs addObject:@{ @"id" : dialog.identifier, @"window" : dialog.windowIdentifier, @"app" : dialog.app ?: @"", @"text" : dialog.text, @"buttons" : dialog.labels, @"needsPassword" : @((BOOL)(dialog.passwordField != nil)) }];
        }
        NSDictionary *state = @{ @"trusted" : @(isTrusted()), @"locked" : @(isLocked()), @"usedAt" : @(shown.count > 0 ? usedAt() : 0), @"dialogs" : dialogs };
        NSData *json = [NSJSONSerialization dataWithJSONObject:state options:NSJSONWritingSortedKeys error:nil];
        return strndup(json.bytes, json.length);
    }
}

static NSRunningApplication *runningSettings(void) {
    for (NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.systempreferences"]) {
        if ([programOf(app.processIdentifier) isEqual:systemSettings]) return app;
    }
    return nil;
}

// Without this, a page that was already open could have a switch with the same name.
static BOOL quitSettings(void) {
    [runningSettings() terminate];
    for (int tenths = 0; tenths < 30; tenths++) {
        if (!runningSettings()) return YES;
        usleep(100000);
    }
    return NO;
}

static void findSwitches(id element, NSString *identifier, NSMutableArray *found, int depth) {
    for (id child in elements(element, @"AXChildren")) {
        if ([string(child, @"AXIdentifier") isEqual:identifier]) [found addObject:child];
        else if (depth < 30) findSwitches(child, identifier, found, depth + 1);
    }
}

static BOOL turnOnInSettings(NSString *question) {
    NSUInteger start = [question rangeOfString:@"“"].location;
    NSUInteger end = [question rangeOfString:@"”" options:NSBackwardsSearch].location;
    if (start == NSNotFound || end == NSNotFound || end <= start) return NO;
    // The same app has a switch on several pages, and any program can turn to another page.
    NSString *wish = [question substringFromIndex:end];
    NSDictionary<NSString *, NSString *> *pages = @{ @"record" : @"Recording", @"keystrokes" : @"Input Monitoring", @"access your data" : @"Device Control and Data Access", @"accessibility" : @"Accessibility", @"remotely" : @"Remote Desktop" };
    NSString *page = nil;
    for (NSString *words in pages) page = [wish containsString:words] ? pages[words] : page;
    if (!page) return NO;
    NSString *identifier = [[question substringWithRange:NSMakeRange(start + 1, end - start - 1)] stringByAppendingString:@"_Toggle"];

    for (int tenths = 0; tenths < 120; tenths++) {
        usleep(100000);
        id app = CFBridgingRelease(AXUIElementCreateApplication(runningSettings().processIdentifier));
        NSMutableArray *switches = [NSMutableArray new];
        for (id window in elements(app, @"AXWindows")) {
            if ([string(window, @"AXTitle") containsString:page]) findSwitches(window, identifier, switches, 0);
        }
        if (switches.count == 0) continue;
        if (switches.count > 1) return NO;
        return isOn(switches[0], @"AXValue") || press(switches[0]);
    }
    return NO;
}

static const char *outcome(Dialog *dialog, id button, BOOL typed) {
    pid_t pid = processOf(dialog.window);
    BOOL wasChecked = NO;
    for (int tenths = 0; tenths < 100; tenths++) {
        usleep(100000);
        CFTypeRef role = NULL;
        AXError error = AXUIElementCopyAttributeValue((__bridge AXUIElementRef)dialog.window, kAXRoleAttribute, &role);
        if (role) CFRelease(role);
        if (error == kAXErrorInvalidUIElement || (kill(pid, 0) != 0 && errno == ESRCH)) return "done";
        if (error != kAXErrorSuccess) continue;

        if (typed) {
            // The button is off while the password is checked, except in coreautha, which only stays open.
            BOOL isEnabled = isOn(button, @"AXEnabled");
            wasChecked = wasChecked || !isEnabled;
            if (isEnabled && (wasChecked || tenths > 40)) return "rejected";
        } else if (tenths > 5) {
            Dialog *now = readWindow(dialog.window, dialog.owner);
            if (![now.text isEqual:dialog.text] || ![now.labels isEqual:dialog.labels]) return "done";
        }
    }
    return "failed";
}

const char *approvals_answer(const char *identifier, const char *label, const char *password) {
    @autoreleasepool {
        shown = readDialogs();
        NSUInteger index = [shown indexOfObjectPassingTest:^BOOL(Dialog *dialog, NSUInteger _, BOOL *__) { return [dialog.identifier isEqual:@(identifier)]; }];
        if (index == NSNotFound) return "gone";

        Dialog *dialog = shown[index];
        NSUInteger button = [dialog.labels indexOfObject:@(label)];
        if (button == NSNotFound) return "gone";

        BOOL typed = password[0] != 0;
        if (typed) {
            if (!dialog.passwordField || !takesPassword(dialog)) return "failed";
            if (AXUIElementSetAttributeValue((__bridge AXUIElementRef)dialog.passwordField, kAXValueAttribute, (__bridge CFStringRef)@(password)) != kAXErrorSuccess) return "failed";
            usleep(300000);
        }

        BOOL opensSettings = [dialog.labels[button] isEqual:allowInSettings] && [dialog.owner isEqual:settingsWarning];
        if (opensSettings && !quitSettings()) return "failed";
        if (!press(dialog.buttons[button])) return "failed";

        const char *result = outcome(dialog, dialog.buttons[button], typed);
        if (!opensSettings || strcmp(result, "done") != 0) return result;

        NSUInteger question = [dialog.text indexOfObjectPassingTest:^BOOL(NSString *line, NSUInteger _, BOOL *__) { return [line containsString:@"“"]; }];
        return question != NSNotFound && turnOnInSettings(dialog.text[question]) ? "done" : "failed";
    }
}

void approvals_request_access(void) {
    id everyApp = CFBridgingRelease(AXUIElementCreateSystemWide());
    AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)everyApp, 1);
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{ (__bridge id)kAXTrustedCheckOptionPrompt : @YES });
}
