#import "NodeDeckDisplay.h"

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <stdatomic.h>

// MARK: - Private CoreGraphics Virtual Display Forward Declarations

@interface NDVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate;
@end

@interface NDVirtualDisplaySettings : NSObject
@property (nonatomic, copy) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface NDVirtualDisplayDescriptor : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@end

@interface NDVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end

// MARK: - Managed Virtual Display State

static id gVirtualDisplay = nil;
static uint32_t gVirtualDisplayID = 0;
static bool gVirtualDisplaySessionConfigured = false;
static unsigned int gDesiredLogicalW = 0;
static unsigned int gDesiredLogicalH = 0;
static unsigned int gDesiredMaxW = 0;
static unsigned int gDesiredMaxH = 0;
static double gDesiredHz = 60.0;
static bool gDesiredHiDPI = true;
static dispatch_queue_t gVirtualDisplayQueue = nil;
static NSMutableArray<NSWindow *> *gCurtainWindows = nil;
static _Atomic(bool) gCurtainActive = false;

static CGDisplayModeRef nd_vdisplay_copy_desired_mode(CGDirectDisplayID did) {
    unsigned int logicalW = 0, logicalH = 0, maxW = 0, maxH = 0;
    double hz = 60.0;
    bool hi_dpi = true;
    @synchronized([NSObject class]) {
        logicalW = gDesiredLogicalW;
        logicalH = gDesiredLogicalH;
        maxW = gDesiredMaxW;
        maxH = gDesiredMaxH;
        hz = gDesiredHz;
        hi_dpi = gDesiredHiDPI;
    }
    if (did == 0 || logicalW == 0 || logicalH == 0) {
        return NULL;
    }

    CFStringRef keys[] = { kCGDisplayShowDuplicateLowResolutionModes };
    CFTypeRef vals[] = { kCFBooleanTrue };
    CFDictionaryRef opts = CFDictionaryCreate(
        kCFAllocatorDefault,
        (const void **)keys,
        (const void **)vals,
        1,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    CFArrayRef allModes = CGDisplayCopyAllDisplayModes(did, opts);
    if (opts) CFRelease(opts);
    if (!allModes) {
        return NULL;
    }

    CFIndex cnt = CFArrayGetCount(allModes);
    CGDisplayModeRef exactBest = NULL;
    double exactHzDiff = 1e9;
    CGDisplayModeRef fallbackBest = NULL;
    size_t fallbackBestPixels = 0;

    for (CFIndex i = 0; i < cnt; i++) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(allModes, i);
        if (!m) continue;
        size_t mw = CGDisplayModeGetWidth(m);
        size_t mh = CGDisplayModeGetHeight(m);
        size_t pw = CGDisplayModeGetPixelWidth(m);
        size_t ph = CGDisplayModeGetPixelHeight(m);
        double mhz = CGDisplayModeGetRefreshRate(m);
        double diff = (mhz > 0.0) ? fabs(mhz - hz) : 0.0;

        if (mw == logicalW && mh == logicalH && pw == maxW && ph == maxH) {
            if (!exactBest || diff < exactHzDiff) {
                exactBest = m;
                exactHzDiff = diff;
            }
        } else if (mw == logicalW && mh == logicalH) {
            size_t pixels = pw * ph;
            if (!fallbackBest || (hi_dpi ? (pixels > fallbackBestPixels) : (pixels < fallbackBestPixels))) {
                fallbackBest = m;
                fallbackBestPixels = pixels;
            }
        }
    }
    CGDisplayModeRef chosen = exactBest ? exactBest : fallbackBest;
    if (chosen) {
        CGDisplayModeRetain(chosen);
    }
    CFRelease(allModes);
    return chosen;
}

static void nd_vdisplay_apply_desired_mode(CGDirectDisplayID did) {
    CGDisplayModeRef chosen = nd_vdisplay_copy_desired_mode(did);
    if (!chosen) return;
    CGDisplayConfigRef cfg = NULL;
    if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess && cfg != NULL) {
        CGConfigureDisplayWithDisplayMode(cfg, did, chosen, NULL);
        if (CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession) == kCGErrorSuccess) {
            @synchronized([NSObject class]) {
                gVirtualDisplaySessionConfigured = true;
            }
        }
    }
    CGDisplayModeRelease(chosen);
}

static dispatch_queue_t nd_vdisplay_queue(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gVirtualDisplayQueue = dispatch_queue_create("io.nodedeck.vdisplay", DISPATCH_QUEUE_SERIAL);
    });
    return gVirtualDisplayQueue;
}

bool nd_vdisplay_is_supported(void) {
    return NSClassFromString(@"CGVirtualDisplayDescriptor") != Nil &&
           NSClassFromString(@"CGVirtualDisplay") != Nil &&
           NSClassFromString(@"CGVirtualDisplaySettings") != Nil &&
           NSClassFromString(@"CGVirtualDisplayMode") != Nil;
}

