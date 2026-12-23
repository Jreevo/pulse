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
static CFMutableArrayRef sDieSensors = NULL;   // only the "PMU tdie*" services, found once

// Finding the die sensors means asking ~100 HID services for their name, which is the expensive
// part. Do it once and keep just the matching services; reads then touch only those.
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

    sDieSensors = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    CFArrayRef services = IOHIDEventSystemClientCopyServices(sClient);
    if (!services) return;
    CFIndex count = CFArrayGetCount(services);
    for (CFIndex i = 0; i < count; i++) {
        HIDService svc = CFArrayGetValueAtIndex(services, i);
        CFStringRef name = IOHIDServiceClientCopyProperty(svc, CFSTR("Product"));
        if (!name) continue;
        if (CFStringFind(name, CFSTR("tdie"), 0).location != kCFNotFound) {
            CFArrayAppendValue(sDieSensors, svc);
        }
        CFRelease(name);
    }
    CFRelease(services);
}

// Each sensor read is an IPC round trip (~0.7 ms) and an M-series chip exposes dozens of die sensors
// (42 on an M5 Max) that all sit within ~2°C of each other. Averaging an evenly spaced sample of a few
// tracks the full average to well under a degree for a fraction of the cost.
#define kSampleCount 6

// Returns how many sensors answered; `samples` receives how many were asked.
static int sample(double *sum, double *hottest, CFIndex *samples) {
    setup();
    *sum = 0; *hottest = -1; *samples = 0;
    if (!sDieSensors) return 0;
    CFIndex count = CFArrayGetCount(sDieSensors);
    *samples = count < kSampleCount ? count : kSampleCount;
    int n = 0;
    for (CFIndex k = 0; k < *samples; k++) {
        CFIndex i = k * count / *samples;
        HIDEvent ev = IOHIDServiceClientCopyEvent(CFArrayGetValueAtIndex(sDieSensors, i), kTemperatureEventType, 0, 0);
        if (!ev) continue;
        double t = IOHIDEventGetFloatValue(ev, kTemperatureField);
        CFRelease(ev);
        if (t > 0 && t < 130) { *sum += t; n++; if (t > *hottest) *hottest = t; }
    }
    return n;
}

double pulse_cpu_temperature(void) {
    double sum, hottest; CFIndex samples;
    int n = sample(&sum, &hottest, &samples);
    return n > 0 ? sum / n : -1;
}

double pulse_cpu_temperature_hottest(void) {
    double sum, hottest; CFIndex samples;
    int n = sample(&sum, &hottest, &samples);
    return n > 0 && n * 2 >= samples ? hottest : -1;
}
