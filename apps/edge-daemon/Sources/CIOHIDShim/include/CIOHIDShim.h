#ifndef CIOHIDSHIM_H
#define CIOHIDSHIM_H

#include <CoreFoundation/CoreFoundation.h>

// Private IOKit HID SPI used by Stats/smctemp/macmon to read SoC temperature
// sensors without root. Signatures are stable across macOS releases.
typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;
typedef struct __IOHIDServiceClient *IOHIDServiceClientRef;
typedef struct __IOHIDEvent *IOHIDEventRef;

IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
void IOHIDEventSystemClientSetMatching(IOHIDEventSystemClientRef client, CFDictionaryRef matching);
CFArrayRef IOHIDEventSystemClientCopyServices(IOHIDEventSystemClientRef client);
CFTypeRef IOHIDServiceClientCopyProperty(IOHIDServiceClientRef service, CFStringRef key);
IOHIDEventRef IOHIDServiceClientCopyEvent(IOHIDServiceClientRef service, int64_t type,
                                          int32_t options, int64_t timestamp);
double IOHIDEventGetFloatValue(IOHIDEventRef event, int32_t field);

// Release shims: CFRelease is unavailable in Swift but fine in C.
// Call these to satisfy the Create/Copy ownership rule for the private opaque types.
static inline void VardekReleaseHIDClient(IOHIDEventSystemClientRef client) {
    if (client) CFRelease((CFTypeRef)client);
}
static inline void VardekReleaseHIDEvent(IOHIDEventRef event) {
    if (event) CFRelease((CFTypeRef)event);
}

#define kVardekHIDEventTypeTemperature 15
#define kVardekHIDTemperatureField (15 << 16)
#define kVardekHIDUsagePageAppleVendor 0xff00
#define kVardekHIDUsageTemperatureSensor 5

#endif