uint32_t nd_vdisplay_current_id(void) {
    return gVirtualDisplayID;
}

void nd_vdisplay_destroy(void) {
    bool shouldRestoreSession = false;
    CGDirectDisplayID oldID = 0;
    @synchronized([NSObject class]) {
        @autoreleasepool {
            oldID = (CGDirectDisplayID)gVirtualDisplayID;
            shouldRestoreSession = gVirtualDisplaySessionConfigured && (gVirtualDisplay != nil || gVirtualDisplayID != 0);
            gVirtualDisplay = nil;
            gVirtualDisplayID = 0;
            gVirtualDisplaySessionConfigured = false;
        }
    }
    // Drain the virtual display's serial dispatch queue so any queued CoreGraphics
    // callbacks holding strong references to CGVirtualDisplay finish before restore.
    if (gVirtualDisplayQueue != nil) {
        dispatch_sync(gVirtualDisplayQueue, ^{});
    }
    if (oldID != 0) {
        usleep(120000);
        // Now that gVirtualDisplay is released, break any mirror set referencing oldID
        // and restore the physical built-in display to (0, 0) so WindowServer drops oldID.
        CGDirectDisplayID online[16];
        uint32_t onlineCount = 0;
        CGDirectDisplayID builtinID = kCGNullDirectDisplay;
        if (CGGetOnlineDisplayList(16, online, &onlineCount) == kCGErrorSuccess) {
            CGDisplayConfigRef cfg = NULL;
            if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess && cfg != NULL) {
                for (uint32_t i = 0; i < onlineCount; i++) {
                    CGConfigureDisplayMirrorOfDisplay(cfg, online[i], kCGNullDirectDisplay);
                    if (online[i] != oldID && CGDisplayIsBuiltin(online[i])) {
                        builtinID = online[i];
                    }
                }
                if (builtinID != kCGNullDirectDisplay) {
                    CGConfigureDisplayOrigin(cfg, builtinID, 0, 0);
                }
                CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
            }
        }
    }
    if (shouldRestoreSession) {
        // Release the kCGConfigureForSession overlay so WindowServer restores the permanent layout.
        CGRestorePermanentDisplayConfiguration();
    }
    if (oldID != 0) {
        // Wait up to 1.5s for WindowServer to drop oldID from the active display list
        // so callers (and immediate reconnects) observe the restored physical topology.
        for (int attempt = 0; attempt < 30; attempt++) {
            CGDirectDisplayID active[16];
            uint32_t count = 0;
            bool stillPresent = false;
            if (CGGetActiveDisplayList(16, active, &count) == kCGErrorSuccess) {
                for (uint32_t i = 0; i < count; i++) {
                    if (active[i] == oldID) {
                        stillPresent = true;
                        break;
                    }
                }
            }
            if (!stillPresent) {
                break;
            }
            usleep(50000);
        }
    }
}

