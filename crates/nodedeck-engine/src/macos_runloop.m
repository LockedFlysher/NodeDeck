#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdint.h>
#import <string.h>

static atomic_bool g_nd_runloop_running = false;

/// Starts a background-accessory AppKit runloop on the main thread so Cocoa APIs
/// (NSWindow privacy curtain, CGVirtualDisplay, NSScreen, Carbon hotkey events)
/// execute cleanly without showing a Dock icon.
void nd_macos_runloop_run(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        atomic_store(&g_nd_runloop_running, true);
        [app run];
        atomic_store(&g_nd_runloop_running, false);
    }
}

/// Stops the AppKit runloop cleanly from any thread and posts a wake-up event
/// so `[NSApp run]` exits immediately.
void nd_macos_runloop_stop(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (NSApp != nil) {
                [NSApp stop:nil];
                NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                                   location:NSMakePoint(0, 0)
                                              modifierFlags:0
                                                  timestamp:0
                                               windowNumber:0
                                                    context:nil
                                                    subtype:0
                                                      data1:0
                                                      data2:0];
                if (wake != nil) {
                    [NSApp postEvent:wake atStart:YES];
                }
            }
        }
    });
}

bool nd_macos_runloop_is_running(void) {
    return atomic_load(&g_nd_runloop_running);
}

bool nd_macos_check_screen_recording(void) {
    return CGPreflightScreenCaptureAccess();
}

bool nd_macos_request_screen_recording(void) {
    return CGRequestScreenCaptureAccess();
}

bool nd_macos_check_accessibility(void) {
    return AXIsProcessTrusted();
}

void nd_macos_request_accessibility(void) {
    @autoreleasepool {
        NSDictionary *opts = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES };
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    }
}

/// Safely reads `NSScreen.localizedName` for `display_id` into `out_buf`.
/// Avoids deadlocking `dispatch_sync(dispatch_get_main_queue())` when called from
/// a non-main thread without an active AppKit runloop (e.g. unit tests).
int32_t nd_macos_display_name(uint32_t display_id, char *out_buf, size_t buf_len) {
    if (out_buf == NULL || buf_len == 0) {
        return 0;
    }
    out_buf[0] = '\0';

    __block NSString *foundName = nil;
    void (^lookup)(void) = ^{
        @autoreleasepool {
            for (NSScreen *screen in [NSScreen screens]) {
                NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
                if (num != nil && num.unsignedIntValue == display_id) {
                    foundName = screen.localizedName;
                    break;
                }
            }
        }
    };

    if ([NSThread isMainThread]) {
        lookup();
    } else if (atomic_load(&g_nd_runloop_running)) {
        dispatch_sync(dispatch_get_main_queue(), lookup);
    } else {
        return 0;
    }

    if (foundName == nil || foundName.length == 0) {
        return 0;
    }
    const char *utf8 = [foundName UTF8String];
    if (utf8 == NULL) {
        return 0;
    }
    size_t len = strlen(utf8);
    if (len >= buf_len) {
        len = buf_len - 1;
    }
    memcpy(out_buf, utf8, len);
    out_buf[len] = '\0';
    return (int32_t)len;
}
