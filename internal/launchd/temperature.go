//go:build darwin

package launchd

// #cgo LDFLAGS: -framework CoreFoundation -framework IOKit
// #include <math.h>
// #include <CoreFoundation/CoreFoundation.h>
// #include <IOKit/hidsystem/IOHIDEventSystemClient.h>
// #include <IOKit/hidsystem/IOHIDServiceClient.h>
//
// // Apple has no public call for the temperature, and powermetrics leaves it out on Apple silicon.
// extern IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
// extern void IOHIDEventSystemClientSetMatching(IOHIDEventSystemClientRef client, CFDictionaryRef matching);
// extern CFTypeRef IOHIDServiceClientCopyEvent(IOHIDServiceClientRef service, int64_t type, int32_t options, int64_t timestamp);
// extern double IOHIDEventGetFloatValue(CFTypeRef event, int32_t field);
//
// static double hottestDieSensor(void) {
// 	const int page = 0xff00, usage = 5;
// 	const int64_t temperature = 15;
// 	const void *keys[] = {CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage")};
// 	const void *values[] = {CFNumberCreate(NULL, kCFNumberIntType, &page), CFNumberCreate(NULL, kCFNumberIntType, &usage)};
// 	CFDictionaryRef matching = CFDictionaryCreate(NULL, keys, values, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
// 	IOHIDEventSystemClientRef client = IOHIDEventSystemClientCreate(NULL);
// 	IOHIDEventSystemClientSetMatching(client, matching);
// 	CFArrayRef services = IOHIDEventSystemClientCopyServices(client);
//
// 	double hottest = NAN;
// 	for (CFIndex i = 0; services && i < CFArrayGetCount(services); i++) {
// 		IOHIDServiceClientRef service = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(services, i);
// 		CFTypeRef name = IOHIDServiceClientCopyProperty(service, CFSTR("Product"));
// 		if (name && CFGetTypeID(name) == CFStringGetTypeID() && CFStringFind(name, CFSTR("tdie"), 0).location != kCFNotFound) {
// 			CFTypeRef event = IOHIDServiceClientCopyEvent(service, temperature, 0, 0);
// 			if (event) {
// 				hottest = fmax(hottest, IOHIDEventGetFloatValue(event, temperature << 16));
// 				CFRelease(event);
// 			}
// 		}
// 		if (name) CFRelease(name);
// 	}
//
// 	if (services) CFRelease(services);
// 	CFRelease(client);
// 	CFRelease(matching);
// 	CFRelease(values[0]);
// 	CFRelease(values[1]);
// 	return hottest;
// }
import "C"

import "math"

func processorTemperature() *float64 {
	hottest := float64(C.hottestDieSensor())
	if math.IsNaN(hottest) {
		return nil
	}
	return new(math.Round(hottest*10) / 10)
}