uint32_t nd_vdisplay_create(
    const char *name,
    uint32_t width,
    uint32_t height,
    double refresh_rate,
    bool hi_dpi
) {
    if (!nd_vdisplay_is_supported()) {
        return 0;
    }

    uint32_t w = width >= 800 ? width : 1920;
    uint32_t h = height >= 600 ? height : 1200;
    double hz = (refresh_rate >= 24.0 && refresh_rate <= 240.0) ? refresh_rate : 60.0;

    // Destroy previous instance first so macOS cleanly tears down the old display ID
    // (including clearing any prior kCGConfigureForSession overlay).
    nd_vdisplay_destroy();

    @synchronized([NSObject class]) {
        @autoreleasepool {
            gVirtualDisplay = nil;
            gVirtualDisplayID = 0;

            Class descClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
            Class dispClass = NSClassFromString(@"CGVirtualDisplay");
            Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
            Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");

            NDVirtualDisplayDescriptor *desc = (NDVirtualDisplayDescriptor *)[[descClass alloc] init];
            if (!desc) return 0;

            NSString *displayName = (name && name[0] != '\0')
                ? [NSString stringWithUTF8String:name]
                : @"NodeDeck Virtual";

            // Smart HiDPI backing & logical mode mapping (Sidecar-grade Retina ergonomics):
            // - When hiDPI is requested with high-res physical pixels (e.g. iPad Pro 2388x1668, 2732x2048,
            //   or 4K 3840x2160), expose a 2x Retina logical mode (w/2 x h/2) backed by w x h physical
            //   pixels so UI/text scale matches Sidecar naturally instead of looking microscopic.
            // - When hiDPI is requested with logical desktop dimensions (e.g. 1440x900, 1920x1080, 1920x1200),
            //   allocate 2x backing (up to 7680x4320) with w x h as the primary Retina logical mode.
            unsigned int logicalW = (unsigned int)w;
            unsigned int logicalH = (unsigned int)h;
            unsigned int maxW = (unsigned int)w;
            unsigned int maxH = (unsigned int)h;
            if (hi_dpi) {
                if (w >= 2000 && h >= 1200) {
                    logicalW = ((unsigned int)(w / 2)) & ~1u;
                    logicalH = ((unsigned int)(h / 2)) & ~1u;
                    maxW = (unsigned int)w;
                    maxH = (unsigned int)h;
                } else {
                    logicalW = (unsigned int)w;
                    logicalH = (unsigned int)h;
                    maxW = (unsigned int)(w * 2);
                    maxH = (unsigned int)(h * 2);
                }
            }
            if (maxW > 7680) maxW = 7680;
            if (maxH > 4320) maxH = 4320;
            if (logicalW < 640) logicalW = 640;
            if (logicalH < 480) logicalH = 480;

            desc.name = displayName;
            desc.maxPixelsWide = maxW;
            desc.maxPixelsHigh = maxH;
            // ~110 PPI logical display size in millimeters (proportional to aspect ratio so cursor/DPI scale stays natural)
            double mmW = ((double)logicalW / 110.0) * 25.4;
            double mmH = ((double)logicalH / 110.0) * 25.4;
            desc.sizeInMillimeters = CGSizeMake(mmW, mmH);
            desc.vendorID = 0x4E44;    // "ND"
            desc.productID = 0x0001;
            desc.serialNum = 0x0001;
            desc.queue = nd_vdisplay_queue();
            // Standard sRGB chromaticity primaries
            desc.redPrimary = CGPointMake(0.6400, 0.3300);
            desc.greenPrimary = CGPointMake(0.3000, 0.6000);
            desc.bluePrimary = CGPointMake(0.1500, 0.0600);
            desc.whitePoint = CGPointMake(0.3127, 0.3290);

            NDVirtualDisplay *vdisp = [(NDVirtualDisplay *)[dispClass alloc] initWithDescriptor:desc];
            if (!vdisp) {
                return 0;
            }

            NSMutableArray *modes = [NSMutableArray array];
            NDVirtualDisplayMode *primaryMode = [(NDVirtualDisplayMode *)[modeClass alloc] initWithWidth:logicalW height:logicalH refreshRate:hz];
            if (primaryMode) {
                [modes addObject:primaryMode];
            }
            if (maxW != logicalW || maxH != logicalH) {
                NDVirtualDisplayMode *nativeMode = [(NDVirtualDisplayMode *)[modeClass alloc] initWithWidth:maxW height:maxH refreshRate:hz];
                if (nativeMode) {
                    [modes addObject:nativeMode];
                }
            }
            // Always include a safe 1920x1080@60 fallback mode if requested mode differs.
            if (logicalW != 1920 || logicalH != 1080) {
                NDVirtualDisplayMode *fallbackMode = [(NDVirtualDisplayMode *)[modeClass alloc] initWithWidth:1920 height:1080 refreshRate:60.0];
                if (fallbackMode) {
                    [modes addObject:fallbackMode];
                }
            }

            NDVirtualDisplaySettings *settings = (NDVirtualDisplaySettings *)[[settingsClass alloc] init];
            settings.hiDPI = hi_dpi ? 1 : 0;
            settings.modes = modes;

            BOOL ok = [vdisp applySettings:settings];
            if (!ok) {
                return 0;
            }

            CGDirectDisplayID did = vdisp.displayID;
            if (did == 0) {
                return 0;
            }

            gDesiredLogicalW = logicalW;
            gDesiredLogicalH = logicalH;
            gDesiredMaxW = maxW;
            gDesiredMaxH = maxH;
            gDesiredHz = hz;
            gDesiredHiDPI = hi_dpi;

            gVirtualDisplay = vdisp;
            gVirtualDisplayID = (uint32_t)did;
        }
        nd_vdisplay_apply_desired_mode((CGDirectDisplayID)gVirtualDisplayID);
        return gVirtualDisplayID;
    }
}

