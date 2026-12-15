#ifndef NODEDECK_DISPLAY_H
#define NODEDECK_DISPLAY_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Creates (or recreates) an isolated macOS CGVirtualDisplay.
/// Returns the active CGDirectDisplayID (> 0) on success, or 0 on failure.
uint32_t nd_vdisplay_create(
    const char *name,
    uint32_t width,
    uint32_t height,
    double refresh_rate,
    bool hi_dpi
);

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

/// Shows a click-through topmost black privacy curtain on all physical displays
/// EXCEPT exclude_display_id (pass 0 to cover all displays).
void nd_privacy_curtain_show(uint32_t exclude_display_id);

/// Hides and destroys all privacy curtain windows.
void nd_privacy_curtain_hide(void);

/// Returns true if any privacy curtain window is currently visible.
bool nd_privacy_curtain_is_active(void);

#ifdef __cplusplus
}
#endif

#endif /* NODEDECK_DISPLAY_H */
