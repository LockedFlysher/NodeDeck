#ifndef NODEDECK_DISPLAY_H
#define NODEDECK_DISPLAY_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Placement of the virtual secondary display relative to the host's main display.
/// 0 = right, 1 = left, 2 = top, 3 = bottom
typedef enum NDDisplayPlacement {
    NDDisplayPlacementRight = 0,
    NDDisplayPlacementLeft = 1,
    NDDisplayPlacementTop = 2,
    NDDisplayPlacementBottom = 3
} NDDisplayPlacement;

/// Creates (or recreates) a macOS CGVirtualDisplay.
/// Returns the active CGDirectDisplayID (> 0) on success, or 0 on failure.
uint32_t nd_vdisplay_create(
    const char *name,
    uint32_t width,
    uint32_t height,
    double refresh_rate,
    bool hi_dpi
);

/// Positions a virtual display relative to the main display in non-mirrored Extended mode.
/// Returns 0 on success (kCGErrorSuccess), or a non-zero CGError code on failure.
int32_t nd_vdisplay_position(
    uint32_t display_id,
    int32_t placement
);

/// Mirrors the primary physical display onto the virtual display (making the virtual display
/// the Mirror Master at its exact aspect ratio/resolution, e.g. 16:9 for Windows clients).
/// Returns 0 on success (kCGErrorSuccess), or a non-zero CGError code on failure.
int32_t nd_vdisplay_mirror_primary(uint32_t display_id);

/// Destroys the currently managed CGVirtualDisplay, if any.
void nd_vdisplay_destroy(void);

/// Returns the CGDirectDisplayID of the active managed CGVirtualDisplay, or 0 if none.
uint32_t nd_vdisplay_current_id(void);

/// Returns true if CGVirtualDisplay private classes are available on this macOS version.
bool nd_vdisplay_is_supported(void);

/// Reads physical display hardware backlight brightness [0.0, 1.0] via DisplayServices.
/// Returns 0 on success, non-zero if unsupported (e.g. external non-Apple monitor).
int32_t nd_display_get_brightness(uint32_t display_id, float *out_brightness);

/// Sets physical display hardware backlight brightness [0.0, 1.0] via DisplayServices.
/// Returns 0 on success, non-zero if unsupported.
int32_t nd_display_set_brightness(uint32_t display_id, float brightness);

/// Applies a pure-black hardware scan-out gamma LUT (0.0) to all online physical displays
/// (excluding exclude_display_id if non-zero). ScreenCaptureKit captures BEFORE the display
/// scan-out LUT, so remote streams remain 100% full brightness while physical monitors turn
/// pitch black (works on built-in AND external HDMI/DP/USB-C monitors).
/// Returns the number of physical displays blanked (> 0 on success).
int32_t nd_display_set_blackout_lut(uint32_t exclude_display_id);

/// Restores the original ColorSync display gamma/LUT tables for all displays.
void nd_display_restore_lut(void);

/// Reads & saves DDC/CI brightness (VCP 0x10) on Apple Silicon external monitors via IOAVService
/// and sets hardware backlight to 0 to eliminate backlight bleed (keeps monitor powered on so EDID
/// never disconnects). Returns the number of external monitors dimmed.
int32_t nd_ddc_dim_all_external(void);

/// Restores saved DDC/CI brightness (VCP 0x10) on all previously dimmed external monitors.
void nd_ddc_restore_all_external(void);

/// Registers a global Ctrl+Option+Shift+P emergency escape hotkey on macOS to unblank displays locally.
typedef void (*NDPrivacyEscapeCallback)(void);
void nd_privacy_register_escape_hotkey(NDPrivacyEscapeCallback callback);
void nd_privacy_unregister_escape_hotkey(void);

/// Shows a click-through, non-activating pure-black privacy curtain at CGShieldingWindowLevel()
/// with NSWindowSharingNone on all displays EXCEPT exclude_display_id (pass 0 to cover all displays).
/// Because NSWindowSharingNone omits the window from ScreenCaptureKit / Sunshine capture, physical
/// monitors (including external monitors without built-in backlight control) turn pure black locally
/// while remote viewers continue seeing the normal full-brightness desktop.
void nd_privacy_curtain_show(uint32_t exclude_display_id);

/// Hides and destroys all privacy curtain windows.
void nd_privacy_curtain_hide(void);

/// Returns true if any privacy curtain window is currently visible.
bool nd_privacy_curtain_is_active(void);

#ifdef __cplusplus
}
#endif

#endif /* NODEDECK_DISPLAY_H */