int32_t nd_vdisplay_position(
    uint32_t display_id,
    int32_t placement
) {
    if (display_id == 0) {
        return kCGErrorIllegalArgument;
    }
    CGDirectDisplayID targetID = (CGDirectDisplayID)display_id;

    // Discover all online displays (including displays temporarily hidden as mirror slaves)
    // so we can always locate the real physical main display even if macOS auto-mirrored the
    // newly created CGVirtualDisplay as the mirror master!
    CGDirectDisplayID online[16];
    uint32_t onlineCount = 0;
    CGDirectDisplayID anchorID = kCGNullDirectDisplay;
    if (CGGetOnlineDisplayList(16, online, &onlineCount) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < onlineCount; i++) {
            CGDirectDisplayID d = online[i];
            if (d == targetID) continue;
            if (CGDisplayIsBuiltin(d)) {
                anchorID = d;
                break;
            }
            if (anchorID == kCGNullDirectDisplay) {
                anchorID = d;
            }
        }
    }

    // If macOS auto-mirrored the virtual display (or promoted it to mirror master), break the
    // mirror set first and restore the physical display as primary at (0, 0).
    if (CGDisplayIsInMirrorSet(targetID) || targetID == CGMainDisplayID()) {
        CGDisplayConfigRef unmirrorCfg = NULL;
        if (CGBeginDisplayConfiguration(&unmirrorCfg) == kCGErrorSuccess && unmirrorCfg != NULL) {
            for (uint32_t i = 0; i < onlineCount; i++) {
                CGConfigureDisplayMirrorOfDisplay(unmirrorCfg, online[i], kCGNullDirectDisplay);
            }
            CGConfigureDisplayMirrorOfDisplay(unmirrorCfg, targetID, kCGNullDirectDisplay);
            if (anchorID != kCGNullDirectDisplay) {
                CGConfigureDisplayOrigin(unmirrorCfg, anchorID, 0, 0);
            }
            if (CGCompleteDisplayConfiguration(unmirrorCfg, kCGConfigureForSession) == kCGErrorSuccess) {
                @synchronized([NSObject class]) {
                    gVirtualDisplaySessionConfigured = true;
                }
                usleep(180000);
            }
        }
    }

    // Ensure the exact requested HiDPI / native mode is active once unmirrored.
    nd_vdisplay_apply_desired_mode(targetID);

    CGDirectDisplayID mainID = (anchorID != kCGNullDirectDisplay) ? anchorID : CGMainDisplayID();
    if (mainID == 0 || targetID == mainID) {
        return kCGErrorIllegalArgument;
    }

    CGRect mainBounds = CGDisplayBounds(mainID);
    CGRect virtBounds = CGDisplayBounds(targetID);
    if (virtBounds.size.width <= 0 || virtBounds.size.height <= 0) {
        return kCGErrorInvalidOperation;
    }

    int32_t x = 0;
    int32_t y = 0;
    switch (placement) {
        case NDDisplayPlacementLeft:
            x = (int32_t)llround(mainBounds.origin.x - virtBounds.size.width);
            y = (int32_t)llround(mainBounds.origin.y + (mainBounds.size.height - virtBounds.size.height) / 2.0);
            break;
        case NDDisplayPlacementTop:
            x = (int32_t)llround(mainBounds.origin.x + (mainBounds.size.width - virtBounds.size.width) / 2.0);
            y = (int32_t)llround(mainBounds.origin.y - virtBounds.size.height);
            break;
        case NDDisplayPlacementBottom:
            x = (int32_t)llround(mainBounds.origin.x + (mainBounds.size.width - virtBounds.size.width) / 2.0);
            y = (int32_t)llround(mainBounds.origin.y + mainBounds.size.height);
            break;
        case NDDisplayPlacementRight:
        default:
            x = (int32_t)llround(mainBounds.origin.x + mainBounds.size.width);
            y = (int32_t)llround(mainBounds.origin.y + (mainBounds.size.height - virtBounds.size.height) / 2.0);
            break;
    }

    CGDisplayConfigRef cfg = NULL;
    CGError err = CGBeginDisplayConfiguration(&cfg);
    if (err != kCGErrorSuccess || cfg == NULL) {
        return (int32_t)err;
    }

    // Explicitly detach from any mirror set so macOS treats it as an extended secondary display.
    CGConfigureDisplayMirrorOfDisplay(cfg, targetID, kCGNullDirectDisplay);
    err = CGConfigureDisplayOrigin(cfg, targetID, x, y);
    if (err != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(cfg);
        return (int32_t)err;
    }

    err = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
    if (err == kCGErrorSuccess) {
        @synchronized([NSObject class]) {
            gVirtualDisplaySessionConfigured = true;
        }
    }
    return (int32_t)err;
}

