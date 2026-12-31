#ifndef CIOAVSHIM_H
#define CIOAVSHIM_H

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

// Private IOAVService SPI used by DDC utilities (m1ddc, MonitorControl,
// BetterDisplay) to read/write DDC/CI over the DisplayPort Alt Mode path on
// Apple Silicon — the old IOI2C* kernel calls used on Intel Macs don't exist
// here. Signatures are stable across macOS releases but undocumented; not
// usable in an App Store build, fine for Vardek's notarized-DMG distribution.
typedef CFTypeRef IOAVServiceRef;

IOAVServiceRef IOAVServiceCreate(CFAllocatorRef allocator);
IOAVServiceRef IOAVServiceCreateWithService(CFAllocatorRef allocator, io_service_t service);
IOReturn IOAVServiceReadI2C(IOAVServiceRef service, uint32_t chipAddress, uint32_t offset,
                             void *outputBuffer, uint32_t outputBufferSize);
IOReturn IOAVServiceWriteI2C(IOAVServiceRef service, uint32_t chipAddress, uint32_t dataAddress,
                              void *inputBuffer, uint32_t inputBufferSize);

// Release shim: CFRelease is unavailable in Swift but fine in C.
static inline void VardekReleaseAVService(IOAVServiceRef service) {
    if (service) CFRelease(service);
}

#endif
