#import "NodeDeckDisplay.h"

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/runtime.h>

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
static dispatch_queue_t gVirtualDisplayQueue = nil;
static NSMutableArray<NSWindow *> *gCurtainWindows = nil;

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
    @synchronized([NSObject class]) {
        gVirtualDisplay = nil;
        gVirtualDisplayID = 0;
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

    @synchronized([NSObject class]) {
        // Destroy previous instance first so macOS cleanly tears down old ID.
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

        // When hiDPI is requested, allocate 2x pixel backing so macOS exposes crisp Retina scaling.
        unsigned int maxW = hi_dpi ? (unsigned int)(w * 2) : (unsigned int)w;
        unsigned int maxH = hi_dpi ? (unsigned int)(h * 2) : (unsigned int)h;
        if (maxW > 7680) maxW = 7680;
        if (maxH > 4320) maxH = 4320;

        desc.name = displayName;
        desc.maxPixelsWide = maxW;
        desc.maxPixelsHigh = maxH;
        // ~110 PPI logical display size in millimeters (e.g. 1920x1080 ~= 20" monitor)
        double mmW = ((double)w / 110.0) * 25.4;
        double mmH = ((double)h / 110.0) * 25.4;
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
        NDVirtualDisplayMode *primaryMode = [(NDVirtualDisplayMode *)[modeClass alloc] initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:hz];
        if (primaryMode) {
            [modes addObject:primaryMode];
        }
        if (hi_dpi && maxW != w && maxH != h) {
            NDVirtualDisplayMode *nativeMode = [(NDVirtualDisplayMode *)[modeClass alloc] initWithWidth:maxW height:maxH refreshRate:hz];
            if (nativeMode) {
                [modes addObject:nativeMode];
            }
        }
        // Always include a safe 1920x1080@60 fallback mode if requested mode differs.
        if (w != 1920 || h != 1080) {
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

        gVirtualDisplay = vdisp;
        gVirtualDisplayID = (uint32_t)did;
        return gVirtualDisplayID;
    }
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

// MARK: - Physical Display Privacy Curtain (NSWindow)

static void nd_run_on_main_sync(dispatch_block_t block) {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_sync(dispatch_get_main_queue(), block);
    }
}

void nd_privacy_curtain_hide(void) {
    nd_run_on_main_sync(^{
        if (!gCurtainWindows) return;
        for (NSWindow *win in gCurtainWindows) {
            [win orderOut:nil];
            [win close];
        }
        [gCurtainWindows removeAllObjects];
    });
}

bool nd_privacy_curtain_is_active(void) {
    __block bool active = false;
    nd_run_on_main_sync(^{
        active = (gCurtainWindows != nil && gCurtainWindows.count > 0);
    });
    return active;
}

void nd_privacy_curtain_show(uint32_t exclude_display_id) {
    nd_run_on_main_sync(^{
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
            NSWindow *win = [[NSWindow alloc] initWithContentRect:frame
                                                        styleMask:NSWindowStyleMaskBorderless
                                                          backing:NSBackingStoreBuffered
                                                            defer:NO
                                                           screen:screen];
            [win setFrame:frame display:YES];
            [win setTitle:@"NodeDeckPrivacyCurtain"];
            [win setBackgroundColor:[NSColor blackColor]];
            [win setOpaque:YES];
            [win setHasShadow:NO];
            [win setLevel:NSScreenSaverWindowLevel];
            [win setIgnoresMouseEvents:YES];
            [win setSharingType:NSWindowSharingNone];
            [win setCollectionBehavior:(NSWindowCollectionBehaviorCanJoinAllSpaces |
                                        NSWindowCollectionBehaviorFullScreenAuxiliary |
                                        NSWindowCollectionBehaviorStationary |
                                        NSWindowCollectionBehaviorIgnoresCycle)];

            NSTextField *label = [NSTextField labelWithString:@"NodeDeck 隐私屏保护中 · 物理显示器已隔离"];
            label.textColor = [NSColor colorWithWhite:0.28 alpha:1.0];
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
    });
}