int32_t nd_vdisplay_mirror_primary(uint32_t display_id) {
    if (display_id == 0) {
        return kCGErrorIllegalArgument;
    }
    CGDirectDisplayID targetID = (CGDirectDisplayID)display_id;
    nd_vdisplay_apply_desired_mode(targetID);

    CGDirectDisplayID online[16];
    uint32_t onlineCount = 0;
    CGDirectDisplayID anchorID = kCGNullDirectDisplay;
    if (CGGetOnlineDisplayList(16, online, &onlineCount) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < onlineCount; i++) {
            CGDirectDisplayID d = online[i];
            if (d == targetID) continue;
            if (CGDisplayIsBuiltin(d)) {
                anchorID = d;
                break;
            }
            if (anchorID == kCGNullDirectDisplay) {
                anchorID = d;
            }
        }
    }
    if (anchorID == kCGNullDirectDisplay) {
        // Headless Mac: virtual display is already the only display.
        return kCGErrorSuccess;
    }

    CGDisplayConfigRef cfg = NULL;
    CGError err = CGBeginDisplayConfiguration(&cfg);
    if (err != kCGErrorSuccess || cfg == NULL) {
        return (int32_t)err;
    }

    // Make the virtual display the Mirror Master at its exact HiDPI mode inside one
    // kCGConfigureForSession transaction so CGRestorePermanentDisplayConfiguration()
    // unwinds everything cleanly on teardown.
    CGDisplayModeRef chosen = nd_vdisplay_copy_desired_mode(targetID);
    if (chosen) {
        CGConfigureDisplayWithDisplayMode(cfg, targetID, chosen, NULL);
    }
    CGConfigureDisplayMirrorOfDisplay(cfg, targetID, kCGNullDirectDisplay);
    CGConfigureDisplayMirrorOfDisplay(cfg, anchorID, targetID);
    err = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
    if (chosen) {
        CGDisplayModeRelease(chosen);
    }
    if (err == kCGErrorSuccess) {
        @synchronized([NSObject class]) {
            gVirtualDisplaySessionConfigured = true;
        }
        usleep(180000);
        if (!CGDisplayIsInMirrorSet(targetID)) {
            return (int32_t)kCGErrorFailure;
        }
    } else {
        CGCancelDisplayConfiguration(cfg);
    }
    return (int32_t)err;
}

// MARK: - DisplayServices Hardware Backlight Control

typedef int32_t (*DSGetBrightnessFn)(CGDirectDisplayID display, float *brightness);
typedef int32_t (*DSSetBrightnessFn)(CGDirectDisplayID display, float brightness);

static DSGetBrightnessFn gDSGetBrightness = NULL;
static DSSetBrightnessFn gDSSetBrightness = NULL;

static void nd_load_display_services(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen(
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
            RTLD_LAZY | RTLD_LOCAL
        );
        if (handle) {
            gDSGetBrightness = (DSGetBrightnessFn)dlsym(handle, "DisplayServicesGetBrightness");
            gDSSetBrightness = (DSSetBrightnessFn)dlsym(handle, "DisplayServicesSetBrightness");
        }
    });
}

int32_t nd_display_get_brightness(uint32_t display_id, float *out_brightness) {
    if (!out_brightness) return -1;
    nd_load_display_services();
    if (!gDSGetBrightness) return -2;
    return gDSGetBrightness((CGDirectDisplayID)display_id, out_brightness);
}

int32_t nd_display_set_brightness(uint32_t display_id, float brightness) {
    nd_load_display_services();
    if (!gDSSetBrightness) return -2;
    float clamped = brightness < 0.0f ? 0.0f : (brightness > 1.0f ? 1.0f : brightness);
    return gDSSetBrightness((CGDirectDisplayID)display_id, clamped);
}

// MARK: - Hardware Scan-Out Gamma LUT Blackout (ScreenCaptureKit-Safe)

int32_t nd_display_set_blackout_lut(uint32_t exclude_display_id) {
    CGDirectDisplayID online[16];
    uint32_t onlineCount = 0;
    if (CGGetOnlineDisplayList(16, online, &onlineCount) != kCGErrorSuccess || onlineCount == 0) {
        return 0;
    }
    int32_t blanked = 0;
    for (uint32_t i = 0; i < onlineCount; i++) {
        CGDirectDisplayID d = online[i];
        if (exclude_display_id != 0 && d == (CGDirectDisplayID)exclude_display_id) {
            continue;
        }
        // Apply pure-black scan-out LUT on the physical display.
        // ScreenCaptureKit captures the WindowServer framebuffer BEFORE the display hardware LUT,
        // so remote Sunshine streams remain 100% bright while the physical monitor turns pitch black.
        CGError err = CGSetDisplayTransferByFormula(d, 0.0f, 0.0f, 1.0f,
                                                       0.0f, 0.0f, 1.0f,
                                                       0.0f, 0.0f, 1.0f);
        if (err == kCGErrorSuccess) {
            blanked += 1;
        }
    }
    return blanked;
}

void nd_display_restore_lut(void) {
    CGDisplayRestoreColorSyncSettings();
}

// MARK: - Apple Silicon External Monitor DDC/CI Backlight Control (IOAVService)

