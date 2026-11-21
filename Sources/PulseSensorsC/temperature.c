#include "PulseSensorsC.h"
#include <CoreFoundation/CoreFoundation.h>

// Private IOKit HID symbols (exported by IOKit, not in public headers).
typedef CFTypeRef HIDClient;
typedef CFTypeRef HIDService;
typedef CFTypeRef HIDEvent;
extern HIDClient IOHIDEventSystemClientCreate(CFAllocatorRef);
extern int IOHIDEventSystemClientSetMatching(HIDClient, CFDictionaryRef);
extern CFArrayRef IOHIDEventSystemClientCopyServices(HIDClient);
extern HIDEvent IOHIDServiceClientCopyEvent(HIDService, int64_t, int32_t, int64_t);
extern CFTypeRef IOHIDServiceClientCopyProperty(HIDService, CFStringRef);
extern double IOHIDEventGetFloatValue(HIDEvent, int32_t);

#define kTemperatureEventType 15
#define kTemperatureField (15 << 16)

static HIDClient sClient = NULL;
static CFArrayRef sServices = NULL;

static void setup(void) {
    if (sClient) return;
    sClient = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (!sClient) return;
    int page = 0xff00, usage = 5;
    CFNumberRef p = CFNumberCreate(NULL, kCFNumberIntType, &page);
    CFNumberRef u = CFNumberCreate(NULL, kCFNumberIntType, &usage);
    const void *keys[] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
    const void *vals[] = { p, u };
    CFDictionaryRef match = CFDictionaryCreate(NULL, keys, vals, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    IOHIDEventSystemClientSetMatching(sClient, match);
    CFRelease(match); CFRelease(p); CFRelease(u);
    sServices = IOHIDEventSystemClientCopyServices(sClient);
}

double pulse_cpu_temperature(void) {
    setup();
    if (!sServices) return -1;
    double sum = 0; int n = 0;
    CFIndex count = CFArrayGetCount(sServices);
    for (CFIndex i = 0; i < count; i++) {
        HIDService svc = CFArrayGetValueAtIndex(sServices, i);
        CFStringRef name = IOHIDServiceClientCopyProperty(svc, CFSTR("Product"));
        if (!name) continue;
        Boolean isDie = CFStringFind(name, CFSTR("tdie"), 0).location != kCFNotFound;
        CFRelease(name);
        if (!isDie) continue;
        HIDEvent ev = IOHIDServiceClientCopyEvent(svc, kTemperatureEventType, 0, 0);
        if (!ev) continue;
        double t = IOHIDEventGetFloatValue(ev, kTemperatureField);
        CFRelease(ev);
        if (t > 0 && t < 130) { sum += t; n++; }
    }
    return n > 0 ? sum / n : -1;
}
