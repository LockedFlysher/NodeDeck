#include <CoreFoundation/CoreFoundation.h>

// On iOS, SystemConfiguration.framework does not export macOS-only SCNetworkInterface* symbols
// referenced by Rust's `netdev` crate when querying human-readable interface names.
// Providing safe empty-result shims avoids linker errors while keeping EasyTier fully functional.

CFArrayRef SCNetworkInterfaceCopyAll(void) {
    return CFArrayCreate(kCFAllocatorDefault, NULL, 0, &kCFTypeArrayCallBacks);
}

CFStringRef SCNetworkInterfaceGetBSDName(const void *interface) {
    (void)interface;
    return NULL;
}

CFStringRef SCNetworkInterfaceGetInterfaceType(const void *interface) {
    (void)interface;
    return NULL;
}

CFStringRef SCNetworkInterfaceGetLocalizedDisplayName(const void *interface) {
    (void)interface;
    return NULL;
}