typedef CFTypeRef (*IOAVServiceCreateFn)(CFAllocatorRef allocator);
typedef CFTypeRef (*IOAVServiceCreateWithServiceFn)(CFAllocatorRef allocator, io_service_t service);
typedef IOReturn (*IOAVServiceReadI2CFn)(CFTypeRef service, uint32_t chipAddress, uint32_t offset, void *outputBuffer, uint32_t outputBufferSize);
typedef IOReturn (*IOAVServiceWriteI2CFn)(CFTypeRef service, uint32_t chipAddress, uint32_t dataAddress, void *inputBuffer, uint32_t inputBufferSize);

static IOAVServiceCreateFn gIOAVServiceCreate = NULL;
static IOAVServiceCreateWithServiceFn gIOAVServiceCreateWithService = NULL;
static IOAVServiceReadI2CFn gIOAVServiceReadI2C = NULL;
static IOAVServiceWriteI2CFn gIOAVServiceWriteI2C = NULL;

static void nd_load_ioav_service(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL);
        if (handle) {
            gIOAVServiceCreate = (IOAVServiceCreateFn)dlsym(handle, "IOAVServiceCreate");
            gIOAVServiceCreateWithService = (IOAVServiceCreateWithServiceFn)dlsym(handle, "IOAVServiceCreateWithService");
            gIOAVServiceReadI2C = (IOAVServiceReadI2CFn)dlsym(handle, "IOAVServiceReadI2C");
            gIOAVServiceWriteI2C = (IOAVServiceWriteI2CFn)dlsym(handle, "IOAVServiceWriteI2C");
        }
    });
}

typedef struct {
    uint64_t entry_id;
    uint16_t brightness;
    bool use_default_service;
} NDDDCBackup;

#define ND_MAX_DDC_MONITORS 8
static NDDDCBackup gDDCBackups[ND_MAX_DDC_MONITORS];
static int32_t gDDCBackupCount = 0;

static bool nd_ddc_read_vcp10(CFTypeRef avService, uint16_t *outCur) {
    if (!avService || !gIOAVServiceWriteI2C || !gIOAVServiceReadI2C || !outCur) return false;
    uint8_t cmd[4];
    cmd[0] = 0x82;
    cmd[1] = 0x01;
    cmd[2] = 0x10; // VCP Brightness
    cmd[3] = (uint8_t)((0x37 << 1) ^ 0x51 ^ cmd[0] ^ cmd[1] ^ cmd[2]);

    for (int attempt = 0; attempt < 2; attempt++) {
        if (gIOAVServiceWriteI2C(avService, 0x37, 0x51, cmd, sizeof(cmd)) != kIOReturnSuccess) {
            usleep(25000);
            continue;
        }
        usleep(45000);
        uint8_t reply[12] = {0};
        if (gIOAVServiceReadI2C(avService, 0x37, 0x51, reply, sizeof(reply)) == kIOReturnSuccess) {
            if (reply[2] == 0x02 && reply[4] == 0x10) {
                uint16_t cur = (uint16_t)(((uint16_t)reply[8] << 8) | reply[9]);
                *outCur = cur;
                return true;
            }
        }
        usleep(25000);
    }
    return false;
}

static bool nd_ddc_write_vcp10(CFTypeRef avService, uint16_t value) {
    if (!avService || !gIOAVServiceWriteI2C) return false;
    uint8_t cmd[6];
    cmd[0] = 0x84;
    cmd[1] = 0x03;
    cmd[2] = 0x10; // VCP Brightness
    cmd[3] = (uint8_t)((value >> 8) & 0xFF);
    cmd[4] = (uint8_t)(value & 0xFF);
    cmd[5] = (uint8_t)((0x37 << 1) ^ 0x51 ^ cmd[0] ^ cmd[1] ^ cmd[2] ^ cmd[3] ^ cmd[4]);

    bool ok = false;
    for (int attempt = 0; attempt < 2; attempt++) {
        if (gIOAVServiceWriteI2C(avService, 0x37, 0x51, cmd, sizeof(cmd)) == kIOReturnSuccess) {
            ok = true;
        }
        usleep(25000);
    }
    return ok;
}

static void nd_ddc_save_backup_locked(uint64_t entryId, uint16_t curVal, bool useDefault) {
    for (int32_t i = 0; i < gDDCBackupCount; i++) {
        if (gDDCBackups[i].use_default_service == useDefault && gDDCBackups[i].entry_id == entryId) {
            return; // Already saved prior to dimming — never overwrite with 0!
        }
    }
    if (gDDCBackupCount < ND_MAX_DDC_MONITORS) {
        gDDCBackups[gDDCBackupCount].entry_id = entryId;
        gDDCBackups[gDDCBackupCount].brightness = curVal;
        gDDCBackups[gDDCBackupCount].use_default_service = useDefault;
        gDDCBackupCount += 1;
    }
}

