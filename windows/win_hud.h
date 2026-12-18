#pragma once

#ifdef _WIN32

#include <SDL2/SDL.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int route_kind;          /* 0=Direct, 1=P2P_UDP, 2=P2P_TCP, 3=UDP_RELAY, 4=TCP_RELAY */
    const char *route_label;
    const char *stream_title;
    const char *decoder_backend;
    const char *toast_text;
    bool toast_active;

    int measured_fps;
    int target_fps;
    double measured_mbps;
    int video_w;
    int video_h;
    uint32_t measured_rtt;

    bool hud_expanded;
    bool menu_open;
    bool orb_docked_right;
    float orb_y_ratio;
    bool orb_hover;
    bool orb_dragging;
    int orb_drag_dx;
    int orb_drag_dy;

    bool fullscreen;
    bool relative_mouse;
    bool swap_ctrl_cmd;
    bool caps_to_ime;
    bool remote_is_macos;
    bool is_zh;

    int mouse_px;
    int mouse_py;
    int pressed_btn; /* matches HudBtnId enum */
} NdWinHudState;

typedef struct {
    SDL_Rect pill_rect;
    SDL_Rect orb_rect;
    SDL_Rect orb_hit_rect;
    SDL_Rect panel_rect;
    SDL_Rect btn_close_rect;
    SDL_Rect btn_hud_rect;
    SDL_Rect btn_fs_rect;
    SDL_Rect btn_mouse_rect;
    SDL_Rect btn_swap_cmd_rect;
    SDL_Rect btn_caps_ime_rect;
    SDL_Rect btn_cad_rect;
    SDL_Rect btn_super_rect;
    SDL_Rect btn_disc_rect;
} NdWinHudLayout;

void nd_win_hud_init(void);
void nd_win_hud_reset(void);
void nd_win_hud_shutdown(void);
void nd_win_hud_render(
    SDL_Renderer *renderer,
    int out_w,
    int out_h,
    float ui_scale,
    bool dirty,
    const NdWinHudState *st,
    NdWinHudLayout *layout_out
);

#ifdef __cplusplus
}
#endif

#endif /* _WIN32 */
