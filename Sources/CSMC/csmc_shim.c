#include "CSMC.h"
#include <string.h>
#include <math.h>

typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;
typedef struct __IOHIDServiceClient *IOHIDServiceClientRef;
typedef struct __IOHIDEvent *IOHIDEventRef;

extern IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
extern void IOHIDEventSystemClientSetMatching(IOHIDEventSystemClientRef client, CFDictionaryRef match);
extern CFArrayRef IOHIDEventSystemClientCopyServices(IOHIDEventSystemClientRef client);
extern CFTypeRef IOHIDServiceClientCopyProperty(IOHIDServiceClientRef service, CFStringRef key);
extern IOHIDEventRef IOHIDServiceClientCopyEvent(IOHIDServiceClientRef service, int64_t type, int32_t options, int64_t timeout);
extern double IOHIDEventGetFloatValue(IOHIDEventRef event, int32_t field);

static const int64_t kHIDEventTypeTemp = 15;
static const int32_t kHIDEventFieldTempLevel = (15 << 16);

size_t csmc_read_hid_temperatures(CSMC_HIDTempSample *outSamples, size_t maxSamples) {
    if (!outSamples || maxSamples == 0) {
        return 0;
    }

    IOHIDEventSystemClientRef client = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (!client) {
        return 0;
    }

    int page = 0xff00;
    int usage = 5;
    CFNumberRef pageNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &page);
    CFNumberRef usageNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &usage);

    const void *keys[2] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
    const void *values[2] = { pageNum, usageNum };
    CFDictionaryRef match = CFDictionaryCreate(
        kCFAllocatorDefault,
        keys,
        values,
        2,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );

    if (pageNum) CFRelease(pageNum);
    if (usageNum) CFRelease(usageNum);

    if (!match) {
        CFRelease(client);
        return 0;
    }

    IOHIDEventSystemClientSetMatching(client, match);
    CFRelease(match);

    CFArrayRef services = IOHIDEventSystemClientCopyServices(client);
    if (!services) {
        CFRelease(client);
        return 0;
    }

    CFIndex count = CFArrayGetCount(services);
    size_t written = 0;

    for (CFIndex i = 0; i < count && written < maxSamples; i++) {
        IOHIDServiceClientRef service = (IOHIDServiceClientRef)CFArrayGetValueAtIndex(services, i);
        if (!service) continue;

        CFTypeRef nameRef = IOHIDServiceClientCopyProperty(service, CFSTR("Product"));
        if (!nameRef) continue;
        if (CFGetTypeID(nameRef) != CFStringGetTypeID()) {
            CFRelease(nameRef);
            continue;
        }

        char nameBuf[128];
        Boolean ok = CFStringGetCString((CFStringRef)nameRef, nameBuf, sizeof(nameBuf), kCFStringEncodingUTF8);
        CFRelease(nameRef);
        if (!ok || nameBuf[0] == '\0') continue;

        IOHIDEventRef event = IOHIDServiceClientCopyEvent(service, kHIDEventTypeTemp, 0, 0);
        if (!event) continue;

        double temp = IOHIDEventGetFloatValue(event, kHIDEventFieldTempLevel);
        CFRelease(event);

        if (isfinite(temp) && temp > 1.0 && temp < 125.0) {
            strncpy(outSamples[written].name, nameBuf, sizeof(outSamples[written].name) - 1);
            outSamples[written].name[sizeof(outSamples[written].name) - 1] = '\0';
            outSamples[written].celsius = temp;
            written++;
        }
    }

    CFRelease(services);
    CFRelease(client);
    return written;
}