int32_t nd_ddc_dim_all_external(void) {
    nd_load_ioav_service();
    if (!gIOAVServiceWriteI2C) return 0;

    int32_t dimmed = 0;
    @synchronized([NSObject class]) {
        bool foundAnyProxy = false;
        if (gIOAVServiceCreateWithService) {
            io_iterator_t iter = IO_OBJECT_NULL;
            if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == kIOReturnSuccess) {
                io_service_t svc = IO_OBJECT_NULL;
                while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
                    CFTypeRef loc = IORegistryEntryCreateCFProperty(svc, CFSTR("Location"), kCFAllocatorDefault, 0);
                    bool isExternal = (loc && CFGetTypeID(loc) == CFStringGetTypeID() &&
                                       CFStringCompare((CFStringRef)loc, CFSTR("External"), 0) == kCFCompareEqualTo);
                    if (loc) CFRelease(loc);
                    if (isExternal) {
                        uint64_t entryId = 0;
                        IORegistryEntryGetRegistryEntryID(svc, &entryId);
                        CFTypeRef av = gIOAVServiceCreateWithService(kCFAllocatorDefault, svc);
                        if (av) {
                            foundAnyProxy = true;
                            uint16_t curVal = 50;
                            bool readOk = nd_ddc_read_vcp10(av, &curVal);
                            if (readOk && nd_ddc_write_vcp10(av, 0)) {
                                nd_ddc_save_backup_locked(entryId, curVal, false);
                                dimmed += 1;
                            }
                            CFRelease(av);
                        }
                    }
                    IOObjectRelease(svc);
                }
                IOObjectRelease(iter);
            }
        }
        if (!foundAnyProxy && gIOAVServiceCreate) {
            CFTypeRef av = gIOAVServiceCreate(kCFAllocatorDefault);
            if (av) {
                uint16_t curVal = 50;
                if (nd_ddc_read_vcp10(av, &curVal) && nd_ddc_write_vcp10(av, 0)) {
                    nd_ddc_save_backup_locked(0, curVal, true);
                    dimmed += 1;
                }
                CFRelease(av);
            }
        }
    }
    return dimmed;
}

void nd_ddc_restore_all_external(void) {
    nd_load_ioav_service();
    if (!gIOAVServiceWriteI2C) return;

    @synchronized([NSObject class]) {
        if (gDDCBackupCount == 0) return;
        for (int32_t i = 0; i < gDDCBackupCount; i++) {
            NDDDCBackup b = gDDCBackups[i];
            if (b.use_default_service) {
                if (gIOAVServiceCreate) {
                    CFTypeRef av = gIOAVServiceCreate(kCFAllocatorDefault);
                    if (av) {
                        nd_ddc_write_vcp10(av, b.brightness);
                        CFRelease(av);
                    }
                }
            } else if (gIOAVServiceCreateWithService) {
                io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(b.entry_id));
                if (svc != IO_OBJECT_NULL) {
                    CFTypeRef av = gIOAVServiceCreateWithService(kCFAllocatorDefault, svc);
                    if (av) {
                        nd_ddc_write_vcp10(av, b.brightness);
                        CFRelease(av);
                    }
                    IOObjectRelease(svc);
                }
            }
        }
        gDDCBackupCount = 0;
    }
}

// MARK: - Global Emergency Escape Hotkey (Ctrl+Option+Shift+P)

static EventHotKeyRef gEscapeHotKeyRef = NULL;
static EventHandlerRef gEscapeEventHandler = NULL;
static NDPrivacyEscapeCallback gEscapeCallback = NULL;

static OSStatus nd_escape_hotkey_handler(EventHandlerCallRef nextHandler, EventRef theEvent, void *userData) {
    (void)nextHandler;
    (void)theEvent;
    (void)userData;
    NDPrivacyEscapeCallback cb = gEscapeCallback;
    if (cb) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            cb();
        });
    }
    return noErr;
}

void nd_privacy_register_escape_hotkey(NDPrivacyEscapeCallback callback) {
    dispatch_block_t reg = ^{
        gEscapeCallback = callback;
        if (gEscapeHotKeyRef != NULL) {
            return;
        }
        EventTypeSpec eventType;
        eventType.eventClass = kEventClassKeyboard;
        eventType.eventKind = kEventHotKeyPressed;
        if (gEscapeEventHandler == NULL) {
            InstallApplicationEventHandler(&nd_escape_hotkey_handler, 1, &eventType, NULL, &gEscapeEventHandler);
        }
        EventHotKeyID hotKeyID;
        hotKeyID.signature = 'NDPR';
        hotKeyID.id = 1;
        RegisterEventHotKey(kVK_ANSI_P, controlKey | optionKey | shiftKey, hotKeyID, GetApplicationEventTarget(), 0, &gEscapeHotKeyRef);
    };
    if ([NSThread isMainThread]) {
        reg();
    } else {
        dispatch_async(dispatch_get_main_queue(), reg);
    }
}

void nd_privacy_unregister_escape_hotkey(void) {
    dispatch_block_t unreg = ^{
        if (gEscapeHotKeyRef != NULL) {
            UnregisterEventHotKey(gEscapeHotKeyRef);
            gEscapeHotKeyRef = NULL;
        }
        gEscapeCallback = NULL;
    };
    if ([NSThread isMainThread]) {
        unreg();
    } else {
        dispatch_async(dispatch_get_main_queue(), unreg);
    }
}

// MARK: - Physical Display Privacy Curtain (NSWindow + NSWindowSharingNone)

@interface NDPrivacyCurtainWindow : NSWindow
@end

@implementation NDPrivacyCurtainWindow
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen {
    (void)screen;
    // Allow borderless curtain to cover 100% of the screen including menu bar and Dock.
    return frameRect;
}

- (BOOL)canBecomeKeyWindow {
    return NO;
}

- (BOOL)canBecomeMainWindow {
    return NO;
}
@end

static bool nd_run_on_main_sync(dispatch_block_t block) {
    if ([NSThread isMainThread]) {
        block();
        return true;
    }
    if (NSApp != nil && [NSApp isRunning]) {
        dispatch_sync(dispatch_get_main_queue(), block);
        return true;
    }
    return false;
}

void nd_privacy_curtain_hide(void) {
    if (!atomic_exchange(&gCurtainActive, false)) {
        return;
    }
    dispatch_block_t cleanup = ^{
        @autoreleasepool {
            if (!gCurtainWindows) return;
            for (NSWindow *win in gCurtainWindows) {
                [win orderOut:nil];
                [win close];
            }
            [gCurtainWindows removeAllObjects];
        }
    };
    if (!nd_run_on_main_sync(cleanup)) {
        dispatch_async(dispatch_get_main_queue(), cleanup);
    }
}

bool nd_privacy_curtain_is_active(void) {
    return atomic_load(&gCurtainActive);
}

void nd_privacy_curtain_show(uint32_t exclude_display_id) {
    bool ran = nd_run_on_main_sync(^{
        @autoreleasepool {
            if (!gCurtainWindows) {
                gCurtainWindows = [NSMutableArray array];
            }
            // Clear any previous curtain windows first
            for (NSWindow *win in gCurtainWindows) {
                [win orderOut:nil];
                [win close];
            }
            [gCurtainWindows removeAllObjects];

            for (NSScreen *screen in [NSScreen screens]) {
                NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
                uint32_t sid = num ? [num unsignedIntValue] : 0;
                if (exclude_display_id != 0 && sid == exclude_display_id) {
                    continue;
                }

                NSRect frame = screen.frame;
                NSRect localRect = NSMakeRect(0, 0, frame.size.width, frame.size.height);
                NDPrivacyCurtainWindow *win = [[NDPrivacyCurtainWindow alloc]
                    initWithContentRect:localRect
                              styleMask:NSWindowStyleMaskBorderless
                                backing:NSBackingStoreBuffered
                                  defer:NO
                                 screen:screen];
                [win setReleasedWhenClosed:NO];
                [win setCanHide:NO];
                [win setTitle:@"NodeDeckPrivacyCurtain"];
                [win setBackgroundColor:[NSColor blackColor]];
                [win setOpaque:YES];
                [win setHasShadow:NO];
                [win setLevel:CGShieldingWindowLevel()];
                [win setIgnoresMouseEvents:YES];
                [win setSharingType:NSWindowSharingNone];
                [win setCollectionBehavior:(NSWindowCollectionBehaviorCanJoinAllSpaces |
                                            NSWindowCollectionBehaviorFullScreenAuxiliary |
                                            NSWindowCollectionBehaviorStationary |
                                            NSWindowCollectionBehaviorIgnoresCycle)];
                [win setFrame:frame display:YES];

                NSTextField *label = [NSTextField labelWithString:@"NodeDeck 隐私屏保护中 · 按 Ctrl+Option+Shift+P 可本地退出"];
                label.textColor = [NSColor colorWithWhite:0.24 alpha:1.0];
                label.font = [NSFont systemFontOfSize:16 weight:NSFontWeightMedium];
                label.alignment = NSTextAlignmentCenter;
                label.translatesAutoresizingMaskIntoConstraints = NO;
                [win.contentView addSubview:label];
                [NSLayoutConstraint activateConstraints:@[
                    [label.centerXAnchor constraintEqualToAnchor:win.contentView.centerXAnchor],
                    [label.centerYAnchor constraintEqualToAnchor:win.contentView.centerYAnchor]
                ]];

                [win orderFrontRegardless];
                [gCurtainWindows addObject:win];
            }
            atomic_store(&gCurtainActive, gCurtainWindows.count > 0);
        }
    });
    if (!ran) {
        atomic_store(&gCurtainActive, false);
    }
}
