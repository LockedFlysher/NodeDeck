#ifdef _WIN32
#define SDL_MAIN_HANDLED
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <imm.h>
#else
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#endif

#include <SDL2/SDL.h>
#ifdef _WIN32
#include <SDL2/SDL_syswm.h>
#endif
#include <libavcodec/avcodec.h>
#include <libavutil/hwcontext.h>
#include <libavutil/pixdesc.h>
#include <libswscale/swscale.h>
#include <opus/opus_multistream.h>

#include <ctype.h>
#include <math.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "Limelight.h"
#include "nodedeck_hud_font.h"
#ifdef _WIN32
#include "win_hud.h"
#endif

/* ---- Runtime state ---- */
static volatile bool g_running = true;
static volatile bool g_connecting = false;
static SDL_Window *g_window = NULL;
static SDL_Renderer *g_renderer = NULL;
static SDL_Texture *g_texture = NULL;
static Uint32 g_tex_format = 0;
static int g_tex_w = 0, g_tex_h = 0;
static SDL_mutex *g_frame_mutex = NULL;

static const AVCodec *g_codec = NULL;
static enum AVCodecID g_codec_id = AV_CODEC_ID_H264;
static AVCodecContext *g_codec_ctx = NULL;
static AVBufferRef *g_hw_device_ctx = NULL;
static enum AVPixelFormat g_hw_pix_fmt = AV_PIX_FMT_NONE;
static char g_decoder_backend[16] = "SW";
static char g_hwaccel_pref[16] = "auto";

static AVFrame *g_avframe = NULL;
static AVFrame *g_sw_frame = NULL;
static AVFrame *g_present_frame = NULL;
static AVFrame *g_render_frame = NULL;
static AVPacket *g_avpkt = NULL;
static struct SwsContext *g_sws = NULL;
static enum AVPixelFormat g_sws_src_fmt = AV_PIX_FMT_NONE;
static int g_sws_src_w = 0, g_sws_src_h = 0;

/* Main-thread NV12 -> IYUV fallback converter if D3D11 NV12 texture fails */
static bool g_nv12_tex_broken = false;
static struct SwsContext *g_upload_sws = NULL;
static int g_upload_sws_w = 0, g_upload_sws_h = 0;
static AVFrame *g_upload_iyuv = NULL;

static uint8_t *g_decode_buf = NULL;
static size_t g_decode_buf_cap = 0;
static bool g_has_new_frame = false;
static bool g_has_submitted_idr = false;
static int g_hw_consecutive_errors = 0;
static int g_submitted_without_output = 0;
static volatile bool g_pending_decoder_flush = false;
static volatile bool g_pending_hw_fallback = false;

/* Live telemetry (updated under g_frame_mutex or on decode thread) */
static uint32_t g_stat_frames = 0;
static uint32_t g_stat_submitted = 0;
static uint64_t g_total_decoded_frames = 0;
static uint64_t g_stat_bytes = 0;
static double g_stat_decode_ms_sum = 0.0;
static uint32_t g_stat_decode_ms_cnt = 0;
static int g_video_w = 1920, g_video_h = 1080;

static OpusMSDecoder *g_opus = NULL;
static SDL_AudioDeviceID g_audio_dev = 0;
static int g_audio_channels = 2;
static int g_audio_samples_per_frame = 240;
static volatile bool g_audio_muted = false;

/* Headless loopback NDFR texture pipe state (Windows & Linux) */
#ifdef _WIN32
typedef SOCKET nd_sock_t;
#define ND_INVALID_SOCK INVALID_SOCKET
#else
typedef int nd_sock_t;
#define ND_INVALID_SOCK (-1)
#endif

static bool g_texture_pipe_mode = false;
static uint16_t g_texture_port = 0;
static char g_texture_token[256] = "";
static nd_sock_t g_tp_sock = ND_INVALID_SOCK;
static SDL_mutex *g_tp_send_mutex = NULL;
static SDL_cond *g_tp_send_cond = NULL;
static SDL_mutex *g_input_mutex = NULL;
static volatile bool g_input_allowed = false;
static volatile bool g_tp_closed = false;
static AVFrame *g_tp_pending_frame = NULL;
static bool g_tp_has_frame = false;
static char g_tp_pending_telemetry[512] = "";
static bool g_tp_has_telemetry = false;
static uint64_t g_tp_dropped_frames = 0;
static SDL_Thread *g_tp_send_thr = NULL;
static SDL_Thread *g_tp_recv_thr = NULL;

static void texpipe_enqueue_frame(const AVFrame *src);

/* Input state */
#define MAX_PRESSED_KEYS 64
typedef struct {
    uint16_t vk;
    bool extended;
} PressedKey;

static PressedKey g_pressed_keys[MAX_PRESSED_KEYS];
static int g_pressed_count = 0;
static bool g_relative_mouse = false;
static bool g_fullscreen = false;
static bool g_fill_screen = false;
static bool g_show_stats_title = true;
static bool g_remote_is_macos = false;
static bool g_swap_ctrl_cmd = false;
static bool g_caps_to_ime = false;
static bool g_lang_zh = true;
static Uint32 g_caps_last_down_tick = 0;
static bool g_caps_handled_down = false;

/* Live floating HUD + Control Orb state (1:1 with macOS & Android) */
typedef enum {
    ROUTE_DIRECT = 0,
    ROUTE_P2P_UDP,
    ROUTE_P2P_TCP,
    ROUTE_UDP_RELAY,
    ROUTE_TCP_RELAY
} RouteKind;

static SDL_mutex *g_route_mutex = NULL;
static char g_route_label[64] = "Direct";
static RouteKind g_route_kind = ROUTE_DIRECT;
static char g_target_host[128] = "";
static char g_target_alias[128] = "";
static char g_route_file[512] = "";
static int g_target_fps = 60;
static int g_measured_fps = 0;
static double g_measured_mbps = 0.0;
static uint32_t g_measured_rtt = 0;

static bool g_menu_open = false;
static bool g_hud_dirty = true;
static int g_mouse_px = -1, g_mouse_py = -1;
static unsigned int g_suppress_mouse_up_mask = 0;

/* Edge-docked draggable floating orb + desktop button press state */
typedef enum {
    HUD_BTN_NONE = 0,
    HUD_BTN_PILL,
    HUD_BTN_ORB,
    HUD_BTN_CLOSE,
    HUD_BTN_FS,
    HUD_BTN_MOUSE,
    HUD_BTN_SWAP_CMD,
    HUD_BTN_CAPS_IME,
    HUD_BTN_FILL_SCREEN,
    HUD_BTN_CAD,
    HUD_BTN_SUPER,
    HUD_BTN_DISC
} HudBtnId;

static bool g_orb_docked_right = true;
static float g_orb_y_ratio = 0.24f;
static bool g_orb_hover = false;
static bool g_orb_dragging = false;
static bool g_orb_drag_moved = false;
static int g_orb_drag_start_x = 0, g_orb_drag_start_y = 0;
static int g_orb_drag_dx = 0, g_orb_drag_dy = 0;
static HudBtnId g_pressed_btn = HUD_BTN_NONE;
static char g_hud_toast[128] = "";
static Uint32 g_hud_toast_until = 0;

/* Last rendered hitboxes in renderer pixel coordinates */
static SDL_Rect g_pill_rect = {0, 0, 0, 0};
static SDL_Rect g_orb_rect = {0, 0, 0, 0};
static SDL_Rect g_orb_hit_rect = {0, 0, 0, 0};
static SDL_Rect g_panel_rect = {0, 0, 0, 0};
static SDL_Rect g_btn_close_rect = {0, 0, 0, 0};
static SDL_Rect g_btn_fs_rect = {0, 0, 0, 0};
static SDL_Rect g_btn_mouse_rect = {0, 0, 0, 0};
static SDL_Rect g_btn_swap_cmd_rect = {0, 0, 0, 0};
static SDL_Rect g_btn_caps_ime_rect = {0, 0, 0, 0};
static SDL_Rect g_btn_fill_screen_rect = {0, 0, 0, 0};
static SDL_Rect g_btn_cad_rect = {0, 0, 0, 0};
static SDL_Rect g_btn_super_rect = {0, 0, 0, 0};
static SDL_Rect g_btn_disc_rect = {0, 0, 0, 0};

static void sanitize_ascii_label(const char *src, char *dst, size_t dst_sz) {
    size_t j = 0;
    for (size_t i = 0; src && src[i] && j + 1 < dst_sz; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c >= 0x20 && c <= 0x7E) {
            dst[j++] = (char)c;
        } else if (c == 0xC2 && (unsigned char)src[i + 1] == 0xB7) {
            /* UTF-8 middle dot '·' -> ' ' */
            dst[j++] = ' ';
            i++;
        }
    }
    dst[j] = '\0';
}

static RouteKind classify_route_kind(const char *label) {
    if (!label || !label[0]) return ROUTE_DIRECT;
    char low[64];
    size_t n = strlen(label);
    if (n >= sizeof(low)) n = sizeof(low) - 1;
    for (size_t i = 0; i < n; i++) low[i] = (char)tolower((unsigned char)label[i]);
    low[n] = '\0';
    if (strstr(low, "tcp") && strstr(low, "relay")) return ROUTE_TCP_RELAY;
    if (strstr(low, "udp") && strstr(low, "relay")) return ROUTE_UDP_RELAY;
    if (strstr(low, "relay") || strstr(low, "tunnel")) return ROUTE_UDP_RELAY;
    if (strstr(low, "p2p") && strstr(low, "tcp")) return ROUTE_P2P_TCP;
    if (strstr(low, "p2p")) return ROUTE_P2P_UDP;
    return ROUTE_DIRECT;
}

static void set_live_route(const char *label, RouteKind kind) {
    if (!g_route_mutex) return;
    SDL_LockMutex(g_route_mutex);
    sanitize_ascii_label(label, g_route_label, sizeof(g_route_label));
    g_route_kind = kind;
    g_hud_dirty = true;
    SDL_UnlockMutex(g_route_mutex);
}

static int route_poll_thread(void *userdata) {
    (void)userdata;
    if (g_route_file[0] != '\0') {
        while (g_running) {
            FILE *fp = fopen(g_route_file, "r");
            if (fp) {
                char line[128] = {0};
                if (fgets(line, sizeof(line), fp)) {
                    size_t l = strlen(line);
                    while (l > 0 && (line[l - 1] == '\n' || line[l - 1] == '\r' || line[l - 1] == ' ')) {
                        line[--l] = '\0';
                    }
                    if (l > 0) {
                        set_live_route(line, classify_route_kind(line));
                    }
                }
                fclose(fp);
            }
            for (int i = 0; i < 20 && g_running; i++) {
                SDL_Delay(100);
            }
        }
        return 0;
    }
    /* Live route badges are supplied via --route-file by nodedeck-engine (in-process EasyTier RPC). */
    return 0;
}

static SDL_Color route_accent_color(RouteKind kind) {
    switch (kind) {
        case ROUTE_P2P_UDP:   return (SDL_Color){ 70, 214, 135, 255 }; /* green */
        case ROUTE_P2P_TCP:   return (SDL_Color){ 75, 214, 195, 255 }; /* teal */
        case ROUTE_UDP_RELAY: return (SDL_Color){ 242, 169, 64, 255 }; /* amber */
        case ROUTE_TCP_RELAY: return (SDL_Color){ 245, 92, 92, 255 };  /* red */
        default:              return (SDL_Color){ 130, 195, 235, 255 }; /* blue */
    }
}

static float get_hud_scale(int out_w, int win_w) {
    if (win_w > 0 && out_w > win_w) {
        float r = (float)out_w / (float)win_w;
        return r < 1.0f ? 1.0f : (r > 3.0f ? 3.0f : r);
    }
#ifdef _WIN32
    if (g_window) {
        SDL_SysWMinfo wm;
        SDL_VERSION(&wm.version);
        if (SDL_GetWindowWMInfo(g_window, &wm) && wm.subsystem == SDL_SYSWM_WINDOWS) {
            UINT dpi = GetDpiForWindow(wm.info.win.window);
            if (dpi >= 96) {
                float s = (float)dpi / 96.0f;
                return s < 1.0f ? 1.0f : (s > 2.5f ? 2.5f : s);
            }
        }
    }
#endif
    return 1.0f;
}

static void show_hud_toast(const char *msg) {
    snprintf(g_hud_toast, sizeof(g_hud_toast), "%s", msg ? msg : "");
    g_hud_toast_until = SDL_GetTicks() + 1800;
    g_hud_dirty = true;
}

static void draw_macos_toggle(int x, int y, int w, int h, bool on, bool hovered, bool pressed) {
    SDL_Color track = on
        ? (pressed ? (SDL_Color){ 16, 108, 95, 255 } : (hovered ? (SDL_Color){ 24, 152, 134, 255 } : (SDL_Color){ 20, 133, 117, 255 }))
        : (pressed ? (SDL_Color){ 58, 62, 70, 235 } : (hovered ? (SDL_Color){ 82, 86, 96, 235 } : (SDL_Color){ 68, 72, 82, 220 }));
    hud_fill_rounded_rect(g_renderer, (SDL_Rect){ x, y, w, h }, h / 2, track);
    int r = (h - 4) / 2;
    if (r < 3) r = 3;
    int cx = on ? (x + w - r - 2) : (x + r + 2);
    int cy = y + h / 2;
    hud_fill_circle(g_renderer, cx, cy, r, (SDL_Color){ 250, 252, 255, 255 });
}

static void draw_panel_btn(SDL_Rect br, const char *label, int ts, int text_h, bool active, bool danger, HudBtnId id, int sc_px) {
    bool hov = hud_pt_in_rect(g_mouse_px, g_mouse_py, br);
    bool prs = (g_pressed_btn == id) && hov;
    SDL_Color white = { 245, 248, 252, 255 };
    SDL_Color bbg;
    if (danger) {
        bbg = prs ? (SDL_Color){ 160, 36, 38, 245 }
            : (hov ? (SDL_Color){ 224, 62, 64, 240 } : (SDL_Color){ 198, 48, 50, 225 });
    } else if (active) {
        bbg = prs ? (SDL_Color){ 15, 105, 92, 245 }
            : (hov ? (SDL_Color){ 24, 154, 136, 242 } : (SDL_Color){ 20, 133, 117, 230 });
    } else {
        bbg = prs ? (SDL_Color){ 28, 32, 40, 245 }
            : (hov ? (SDL_Color){ 66, 70, 80, 230 } : (SDL_Color){ 48, 52, 60, 215 });
    }
    int rad = 6 * sc_px;
    hud_fill_rounded_rect(g_renderer, br, rad, bbg);
    hud_draw_rounded_border(g_renderer, br, rad, (SDL_Color){ 255, 255, 255, prs ? 120 : (hov ? 75 : 32) });
    int tw = hud_measure_text(label, ts);
    int y_off = prs ? sc_px : 0;
    hud_draw_text(g_renderer, br.x + (br.w - tw) / 2, br.y + (br.h - text_h) / 2 + y_off, label, ts, white);
}

static void render_hud_overlay(int out_w, int out_h, bool hud_dirty) {
    int win_w = 1, win_h = 1;
    SDL_GetWindowSize(g_window, &win_w, &win_h);
    float sc = get_hud_scale(out_w, win_w);

#ifdef _WIN32
    char route_buf[64];
    RouteKind rkind;
    SDL_LockMutex(g_route_mutex);
    snprintf(route_buf, sizeof(route_buf), "%s", g_route_label);
    rkind = g_route_kind;
    SDL_UnlockMutex(g_route_mutex);

    NdWinHudState st;
    memset(&st, 0, sizeof(st));
    st.route_kind = (int)rkind;
    st.route_label = route_buf;
    st.stream_title = g_target_alias[0] ? g_target_alias : g_target_host;
    st.decoder_backend = g_decoder_backend;
    st.toast_text = g_hud_toast;
    st.toast_active = (g_hud_toast[0] != '\0' && SDL_GetTicks() < g_hud_toast_until);
    st.measured_fps = g_measured_fps;
    st.target_fps = g_target_fps;
    st.measured_mbps = g_measured_mbps;
    st.video_w = g_video_w;
    st.video_h = g_video_h;
    st.measured_rtt = g_measured_rtt;
    st.hud_expanded = false;
    st.menu_open = g_menu_open;
    st.orb_docked_right = g_orb_docked_right;
    st.orb_y_ratio = g_orb_y_ratio;
    st.orb_hover = g_orb_hover;
    st.orb_dragging = g_orb_dragging;
    st.orb_drag_dx = g_orb_drag_dx;
    st.orb_drag_dy = g_orb_drag_dy;
    st.fullscreen = g_fullscreen;
    st.relative_mouse = g_relative_mouse;
    st.swap_ctrl_cmd = g_swap_ctrl_cmd;
    st.caps_to_ime = g_caps_to_ime;
    st.remote_is_macos = g_remote_is_macos;
    st.is_zh = g_lang_zh;
    st.mouse_px = g_mouse_px;
    st.mouse_py = g_mouse_py;
    st.pressed_btn = (int)g_pressed_btn;

    NdWinHudLayout lay;
    memset(&lay, 0, sizeof(lay));
    nd_win_hud_render(g_renderer, out_w, out_h, sc, hud_dirty, &st, &lay);
    if (hud_dirty) {
        g_pill_rect = lay.pill_rect;
        g_orb_rect = lay.orb_rect;
        g_orb_hit_rect = lay.orb_hit_rect;
        g_panel_rect = lay.panel_rect;
        g_btn_close_rect = lay.btn_close_rect;
        g_btn_fs_rect = lay.btn_fs_rect;
        g_btn_mouse_rect = lay.btn_mouse_rect;
        g_btn_swap_cmd_rect = lay.btn_swap_cmd_rect;
        g_btn_caps_ime_rect = lay.btn_caps_ime_rect;
        g_btn_cad_rect = lay.btn_cad_rect;
        g_btn_super_rect = lay.btn_super_rect;
        g_btn_disc_rect = lay.btn_disc_rect;
    }
    return;
#else
    (void)hud_dirty;
    int sc_i = (int)(sc + 0.5f);
    if (sc_i < 1) sc_i = 1;
    /* Crisp compact bitmap font scale (10x14 at 1x-1.6x, 15x21 at 1.75x-2.5x) */
    int ts = (sc >= 1.75f) ? 3 : 2;
    int ts_sm = (sc >= 1.6f) ? 2 : 1;
    int text_h = 7 * ts;
    int text_h_sm = 7 * ts_sm;

    char route_buf[64];
    RouteKind rkind;
    SDL_LockMutex(g_route_mutex);
    snprintf(route_buf, sizeof(route_buf), "%s", g_route_label);
    rkind = g_route_kind;
    SDL_UnlockMutex(g_route_mutex);

    SDL_Color accent = route_accent_color(rkind);
    SDL_Color white = { 244, 247, 252, 255 };
    SDL_Color muted = { 172, 180, 192, 255 };
    SDL_Color dim = { 132, 140, 154, 255 };
    SDL_Color bg_pill = { 16, 18, 22, 188 };
    bool relay_warn = (rkind == ROUTE_TCP_RELAY || rkind == ROUTE_UDP_RELAY);
    SDL_Color border_pill = { accent.r, accent.g, accent.b, relay_warn ? 185 : 105 };

    SDL_SetRenderDrawBlendMode(g_renderer, SDL_BLENDMODE_BLEND);

    /* 1. Transient Action Toast only (live telemetry lives cleanly in the native window titlebar — zero permanent top HUD) */
    bool toast_active = g_hud_toast[0] != '\0' && SDL_GetTicks() < g_hud_toast_until;
    g_pill_rect = (SDL_Rect){0, 0, 0, 0};
    if (toast_active && !g_menu_open) {
        int pad_x = (int)(12 * sc);
        int pad_y = (int)(5 * sc);
        int dot_r = (int)(3.5f * sc);
        if (dot_r < 3) dot_r = 3;
        int dot_gap = (int)(6 * sc);
        int w_txt = hud_measure_text(g_hud_toast, ts);
        int pill_w = pad_x * 2 + (dot_r * 2 + dot_gap) + w_txt;
        int pill_h = text_h + pad_y * 2;
        int pill_x = (out_w - pill_w) / 2;
        int pill_y = (int)(10 * sc);
        g_pill_rect = (SDL_Rect){ pill_x, pill_y, pill_w, pill_h };
        hud_fill_rounded_rect(g_renderer, g_pill_rect, pill_h / 2, bg_pill);
        hud_draw_rounded_border(g_renderer, g_pill_rect, pill_h / 2, border_pill);
        hud_fill_circle(g_renderer, pill_x + pad_x + dot_r, pill_y + pill_h / 2, dot_r, accent);
        hud_draw_text(g_renderer, pill_x + pad_x + dot_r * 2 + dot_gap, pill_y + (pill_h - text_h) / 2, g_hud_toast, ts, white);
    }

    /* 2. Edge-Docked Half-Hidden Draggable 44pt Floating Orb */
    int orb_d = (int)(44 * sc);
    int orb_r = orb_d / 2;
    int min_cy = (int)(44 * sc);
    int max_cy = out_h - (int)(44 * sc);
    if (max_cy < min_cy) max_cy = min_cy;
    int cy = (int)(out_h * g_orb_y_ratio) + (g_orb_dragging ? g_orb_drag_dy : 0);
    if (cy < min_cy) cy = min_cy;
    if (cy > max_cy) cy = max_cy;

    bool expanded = g_orb_hover || g_menu_open || g_orb_dragging;
    int base_cx = g_orb_docked_right
        ? (expanded ? (out_w - (orb_r + (int)(10 * sc))) : (out_w - (int)(6 * sc)))
        : (expanded ? (orb_r + (int)(10 * sc)) : (int)(6 * sc));
    int cx = base_cx + (g_orb_dragging ? g_orb_drag_dx : 0);
    if (cx < orb_r / 2) cx = orb_r / 2;
    if (cx > out_w - orb_r / 2) cx = out_w - orb_r / 2;

    g_orb_rect = (SDL_Rect){ cx - orb_r, cy - orb_r, orb_d, orb_d };
    /* Generous edge hit strip so hovering the half-hidden orb slides it out effortlessly */
    int hit_x = g_orb_docked_right ? (expanded ? g_orb_rect.x : out_w - (int)(26 * sc)) : (expanded ? g_orb_rect.x : 0);
    int hit_w = expanded ? orb_d : (int)(26 * sc);
    g_orb_hit_rect = (SDL_Rect){ hit_x, g_orb_rect.y - (int)(4 * sc), hit_w, orb_d + (int)(8 * sc) };

    bool orb_prs = (g_pressed_btn == HUD_BTN_ORB);
    /* Soft drop shadow */
    hud_fill_circle(g_renderer, cx, cy + (int)(2 * sc), orb_r + (int)(2 * sc), (SDL_Color){ 0, 0, 0, 80 });
    SDL_Color orb_bg = orb_prs
        ? (SDL_Color){ 20, 133, 117, 235 }
        : (g_menu_open ? (SDL_Color){ 36, 40, 48, 236 } : (expanded ? (SDL_Color){ 32, 35, 42, 228 } : (SDL_Color){ 24, 26, 32, 198 }));
    hud_fill_circle(g_renderer, cx, cy, orb_r, orb_bg);
    hud_draw_rounded_border(g_renderer, g_orb_rect, orb_r, (SDL_Color){ 255, 255, 255, expanded ? 96 : 52 });

    /* Inside orb: slider.horizontal.3 (or X when menu open) + 5.5pt status dot underneath */
    int icon_cy = cy - (int)(4 * sc);
    if (g_menu_open) {
        SDL_SetRenderDrawColor(g_renderer, 245, 248, 252, 245);
        int arm = (int)(6 * sc);
        for (int t = -sc_i; t <= sc_i; t++) {
            SDL_RenderDrawLine(g_renderer, cx - arm, icon_cy - arm + t, cx + arm, icon_cy + arm + t);
            SDL_RenderDrawLine(g_renderer, cx + arm, icon_cy - arm + t, cx - arm, icon_cy + arm + t);
        }
    } else {
        SDL_SetRenderDrawColor(g_renderer, 245, 248, 252, 242);
        int lw = (int)(16 * sc);
        int lh = (int)(1.8f * sc);
        if (lh < 1) lh = 1;
        int lx = cx - lw / 2;
        int sp = (int)(4.5f * sc);
        SDL_Rect r1 = { lx, icon_cy - sp, lw, lh };
        SDL_Rect r2 = { lx, icon_cy,      lw, lh };
        SDL_Rect r3 = { lx, icon_cy + sp, lw, lh };
        SDL_RenderFillRect(g_renderer, &r1);
        SDL_RenderFillRect(g_renderer, &r2);
        SDL_RenderFillRect(g_renderer, &r3);
        int kr = (int)(2.2f * sc);
        if (kr < 2) kr = 2;
        hud_fill_circle(g_renderer, lx + (int)(4 * sc),  icon_cy - sp + lh / 2, kr, white);
        hud_fill_circle(g_renderer, lx + (int)(12 * sc), icon_cy + lh / 2,      kr, white);
        hud_fill_circle(g_renderer, lx + (int)(6 * sc),  icon_cy + sp + lh / 2, kr, white);
    }
    int sdot_r = (int)(3 * sc);
    if (sdot_r < 2) sdot_r = 2;
    hud_fill_circle(g_renderer, cx, cy + (int)(11 * sc), sdot_r, accent);

    /* 3. 1:1 macOS floatingControlPanel Popover beside the Orb */
    g_panel_rect = (SDL_Rect){0, 0, 0, 0};
    if (!g_menu_open) {
        return;
    }

    int pad = (int)(14 * sc);
    int pw = (int)(296 * sc);
    int card_h = (int)(112 * sc);
    int btn_h = (int)(28 * sc);
    int row_h = (int)(28 * sc);
    int gap = (int)(10 * sc);
    int toast_h = toast_active ? (int)(20 * sc) : 0;
    int ph = pad + (int)(22 * sc) + gap + card_h + gap + btn_h + gap + row_h + (int)(6 * sc) + row_h + (int)(6 * sc) + row_h + gap + (int)(1 * sc) + gap + btn_h + toast_h + pad;

    int px = g_orb_docked_right
        ? (g_orb_rect.x - pw - (int)(10 * sc))
        : (g_orb_rect.x + orb_d + (int)(10 * sc));
    if (px < (int)(10 * sc)) px = (int)(10 * sc);
    if (px + pw > out_w - (int)(10 * sc)) px = out_w - pw - (int)(10 * sc);
    int py = cy - ph / 4;
    if (py < (int)(12 * sc)) py = (int)(12 * sc);
    if (py + ph > out_h - (int)(12 * sc)) py = out_h - ph - (int)(12 * sc);
    g_panel_rect = (SDL_Rect){ px, py, pw, ph };

    /* Popover drop shadow + frosted dark charcoal body */
    hud_fill_rounded_rect(g_renderer, (SDL_Rect){ px, py + (int)(4 * sc), pw, ph }, (int)(14 * sc), (SDL_Color){ 0, 0, 0, 110 });
    hud_fill_rounded_rect(g_renderer, g_panel_rect, (int)(14 * sc), (SDL_Color){ 28, 30, 36, 240 });
    hud_draw_rounded_border(g_renderer, g_panel_rect, (int)(14 * sc), (SDL_Color){ 255, 255, 255, 48 });

    int ix = px + pad;
    int iw = pw - pad * 2;
    int cur_y = py + pad;

    /* Header: status dot + stream title + circular close X */
    hud_fill_circle(g_renderer, ix + (int)(4 * sc), cur_y + (int)(11 * sc), (int)(4 * sc), accent);
    char hdr_txt[64];
    snprintf(hdr_txt, sizeof(hdr_txt), "%.20s", g_target_alias[0] ? g_target_alias : g_target_host);
    hud_draw_text(g_renderer, ix + (int)(14 * sc), cur_y + ((int)(22 * sc) - text_h) / 2, hdr_txt, ts, white);

    int cb = (int)(22 * sc);
    g_btn_close_rect = (SDL_Rect){ px + pw - pad - cb, cur_y, cb, cb };
    bool cb_hov = hud_pt_in_rect(g_mouse_px, g_mouse_py, g_btn_close_rect);
    bool cb_prs = (g_pressed_btn == HUD_BTN_CLOSE) && cb_hov;
    hud_fill_circle(g_renderer, g_btn_close_rect.x + cb / 2, g_btn_close_rect.y + cb / 2, cb / 2,
        cb_prs ? (SDL_Color){ 100, 106, 118, 240 } : (cb_hov ? (SDL_Color){ 72, 78, 88, 225 } : (SDL_Color){ 52, 56, 66, 180 }));
    hud_draw_text(g_renderer, g_btn_close_rect.x + (cb - hud_measure_text("x", ts)) / 2, g_btn_close_rect.y + (cb - text_h) / 2, "x", ts, white);
    cur_y += (int)(22 * sc) + gap;

    /* Telemetry inset card with Pin HUD switch + 2-column stats grid */
    SDL_Rect card_rc = { ix, cur_y, iw, card_h };
    hud_fill_rounded_rect(g_renderer, card_rc, (int)(9 * sc), (SDL_Color){ 10, 12, 16, 130 });
    hud_draw_rounded_border(g_renderer, card_rc, (int)(9 * sc), (SDL_Color){ 255, 255, 255, 22 });

    int cx1 = ix + (int)(10 * sc);
    int cx2 = ix + iw / 2 + (int)(4 * sc);
    int cy_in = cur_y + (int)(8 * sc);
    hud_draw_text(g_renderer, cx1, cy_in + ((int)(18 * sc) - text_h) / 2, "Telemetry", ts, white);

    int sw_w = (int)(32 * sc), sw_h = (int)(18 * sc);

    int row1_y = cy_in + (int)(24 * sc);
    int row2_y = row1_y + (int)(26 * sc);
    int row3_y = row2_y + (int)(26 * sc);
    char v_fps[32], v_mbps[32], v_res[32], v_dec[32], v_rtt[32];
    snprintf(v_fps, sizeof(v_fps), "%d/%d fps", g_measured_fps, g_target_fps);
    snprintf(v_mbps, sizeof(v_mbps), "%.1f Mbps", g_measured_mbps);
    snprintf(v_res, sizeof(v_res), "%dx%d", g_video_w, g_video_h);
    snprintf(v_dec, sizeof(v_dec), "%s", g_decoder_backend);
    snprintf(v_rtt, sizeof(v_rtt), g_measured_rtt > 0 ? "%u ms" : "--", g_measured_rtt);

    hud_draw_text(g_renderer, cx1, row1_y, "FPS", ts_sm, dim);
    hud_draw_text(g_renderer, cx1, row1_y + text_h_sm + (int)(2 * sc), v_fps, ts_sm, white);
    hud_draw_text(g_renderer, cx2, row1_y, "BITRATE", ts_sm, dim);
    hud_draw_text(g_renderer, cx2, row1_y + text_h_sm + (int)(2 * sc), v_mbps, ts_sm, white);

    hud_draw_text(g_renderer, cx1, row2_y, "VIDEO", ts_sm, dim);
    hud_draw_text(g_renderer, cx1, row2_y + text_h_sm + (int)(2 * sc), v_res, ts_sm, white);
    hud_draw_text(g_renderer, cx2, row2_y, "DECODE", ts_sm, dim);
    hud_draw_text(g_renderer, cx2, row2_y + text_h_sm + (int)(2 * sc), v_dec, ts_sm, white);

    hud_draw_text(g_renderer, cx1, row3_y, "RTT", ts_sm, dim);
    hud_draw_text(g_renderer, cx1, row3_y + text_h_sm + (int)(2 * sc), v_rtt, ts_sm, white);
    hud_draw_text(g_renderer, cx2, row3_y, "ROUTE", ts_sm, dim);
    hud_draw_text(g_renderer, cx2, row3_y + text_h_sm + (int)(2 * sc), route_buf, ts_sm, accent);
    cur_y += card_h + gap;

    /* Side-by-side 2-button Quick Switches (1:1 macOS Fullscreen + Rel Mouse) */
    int half_w = (iw - (int)(8 * sc)) / 2;
    g_btn_fs_rect = (SDL_Rect){ ix, cur_y, half_w, btn_h };
    g_btn_mouse_rect = (SDL_Rect){ ix + half_w + (int)(8 * sc), cur_y, iw - half_w - (int)(8 * sc), btn_h };
    draw_panel_btn(g_btn_fs_rect, g_fullscreen ? "Exit FS" : "Fullscreen", ts, text_h, g_fullscreen, false, HUD_BTN_FS, sc_i);
    draw_panel_btn(g_btn_mouse_rect, g_relative_mouse ? "Rel Mouse" : "Abs Mouse", ts, text_h, g_relative_mouse, false, HUD_BTN_MOUSE, sc_i);
    cur_y += btn_h + gap;

    /* Ctrl <-> Cmd Switch Row (auto-enabled for macOS targets) */
    g_btn_swap_cmd_rect = (SDL_Rect){ ix, cur_y, iw, row_h };
    bool swp_hov = hud_pt_in_rect(g_mouse_px, g_mouse_py, g_btn_swap_cmd_rect);
    bool swp_prs = (g_pressed_btn == HUD_BTN_SWAP_CMD) && swp_hov;
    if (swp_hov) {
        hud_fill_rounded_rect(g_renderer, g_btn_swap_cmd_rect, (int)(6 * sc), (SDL_Color){ 255, 255, 255, 16 });
    }
    hud_draw_text(g_renderer, ix + (int)(4 * sc), cur_y + (row_h - text_h) / 2, "Ctrl <-> Cmd", ts, white);
    draw_macos_toggle(ix + iw - sw_w - (int)(2 * sc), cur_y + (row_h - sw_h) / 2, sw_w, sw_h, g_swap_ctrl_cmd, swp_hov, swp_prs);
    cur_y += row_h + (int)(6 * sc);

    /* CapsLock -> macOS IME macOS Switch Row */
    g_btn_caps_ime_rect = (SDL_Rect){ ix, cur_y, iw, row_h };
    bool cap_hov = hud_pt_in_rect(g_mouse_px, g_mouse_py, g_btn_caps_ime_rect);
    bool cap_prs = (g_pressed_btn == HUD_BTN_CAPS_IME) && cap_hov;
    if (cap_hov) {
        hud_fill_rounded_rect(g_renderer, g_btn_caps_ime_rect, (int)(6 * sc), (SDL_Color){ 255, 255, 255, 16 });
    }
    hud_draw_text(g_renderer, ix + (int)(4 * sc), cur_y + (row_h - text_h) / 2, "Caps -> macOS IME", ts, white);
    draw_macos_toggle(ix + iw - sw_w - (int)(2 * sc), cur_y + (row_h - sw_h) / 2, sw_w, sw_h, g_caps_to_ime, cap_hov, cap_prs);
    cur_y += row_h + (int)(6 * sc);

    /* Fill Screen (no black bars) Switch Row */
    g_btn_fill_screen_rect = (SDL_Rect){ ix, cur_y, iw, row_h };
    bool fl_hov = hud_pt_in_rect(g_mouse_px, g_mouse_py, g_btn_fill_screen_rect);
    bool fl_prs = (g_pressed_btn == HUD_BTN_FILL_SCREEN) && fl_hov;
    if (fl_hov) {
        hud_fill_rounded_rect(g_renderer, g_btn_fill_screen_rect, (int)(6 * sc), (SDL_Color){ 255, 255, 255, 16 });
    }
    hud_draw_text(g_renderer, ix + (int)(4 * sc), cur_y + (row_h - text_h) / 2, "Fill Screen", ts, white);
    draw_macos_toggle(ix + iw - sw_w - (int)(2 * sc), cur_y + (row_h - sw_h) / 2, sw_w, sw_h, g_fill_screen, fl_hov, fl_prs);
    cur_y += row_h + gap;

    /* Divider */
    SDL_SetRenderDrawColor(g_renderer, 255, 255, 255, 36);
    SDL_RenderDrawLine(g_renderer, ix, cur_y, ix + iw, cur_y);
    cur_y += (int)(1 * sc) + gap;

    /* Bottom System Actions Row: Ctrl+Alt+Del (or ^C on macOS) | Super (or Spot on macOS) | Disconnect */
    int b_gap = (int)(6 * sc);
    int w_cad = (int)(92 * sc);
    int w_sup = (int)(68 * sc);
    int w_dis = iw - w_cad - w_sup - b_gap * 2;
    g_btn_cad_rect = (SDL_Rect){ ix, cur_y, w_cad, btn_h };
    g_btn_super_rect = (SDL_Rect){ ix + w_cad + b_gap, cur_y, w_sup, btn_h };
    g_btn_disc_rect = (SDL_Rect){ ix + w_cad + w_sup + b_gap * 2, cur_y, w_dis, btn_h };
    draw_panel_btn(g_btn_cad_rect, g_remote_is_macos ? "Ctrl+C" : "C+A+Del", ts, text_h, false, false, HUD_BTN_CAD, sc_i);
    draw_panel_btn(g_btn_super_rect, g_remote_is_macos ? "Spot" : "Super", ts, text_h, false, false, HUD_BTN_SUPER, sc_i);
    draw_panel_btn(g_btn_disc_rect, "Disconnect", ts, text_h, false, true, HUD_BTN_DISC, sc_i);
    cur_y += btn_h;

    if (toast_active) {
        cur_y += (int)(6 * sc);
        int tw = hud_measure_text(g_hud_toast, ts_sm);
        hud_draw_text(g_renderer, px + (pw - tw) / 2, cur_y, g_hud_toast, ts_sm, accent);
    }
#endif
}

static bool map_win_to_out_px(int wx, int wy, int *ox, int *oy) {
    int win_w = 1, win_h = 1, out_w = 1, out_h = 1;
    SDL_GetWindowSize(g_window, &win_w, &win_h);
    SDL_GetRendererOutputSize(g_renderer, &out_w, &out_h);
    if (win_w <= 0) win_w = 1;
    if (win_h <= 0) win_h = 1;
    *ox = (wx * out_w) / win_w;
    *oy = (wy * out_h) / win_h;
    return true;
}

static void send_moonlight_key(uint16_t vk, bool down, char mods, bool extended);
static void raise_all_keys(void);
static void set_relative_mouse(bool enabled);
static void toggle_fullscreen(void);
static void toggle_fill_screen(void);

static void send_ctrl_alt_del(void) {
    send_moonlight_key(0x11, true, MODIFIER_CTRL, false);
    send_moonlight_key(0x12, true, MODIFIER_CTRL | MODIFIER_ALT, false);
    send_moonlight_key(0x2E, true, MODIFIER_CTRL | MODIFIER_ALT, true);
    SDL_Delay(25);
    send_moonlight_key(0x2E, false, MODIFIER_CTRL | MODIFIER_ALT, true);
    send_moonlight_key(0x12, false, MODIFIER_CTRL, false);
    send_moonlight_key(0x11, false, 0, false);
}

static void send_super_key(void) {
    send_moonlight_key(0x5B, true, MODIFIER_META, true);
    SDL_Delay(25);
    send_moonlight_key(0x5B, false, 0, true);
}

static void send_ctrl_c(void) {
    send_moonlight_key(0xA2, true, MODIFIER_CTRL, false);
    SDL_Delay(10);
    send_moonlight_key(0x43, true, MODIFIER_CTRL, false);
    SDL_Delay(20);
    send_moonlight_key(0x43, false, MODIFIER_CTRL, false);
    SDL_Delay(10);
    send_moonlight_key(0xA2, false, 0, false);
}

static void send_cmd_space(void) {
    send_moonlight_key(0x5B, true, MODIFIER_META, true);
    SDL_Delay(10);
    send_moonlight_key(0x20, true, MODIFIER_META, false);
    SDL_Delay(20);
    send_moonlight_key(0x20, false, MODIFIER_META, false);
    SDL_Delay(10);
    send_moonlight_key(0x5B, false, 0, true);
}

static void toggle_swap_ctrl_cmd(void) {
    raise_all_keys();
    g_swap_ctrl_cmd = !g_swap_ctrl_cmd;
    g_hud_dirty = true;
#ifdef _WIN32
    show_hud_toast(g_lang_zh
        ? (g_swap_ctrl_cmd ? "Ctrl ↔ ⌘ 已开启 (Ctrl+C/V 直接复制粘贴)" : "Ctrl ↔ ⌘ 已关闭 (原生 Ctrl)")
        : (g_swap_ctrl_cmd ? "Ctrl <-> Cmd: ON (Ctrl+C/V = Cmd+C/V)" : "Ctrl <-> Cmd: OFF (Native Ctrl)"));
#else
    show_hud_toast(g_swap_ctrl_cmd ? "Ctrl <-> Cmd: ON (Ctrl+C/V = Cmd+C/V)" : "Ctrl <-> Cmd: OFF (Native Ctrl)");
#endif
}

static void send_macos_ime_switch(void) {
    /* macOS WindowServer ignores synthetic CGEvent kVK_CapsLock for input source switching,
       but responds instantaneously to Ctrl+Space (SymbolicHotKey 60). */
    send_moonlight_key(0xA2, true, MODIFIER_CTRL, false);
    SDL_Delay(10);
    send_moonlight_key(0x20, true, MODIFIER_CTRL, false);
    SDL_Delay(20);
    send_moonlight_key(0x20, false, MODIFIER_CTRL, false);
    SDL_Delay(10);
    send_moonlight_key(0xA2, false, 0, false);
}

static void disable_local_ime(SDL_Window *win, bool raise_focus) {
    SDL_StopTextInput();
#ifdef _WIN32
    if (!win) return;
    SDL_SysWMinfo wm;
    SDL_VERSION(&wm.version);
    if (SDL_GetWindowWMInfo(win, &wm) && wm.subsystem == SDL_SYSWM_WINDOWS) {
        HWND hwnd = wm.info.win.window;
        ImmAssociateContext(hwnd, NULL);
        ImmAssociateContextEx(hwnd, NULL, 0);
        if (raise_focus) {
            HINSTANCE hinst = GetModuleHandleW(NULL);
            HANDLE big = LoadImageW(hinst, MAKEINTRESOURCEW(1), IMAGE_ICON, 256, 256, LR_SHARED | LR_DEFAULTSIZE);
            HANDLE small = LoadImageW(hinst, MAKEINTRESOURCEW(1), IMAGE_ICON, 32, 32, LR_SHARED);
            if (big) SendMessageW(hwnd, WM_SETICON, ICON_BIG, (LPARAM)big);
            if (small) SendMessageW(hwnd, WM_SETICON, ICON_SMALL, (LPARAM)small);
            ShowWindow(hwnd, SW_SHOW);
            SetForegroundWindow(hwnd);
            SetFocus(hwnd);
        }
    }
#else
    (void)win;
    (void)raise_focus;
#endif
}

static bool ascii_strcasestr(const char *hay, const char *needle) {
    if (!hay || !needle || !needle[0]) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            i++;
        }
        if (i == nlen) return true;
    }
    return false;
}

static HudBtnId hit_test_hud(int px, int py) {
    if (hud_pt_in_rect(px, py, g_pill_rect)) return HUD_BTN_PILL;
    if (hud_pt_in_rect(px, py, g_orb_rect) || hud_pt_in_rect(px, py, g_orb_hit_rect)) return HUD_BTN_ORB;
    if (g_menu_open && hud_pt_in_rect(px, py, g_panel_rect)) {
        if (hud_pt_in_rect(px, py, g_btn_close_rect))    return HUD_BTN_CLOSE;
        if (hud_pt_in_rect(px, py, g_btn_fs_rect))       return HUD_BTN_FS;
        if (hud_pt_in_rect(px, py, g_btn_mouse_rect))    return HUD_BTN_MOUSE;
        if (hud_pt_in_rect(px, py, g_btn_swap_cmd_rect)) return HUD_BTN_SWAP_CMD;
        if (hud_pt_in_rect(px, py, g_btn_caps_ime_rect)) return HUD_BTN_CAPS_IME;
        if (hud_pt_in_rect(px, py, g_btn_fill_screen_rect)) return HUD_BTN_FILL_SCREEN;
        if (hud_pt_in_rect(px, py, g_btn_cad_rect))      return HUD_BTN_CAD;
        if (hud_pt_in_rect(px, py, g_btn_super_rect))    return HUD_BTN_SUPER;
        if (hud_pt_in_rect(px, py, g_btn_disc_rect))     return HUD_BTN_DISC;
    }
    return HUD_BTN_NONE;
}

static bool handle_hud_mouse_move(int wx, int wy) {
    int px = 0, py = 0;
    map_win_to_out_px(wx, wy, &px, &py);
    g_mouse_px = px;
    g_mouse_py = py;

    if (g_orb_dragging) {
        g_orb_drag_dx = px - g_orb_drag_start_x;
        g_orb_drag_dy = py - g_orb_drag_start_y;
        if (abs(g_orb_drag_dx) >= 8 || abs(g_orb_drag_dy) >= 8) {
            g_orb_drag_moved = true;
        }
        g_hud_dirty = true;
        return true;
    }

    bool now_hover = hud_pt_in_rect(px, py, g_orb_rect) || hud_pt_in_rect(px, py, g_orb_hit_rect);
    if (now_hover != g_orb_hover) {
        g_orb_hover = now_hover;
        g_hud_dirty = true;
    }
    if (g_menu_open || g_pressed_btn != HUD_BTN_NONE || hud_pt_in_rect(px, py, g_pill_rect)) {
        g_hud_dirty = true;
    }
    return (g_menu_open && hud_pt_in_rect(px, py, g_panel_rect)) || now_hover;
}

static bool handle_hud_mouse_down(int wx, int wy, Uint8 button) {
    if (g_relative_mouse) return false;
    int px = 0, py = 0;
    map_win_to_out_px(wx, wy, &px, &py);
    g_mouse_px = px;
    g_mouse_py = py;

    HudBtnId hit = hit_test_hud(px, py);
    if (hit == HUD_BTN_ORB) {
        if (button == SDL_BUTTON_LEFT) {
            g_pressed_btn = HUD_BTN_ORB;
            g_orb_dragging = true;
            g_orb_drag_moved = false;
            g_orb_drag_start_x = px;
            g_orb_drag_start_y = py;
            g_orb_drag_dx = 0;
            g_orb_drag_dy = 0;
            g_hud_dirty = true;
        }
        return true;
    }
    if (hit != HUD_BTN_NONE) {
        if (button == SDL_BUTTON_LEFT) {
            g_pressed_btn = hit;
            g_hud_dirty = true;
        }
        return true;
    }
    if (g_menu_open && hud_pt_in_rect(px, py, g_panel_rect)) {
        return true;
    }
    if (g_menu_open && button == SDL_BUTTON_LEFT) {
        g_menu_open = false;
        g_pressed_btn = HUD_BTN_NONE;
        g_hud_dirty = true;
    }
    return false;
}

static void handle_hud_mouse_up(int wx, int wy, Uint8 button) {
    if (button != SDL_BUTTON_LEFT) return;
    int px = 0, py = 0;
    map_win_to_out_px(wx, wy, &px, &py);
    g_mouse_px = px;
    g_mouse_py = py;

    HudBtnId active = g_pressed_btn;
    g_pressed_btn = HUD_BTN_NONE;

    if (g_orb_dragging) {
        int out_w = 1, out_h = 1;
        SDL_GetRendererOutputSize(g_renderer, &out_w, &out_h);
        if (g_orb_drag_moved) {
            int final_cx = g_orb_rect.x + g_orb_rect.w / 2;
            int final_cy = g_orb_rect.y + g_orb_rect.h / 2;
            g_orb_docked_right = (final_cx >= out_w / 2);
            float r = (float)final_cy / (float)(out_h > 0 ? out_h : 1);
            if (r < 0.08f) r = 0.08f;
            if (r > 0.92f) r = 0.92f;
            g_orb_y_ratio = r;
        } else {
            g_menu_open = !g_menu_open;
        }
        g_orb_dragging = false;
        g_orb_drag_moved = false;
        g_orb_drag_dx = 0;
        g_orb_drag_dy = 0;
        g_hud_dirty = true;
        return;
    }

    if (active == HUD_BTN_NONE) return;
    HudBtnId released = hit_test_hud(px, py);
    g_hud_dirty = true;
    if (released != active) return;

    switch (active) {
        case HUD_BTN_PILL:
            g_hud_toast_until = 0;
            break;
        case HUD_BTN_CLOSE:
            g_menu_open = false;
            break;
        case HUD_BTN_FS:
            g_menu_open = false;
            toggle_fullscreen();
            break;
        case HUD_BTN_MOUSE:
            g_menu_open = false;
            set_relative_mouse(!g_relative_mouse);
            break;
        case HUD_BTN_SWAP_CMD:
            toggle_swap_ctrl_cmd();
            break;
        case HUD_BTN_CAPS_IME:
            g_caps_to_ime = !g_caps_to_ime;
#ifdef _WIN32
            show_hud_toast(g_lang_zh
                ? (g_caps_to_ime ? "CapsLock 切换输入法 · 开" : "CapsLock 切换输入法 · 关")
                : (g_caps_to_ime ? "Caps -> IME: ON" : "Caps -> IME: OFF"));
#else
            show_hud_toast(g_caps_to_ime ? "Caps -> IME: ON" : "Caps -> IME: OFF");
#endif
            break;
        case HUD_BTN_FILL_SCREEN:
            toggle_fill_screen();
            break;
        case HUD_BTN_CAD:
            if (g_remote_is_macos) {
                send_ctrl_c();
#ifdef _WIN32
                show_hud_toast(g_lang_zh ? "已发送 ⌃C (终端中断)" : "Sent ^C (Interrupt)");
#else
                show_hud_toast("Sent ^C (Interrupt)");
#endif
            } else {
                send_ctrl_alt_del();
#ifdef _WIN32
                show_hud_toast(g_lang_zh ? "已发送 Ctrl+Alt+Del" : "Sent Ctrl+Alt+Del");
#else
                show_hud_toast("Sent Ctrl+Alt+Del");
#endif
            }
            break;
        case HUD_BTN_SUPER:
            if (g_remote_is_macos) {
                send_cmd_space();
#ifdef _WIN32
                show_hud_toast(g_lang_zh ? "已发送 ⌘+Space (聚焦搜索)" : "Sent Cmd+Space (Spotlight)");
#else
                show_hud_toast("Sent Cmd+Space (Spotlight)");
#endif
            } else {
                send_super_key();
#ifdef _WIN32
                show_hud_toast(g_lang_zh ? "已发送 Win 键" : "Sent Super Key");
#else
                show_hud_toast("Sent Super Key");
#endif
            }
            break;
        case HUD_BTN_DISC:
            raise_all_keys();
            g_running = false;
            break;
        default:
            break;
    }
}

static void handle_sigint(int sig) {
    (void)sig;
    g_running = false;
    if (g_connecting) {
        LiInterruptConnection();
    }
}

/* ---- FFmpeg HW decode selection ---- */
static const AVCodec *find_sw_decoder_for_codec(enum AVCodecID codec_id) {
    if (codec_id == AV_CODEC_ID_AV1) {
        const AVCodec *dav1d = avcodec_find_decoder_by_name("libdav1d");
        if (dav1d) return dav1d;
    }
    return avcodec_find_decoder(codec_id);
}

static enum AVPixelFormat hw_get_format(AVCodecContext *ctx, const enum AVPixelFormat *pix_fmts) {
    (void)ctx;
    if (g_hw_pix_fmt != AV_PIX_FMT_NONE) {
        for (const enum AVPixelFormat *p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
            if (*p == g_hw_pix_fmt) {
                return *p;
            }
        }
        fprintf(stderr, "[nodedeck-stream] Hardware pixel format unavailable (%s), falling back to software\n", g_decoder_backend);
        fflush(stderr);
        g_hw_pix_fmt = AV_PIX_FMT_NONE;
        snprintf(g_decoder_backend, sizeof(g_decoder_backend), "SW");
    }
    /* Select the first software pixel format (prefer NV12 / YUV420P) — NEVER return an unsupported HW format */
    enum AVPixelFormat fallback_sw = AV_PIX_FMT_NONE;
    for (const enum AVPixelFormat *p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_YUV420P || *p == AV_PIX_FMT_NV12) {
            return *p;
        }
        const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(*p);
        if (desc && !(desc->flags & AV_PIX_FMT_FLAG_HWACCEL) && fallback_sw == AV_PIX_FMT_NONE) {
            fallback_sw = *p;
        }
    }
    return fallback_sw != AV_PIX_FMT_NONE ? fallback_sw : pix_fmts[0];
}

static bool try_init_hwaccel(const AVCodec *codec, AVCodecContext *ctx, enum AVHWDeviceType type, const char *label) {
    enum AVPixelFormat target_fmt = AV_PIX_FMT_NONE;
    for (int i = 0;; i++) {
        const AVCodecHWConfig *cfg = avcodec_get_hw_config(codec, i);
        if (!cfg) break;
        if ((cfg->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) && cfg->device_type == type) {
            target_fmt = cfg->pix_fmt;
            break;
        }
    }
    if (target_fmt == AV_PIX_FMT_NONE) {
        return false;
    }

    AVBufferRef *hw_ctx = NULL;
    if (av_hwdevice_ctx_create(&hw_ctx, type, NULL, NULL, 0) < 0 || !hw_ctx) {
        return false;
    }

    g_hw_device_ctx = hw_ctx;
    g_hw_pix_fmt = target_fmt;
    ctx->hw_device_ctx = av_buffer_ref(hw_ctx);
    ctx->extra_hw_frames = 4;
    ctx->get_format = hw_get_format;
    snprintf(g_decoder_backend, sizeof(g_decoder_backend), "%s", label);
    fprintf(stderr, "[nodedeck-stream] Enabled %s hardware decoder\n", label);
    fflush(stderr);
    return true;
}

static int video_setup(int videoFormat, int width, int height, int redrawRate, void *context, int drFlags) {
    (void)redrawRate;
    (void)context;
    (void)drFlags;

    enum AVCodecID codec_id = AV_CODEC_ID_H264;
    if (videoFormat & VIDEO_FORMAT_MASK_AV1) {
        codec_id = AV_CODEC_ID_AV1;
    } else if (videoFormat & VIDEO_FORMAT_MASK_H265) {
        codec_id = AV_CODEC_ID_HEVC;
    }
    g_codec_id = codec_id;

    bool force_sw = (strcmp(g_hwaccel_pref, "none") == 0 || strcmp(g_hwaccel_pref, "sw") == 0);
    g_codec = force_sw ? find_sw_decoder_for_codec(codec_id) : avcodec_find_decoder(codec_id);
    if (!g_codec) {
        g_codec = find_sw_decoder_for_codec(codec_id);
    }
    if (!g_codec) {
        fprintf(stderr, "[nodedeck-stream] Failed to find FFmpeg decoder for codec %d\n", codec_id);
        return -1;
    }

    g_codec_ctx = avcodec_alloc_context3(g_codec);
    if (!g_codec_ctx) return -2;

    g_codec_ctx->width = width;
    g_codec_ctx->height = height;
    g_codec_ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
    g_codec_ctx->flags2 |= AV_CODEC_FLAG2_FAST;

    g_hw_device_ctx = NULL;
    g_hw_pix_fmt = AV_PIX_FMT_NONE;
    snprintf(g_decoder_backend, sizeof(g_decoder_backend), "SW");

    bool hw_ok = false;
    if (!force_sw) {
#ifdef _WIN32
        if (strcmp(g_hwaccel_pref, "d3d11va") == 0) {
            hw_ok = try_init_hwaccel(g_codec, g_codec_ctx, AV_HWDEVICE_TYPE_D3D11VA, "D3D11VA");
        } else if (strcmp(g_hwaccel_pref, "dxva2") == 0) {
            hw_ok = try_init_hwaccel(g_codec, g_codec_ctx, AV_HWDEVICE_TYPE_DXVA2, "DXVA2");
        } else if (strcmp(g_hwaccel_pref, "cuda") == 0) {
            hw_ok = try_init_hwaccel(g_codec, g_codec_ctx, AV_HWDEVICE_TYPE_CUDA, "CUDA");
        } else {
            /* auto on Windows: D3D11VA (Intel/AMD/NVIDIA) -> DXVA2 -> CUDA/NVDEC */
            hw_ok = try_init_hwaccel(g_codec, g_codec_ctx, AV_HWDEVICE_TYPE_D3D11VA, "D3D11VA");
            if (!hw_ok) {
                hw_ok = try_init_hwaccel(g_codec, g_codec_ctx, AV_HWDEVICE_TYPE_DXVA2, "DXVA2");
            }
            if (!hw_ok) {
                hw_ok = try_init_hwaccel(g_codec, g_codec_ctx, AV_HWDEVICE_TYPE_CUDA, "CUDA");
            }
        }
#else
        if (strcmp(g_hwaccel_pref, "vaapi") == 0) {
            hw_ok = try_init_hwaccel(g_codec, g_codec_ctx, AV_HWDEVICE_TYPE_VAAPI, "VAAPI");
        } else if (strcmp(g_hwaccel_pref, "cuda") == 0) {
            hw_ok = try_init_hwaccel(g_codec, g_codec_ctx, AV_HWDEVICE_TYPE_CUDA, "CUDA");
        } else {
            /* auto: prefer VAAPI on Intel/AMD Linux, then CUDA/NVDEC on NVIDIA */
            hw_ok = try_init_hwaccel(g_codec, g_codec_ctx, AV_HWDEVICE_TYPE_VAAPI, "VAAPI");
            if (!hw_ok) {
                hw_ok = try_init_hwaccel(g_codec, g_codec_ctx, AV_HWDEVICE_TYPE_CUDA, "CUDA");
            }
        }
#endif
    }

    if (!hw_ok) {
        if (codec_id == AV_CODEC_ID_AV1) {
            const AVCodec *sw_av1 = find_sw_decoder_for_codec(AV_CODEC_ID_AV1);
            if (sw_av1 && sw_av1 != g_codec) {
                avcodec_free_context(&g_codec_ctx);
                g_codec = sw_av1;
                g_codec_ctx = avcodec_alloc_context3(g_codec);
                if (!g_codec_ctx) return -2;
                g_codec_ctx->width = width;
                g_codec_ctx->height = height;
                g_codec_ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
                g_codec_ctx->flags2 |= AV_CODEC_FLAG2_FAST;
            }
        }
        g_codec_ctx->thread_count = 4;
        g_codec_ctx->thread_type = FF_THREAD_SLICE;
    } else {
        g_codec_ctx->thread_count = 1;
    }

    if (avcodec_open2(g_codec_ctx, g_codec, NULL) < 0) {
        fprintf(stderr, "[nodedeck-stream] Failed to open FFmpeg decoder (%s)\n", g_decoder_backend);
        if (hw_ok) {
            /* Retry pure software cleanly */
            avcodec_free_context(&g_codec_ctx);
            av_buffer_unref(&g_hw_device_ctx);
            g_hw_pix_fmt = AV_PIX_FMT_NONE;
            snprintf(g_decoder_backend, sizeof(g_decoder_backend), "SW");
            g_codec = find_sw_decoder_for_codec(codec_id);
            if (!g_codec) return -3;
            g_codec_ctx = avcodec_alloc_context3(g_codec);
            if (!g_codec_ctx) return -2;
            g_codec_ctx->width = width;
            g_codec_ctx->height = height;
            g_codec_ctx->thread_count = 4;
            g_codec_ctx->thread_type = FF_THREAD_SLICE;
            g_codec_ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
            g_codec_ctx->flags2 |= AV_CODEC_FLAG2_FAST;
            if (avcodec_open2(g_codec_ctx, g_codec, NULL) < 0) {
                return -3;
            }
        } else {
            return -3;
        }
    }

    g_avframe = av_frame_alloc();
    g_sw_frame = av_frame_alloc();
    g_present_frame = av_frame_alloc();
    g_render_frame = av_frame_alloc();
    g_avpkt = av_packet_alloc();
    g_video_w = width;
    g_video_h = height;
    g_has_submitted_idr = false;
    g_hw_consecutive_errors = 0;
    g_submitted_without_output = 0;
    g_pending_decoder_flush = false;
    g_pending_hw_fallback = false;
    return 0;
}

static bool fallback_decoder_to_software(const char *reason) {
    if (!g_codec_ctx) return false;
    int w = g_video_w > 0 ? g_video_w : g_codec_ctx->width;
    int h = g_video_h > 0 ? g_video_h : g_codec_ctx->height;
    fprintf(stderr, "[nodedeck-stream] HW decoder (%s) fallback to SW: %s\n", g_decoder_backend, reason ? reason : "error");
    fflush(stderr);
    avcodec_free_context(&g_codec_ctx);
    if (g_hw_device_ctx) {
        av_buffer_unref(&g_hw_device_ctx);
    }
    g_hw_pix_fmt = AV_PIX_FMT_NONE;
    g_hw_consecutive_errors = 0;
    g_submitted_without_output = 0;
    g_pending_hw_fallback = false;
    snprintf(g_decoder_backend, sizeof(g_decoder_backend), "SW");
    const AVCodec *sw_codec = find_sw_decoder_for_codec(g_codec_id);
    if (!sw_codec) return false;
    g_codec = sw_codec;
    g_codec_ctx = avcodec_alloc_context3(g_codec);
    if (!g_codec_ctx) return false;
    g_codec_ctx->width = w;
    g_codec_ctx->height = h;
    g_codec_ctx->thread_count = 4;
    g_codec_ctx->thread_type = FF_THREAD_SLICE;
    g_codec_ctx->flags |= AV_CODEC_FLAG_LOW_DELAY;
    g_codec_ctx->flags2 |= AV_CODEC_FLAG2_FAST;
    if (avcodec_open2(g_codec_ctx, g_codec, NULL) < 0) {
        avcodec_free_context(&g_codec_ctx);
        return false;
    }
    g_has_submitted_idr = false;
    g_hud_dirty = true;
    return true;
}

static void video_cleanup(void) {
    if (g_sws) { sws_freeContext(g_sws); g_sws = NULL; }
    g_sws_src_fmt = AV_PIX_FMT_NONE;
    g_sws_src_w = g_sws_src_h = 0;
    if (g_upload_sws) { sws_freeContext(g_upload_sws); g_upload_sws = NULL; }
    g_upload_sws_w = g_upload_sws_h = 0;
    if (g_upload_iyuv) { av_frame_free(&g_upload_iyuv); }
    if (g_avpkt) { av_packet_free(&g_avpkt); }
    if (g_avframe) { av_frame_free(&g_avframe); }
    if (g_sw_frame) { av_frame_free(&g_sw_frame); }
    if (g_present_frame) { av_frame_free(&g_present_frame); }
    if (g_render_frame) { av_frame_free(&g_render_frame); }
    if (g_codec_ctx) { avcodec_free_context(&g_codec_ctx); }
    if (g_hw_device_ctx) { av_buffer_unref(&g_hw_device_ctx); }
    g_hw_pix_fmt = AV_PIX_FMT_NONE;
    free(g_decode_buf);
    g_decode_buf = NULL;
    g_decode_buf_cap = 0;
}

static int drain_decoded_frames(uint64_t pkt_bytes, int *out_frames, bool *out_hw_fallback) {
    *out_frames = 0;
    *out_hw_fallback = false;
    for (;;) {
        int rrc = avcodec_receive_frame(g_codec_ctx, g_avframe);
        if (rrc == AVERROR(EAGAIN) || rrc == AVERROR_EOF) {
            return 0;
        }
        if (rrc < 0) {
            av_frame_unref(g_avframe);
            return rrc;
        }

        AVFrame *src = g_avframe;
        if (g_hw_pix_fmt != AV_PIX_FMT_NONE && g_avframe->format == g_hw_pix_fmt) {
            av_frame_unref(g_sw_frame);
            int trc = av_hwframe_transfer_data(g_sw_frame, g_avframe, 0);
            /* Immediately release the HW surface back to D3D11VA/DXVA2/VAAPI/CUDA pool */
            av_frame_unref(g_avframe);
            if (trc < 0) {
                g_hw_consecutive_errors++;
                if (g_hw_consecutive_errors >= 4 && fallback_decoder_to_software("hwframe transfer failed")) {
                    *out_hw_fallback = true;
                    return -1;
                }
                continue;
            }
            src = g_sw_frame;
        }

        g_hw_consecutive_errors = 0;
        g_submitted_without_output = 0;
        (*out_frames)++;

        SDL_LockMutex(g_frame_mutex);
        g_stat_frames++;
        g_total_decoded_frames++;
        if (g_total_decoded_frames == 1) {
            fprintf(stderr, "[nodedeck-stream] FIRST_FRAME_DECODED width=%d height=%d backend=%s\n",
                    src->width, src->height, g_decoder_backend);
            fflush(stderr);
        }
        if (*out_frames == 1) {
            g_stat_bytes += pkt_bytes;
        }
        g_video_w = src->width;
        g_video_h = src->height;

        if (g_texture_pipe_mode) {
            SDL_UnlockMutex(g_frame_mutex);
            texpipe_enqueue_frame(src);
        } else {
            /* Zero-sws fast path for NV12 and YUV420P */
            if (src->format == AV_PIX_FMT_NV12 || src->format == AV_PIX_FMT_YUV420P) {
                av_frame_unref(g_present_frame);
                if (av_frame_ref(g_present_frame, src) == 0) {
                    g_has_new_frame = true;
                }
            } else {
                /* Rare fallback (e.g., 10-bit or YUVJ420P) -> convert to YUV420P */
                if (g_present_frame->format != AV_PIX_FMT_YUV420P ||
                    g_present_frame->width != src->width ||
                    g_present_frame->height != src->height ||
                    !av_frame_is_writable(g_present_frame)) {
                    av_frame_unref(g_present_frame);
                    g_present_frame->format = AV_PIX_FMT_YUV420P;
                    g_present_frame->width = src->width;
                    g_present_frame->height = src->height;
                    av_frame_get_buffer(g_present_frame, 32);
                }
                if (!g_sws || g_sws_src_fmt != (enum AVPixelFormat)src->format ||
                    g_sws_src_w != src->width || g_sws_src_h != src->height) {
                    if (g_sws) sws_freeContext(g_sws);
                    g_sws_src_fmt = (enum AVPixelFormat)src->format;
                    g_sws_src_w = src->width;
                    g_sws_src_h = src->height;
                    g_sws = sws_getContext(
                        src->width, src->height, (enum AVPixelFormat)src->format,
                        src->width, src->height, AV_PIX_FMT_YUV420P,
                        SWS_FAST_BILINEAR, NULL, NULL, NULL
                    );
                }
                if (g_sws) {
                    sws_scale(
                        g_sws,
                        (const uint8_t *const *)src->data, src->linesize,
                        0, src->height,
                        g_present_frame->data, g_present_frame->linesize
                    );
                    g_has_new_frame = true;
                }
            }
            SDL_UnlockMutex(g_frame_mutex);
        }

        if (src == g_avframe) {
            av_frame_unref(g_avframe);
        }
    }
}

static int video_submit_decode_unit(PDECODE_UNIT decodeUnit) {
    if (!decodeUnit || !g_codec_ctx) return DR_OK;

    /* Handle main-thread watchdog recovery requests safely on the decoder thread */
    if (g_pending_hw_fallback) {
        g_pending_hw_fallback = false;
        g_pending_decoder_flush = false;
        if (g_hw_pix_fmt != AV_PIX_FMT_NONE && fallback_decoder_to_software("watchdog stall fallback")) {
            return DR_NEED_IDR;
        }
    }
    if (g_pending_decoder_flush) {
        g_pending_decoder_flush = false;
        avcodec_flush_buffers(g_codec_ctx);
        g_has_submitted_idr = false;
        g_submitted_without_output = 0;
        if (decodeUnit->frameType != FRAME_TYPE_IDR) {
            return DR_NEED_IDR;
        }
    }

    SDL_LockMutex(g_frame_mutex);
    g_stat_submitted++;
    SDL_UnlockMutex(g_frame_mutex);

    if (decodeUnit->frameType == FRAME_TYPE_IDR) {
        g_has_submitted_idr = true;
    } else if (!g_has_submitted_idr) {
        return DR_NEED_IDR;
    }

    size_t needed = (size_t)decodeUnit->fullLength + AV_INPUT_BUFFER_PADDING_SIZE;
    if (needed > g_decode_buf_cap) {
        uint8_t *nb = (uint8_t *)realloc(g_decode_buf, needed);
        if (!nb) return DR_NEED_IDR;
        g_decode_buf = nb;
        g_decode_buf_cap = needed;
    }

    size_t offset = 0;
    for (PLENTRY entry = decodeUnit->bufferList; entry != NULL; entry = entry->next) {
        if (entry->data && entry->length > 0) {
            memcpy(g_decode_buf + offset, entry->data, (size_t)entry->length);
            offset += (size_t)entry->length;
        }
    }
    memset(g_decode_buf + offset, 0, AV_INPUT_BUFFER_PADDING_SIZE);

    av_packet_unref(g_avpkt);
    g_avpkt->data = g_decode_buf;
    g_avpkt->size = (int)offset;

    uint64_t t_dec_start = SDL_GetPerformanceCounter();
    int total_out = 0;
    bool did_fallback = false;
    int src = avcodec_send_packet(g_codec_ctx, g_avpkt);
    if (src == AVERROR(EAGAIN)) {
        /* Drain pending output frames first, then retry sending this packet once */
        int drained = 0;
        drain_decoded_frames((uint64_t)decodeUnit->fullLength, &drained, &did_fallback);
        total_out += drained;
        if (did_fallback) {
            return DR_NEED_IDR;
        }
        src = avcodec_send_packet(g_codec_ctx, g_avpkt);
    }

    if (src < 0) {
        if (g_hw_pix_fmt != AV_PIX_FMT_NONE) {
            g_hw_consecutive_errors++;
            if (g_hw_consecutive_errors >= 4 && fallback_decoder_to_software("avcodec_send_packet error")) {
                return DR_NEED_IDR;
            }
        }
        avcodec_flush_buffers(g_codec_ctx);
        g_has_submitted_idr = false;
        return DR_NEED_IDR;
    }

    int out_now = 0;
    int drc = drain_decoded_frames((uint64_t)decodeUnit->fullLength, &out_now, &did_fallback);
    total_out += out_now;
    if (did_fallback) {
        return DR_NEED_IDR;
    }
    if (drc < 0) {
        if (g_hw_pix_fmt != AV_PIX_FMT_NONE) {
            g_hw_consecutive_errors++;
            if (g_hw_consecutive_errors >= 4 && fallback_decoder_to_software("avcodec_receive_frame error")) {
                return DR_NEED_IDR;
            }
        }
        avcodec_flush_buffers(g_codec_ctx);
        g_has_submitted_idr = false;
        return DR_NEED_IDR;
    }

    if (total_out > 0) {
        uint64_t freq = SDL_GetPerformanceFrequency();
        if (freq > 0) {
            double dec_ms = ((double)(SDL_GetPerformanceCounter() - t_dec_start) * 1000.0) / (double)freq;
            SDL_LockMutex(g_frame_mutex);
            g_stat_decode_ms_sum += dec_ms;
            g_stat_decode_ms_cnt += (uint32_t)total_out;
            SDL_UnlockMutex(g_frame_mutex);
        }
    }

    if (total_out == 0) {
        g_submitted_without_output++;
        /* Silent HW decoder wedge detector: packets are arriving & accepted, yet 0 frames come out */
        if (g_hw_pix_fmt != AV_PIX_FMT_NONE && g_submitted_without_output >= 12) {
            if (fallback_decoder_to_software("0 frames output across 12 decode units")) {
                return DR_NEED_IDR;
            }
        } else if (g_submitted_without_output >= 24) {
            fprintf(stderr, "[nodedeck-stream] Decoder produced 0 frames across %d decode units, flushing & requesting IDR\n",
                    g_submitted_without_output);
            fflush(stderr);
            avcodec_flush_buffers(g_codec_ctx);
            g_has_submitted_idr = false;
            g_submitted_without_output = 0;
            return DR_NEED_IDR;
        }
    }

    return DR_OK;
}

/* ---- Audio ---- */
static int audio_init(int audioConfiguration, const POPUS_MULTISTREAM_CONFIGURATION opusConfig, void *context, int arFlags) {
    (void)audioConfiguration;
    (void)context;
    (void)arFlags;
    if (!opusConfig) return -1;

    int err = 0;
    g_opus = opus_multistream_decoder_create(
        opusConfig->sampleRate,
        opusConfig->channelCount,
        opusConfig->streams,
        opusConfig->coupledStreams,
        opusConfig->mapping,
        &err
    );
    if (err != OPUS_OK || !g_opus) return -2;

    g_audio_channels = opusConfig->channelCount;
    g_audio_samples_per_frame = opusConfig->samplesPerFrame;

    SDL_AudioSpec want;
    SDL_zero(want);
    want.freq = opusConfig->sampleRate;
    want.format = AUDIO_S16SYS;
    want.channels = (Uint8)opusConfig->channelCount;
    want.samples = (Uint16)opusConfig->samplesPerFrame;
    g_audio_dev = SDL_OpenAudioDevice(NULL, 0, &want, NULL, 0);
    if (g_audio_dev != 0) {
        SDL_PauseAudioDevice(g_audio_dev, 0);
    }
    return 0;
}

static void audio_cleanup(void) {
    if (g_audio_dev != 0) {
        SDL_CloseAudioDevice(g_audio_dev);
        g_audio_dev = 0;
    }
    if (g_opus) {
        opus_multistream_decoder_destroy(g_opus);
        g_opus = NULL;
    }
}

static void audio_decode_and_play(char *sampleData, int sampleLength) {
    if (!g_opus || g_audio_dev == 0 || !sampleData || sampleLength <= 0) return;
    int16_t pcm[4096];
    int frames = opus_multistream_decode(g_opus, (const unsigned char *)sampleData, sampleLength, pcm, g_audio_samples_per_frame, 0);
    if (frames > 0 && !g_audio_muted) {
        if (SDL_GetQueuedAudioSize(g_audio_dev) < (Uint32)(frames * g_audio_channels * 2 * 6)) {
            SDL_QueueAudio(g_audio_dev, pcm, (Uint32)(frames * g_audio_channels * sizeof(int16_t)));
        }
    }
}

static volatile bool g_remote_terminated = false;
static int g_terminated_code = 0;
static char g_exit_file[512] = "";

static void conn_terminated(int errorCode) {
    g_remote_terminated = true;
    g_terminated_code = errorCode;
    fprintf(stderr, "[nodedeck-stream] Stream terminated by remote/network (code %d)\n", errorCode);
    fflush(stderr);
    g_running = false;
}

static void stage_failed(int stage, int errorCode) {
    fprintf(stderr, "[nodedeck-stream] Stage %s (%d) failed: %d\n", LiGetStageName(stage), stage, errorCode);
    fflush(stderr);
}

static void conn_log_message(const char *format, ...) {
    static Uint32 last_log_tick = 0;
    static int burst_count = 0;
    char buf[512];
    va_list ap;
    va_start(ap, format);
    vsnprintf(buf, sizeof(buf), format, ap);
    va_end(ap);
    if (!ascii_strcasestr(buf, "corrupt") &&
        !ascii_strcasestr(buf, "dropped") &&
        !ascii_strcasestr(buf, "idr") &&
        !ascii_strcasestr(buf, "error") &&
        !ascii_strcasestr(buf, "fail") &&
        !ascii_strcasestr(buf, "timeout") &&
        !ascii_strcasestr(buf, "terminat") &&
        !ascii_strcasestr(buf, "fec") &&
        !ascii_strcasestr(buf, "ref")) {
        return;
    }
    Uint32 now = SDL_GetTicks();
    if (now - last_log_tick >= 2000) {
        last_log_tick = now;
        burst_count = 0;
    }
    if (burst_count < 8) {
        burst_count++;
        size_t len = strlen(buf);
        while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) {
            buf[--len] = '\0';
        }
        if (len > 0) {
            fprintf(stderr, "[moonlight] %s\n", buf);
            fflush(stderr);
        }
    }
}

static int hex_to_bytes(const char *hex, uint8_t *out, size_t max_len) {
    size_t len = strlen(hex);
    if (len / 2 > max_len) return -1;
    for (size_t i = 0; i < len / 2; i++) {
        unsigned int v = 0;
        if (sscanf(hex + 2 * i, "%2x", &v) != 1) return -1;
        out[i] = (uint8_t)v;
    }
    return (int)(len / 2);
}

/* ---- Native Moonlight Keyboard Engine ---- */
static uint16_t sdl_scancode_to_vk(SDL_Scancode sc, bool *is_extended) {
    *is_extended = false;
    if (sc >= SDL_SCANCODE_A && sc <= SDL_SCANCODE_Z) {
        return (uint16_t)(0x41 + (sc - SDL_SCANCODE_A));
    }
    if (sc >= SDL_SCANCODE_1 && sc <= SDL_SCANCODE_9) {
        return (uint16_t)(0x31 + (sc - SDL_SCANCODE_1));
    }
    if (sc == SDL_SCANCODE_0) return 0x30;
    if (sc >= SDL_SCANCODE_F1 && sc <= SDL_SCANCODE_F12) {
        return (uint16_t)(0x70 + (sc - SDL_SCANCODE_F1));
    }
    if (sc >= SDL_SCANCODE_F13 && sc <= SDL_SCANCODE_F24) {
        return (uint16_t)(0x7C + (sc - SDL_SCANCODE_F13));
    }

    switch (sc) {
        case SDL_SCANCODE_RETURN:       return 0x0D;
        case SDL_SCANCODE_ESCAPE:       return 0x1B;
        case SDL_SCANCODE_BACKSPACE:    return 0x08;
        case SDL_SCANCODE_TAB:          return 0x09;
        case SDL_SCANCODE_SPACE:        return 0x20;
        case SDL_SCANCODE_MINUS:        return 0xBD;
        case SDL_SCANCODE_EQUALS:       return 0xBB;
        case SDL_SCANCODE_LEFTBRACKET:  return 0xDB;
        case SDL_SCANCODE_RIGHTBRACKET: return 0xDD;
        case SDL_SCANCODE_BACKSLASH:    return 0xDC;
        case SDL_SCANCODE_NONUSHASH:    return 0xDC;
        case SDL_SCANCODE_SEMICOLON:    return 0xBA;
        case SDL_SCANCODE_APOSTROPHE:   return 0xDE;
        case SDL_SCANCODE_GRAVE:        return 0xC0;
        case SDL_SCANCODE_COMMA:        return 0xBC;
        case SDL_SCANCODE_PERIOD:       return 0xBE;
        case SDL_SCANCODE_SLASH:        return 0xBF;
        case SDL_SCANCODE_CAPSLOCK:     return 0x14;

        case SDL_SCANCODE_PRINTSCREEN:  *is_extended = true; return 0x2C;
        case SDL_SCANCODE_SCROLLLOCK:   return 0x91;
        case SDL_SCANCODE_PAUSE:        return 0x13;
        case SDL_SCANCODE_INSERT:       *is_extended = true; return 0x2D;
        case SDL_SCANCODE_HOME:         *is_extended = true; return 0x24;
        case SDL_SCANCODE_PAGEUP:       *is_extended = true; return 0x21;
        case SDL_SCANCODE_DELETE:       *is_extended = true; return 0x2E;
        case SDL_SCANCODE_END:          *is_extended = true; return 0x23;
        case SDL_SCANCODE_PAGEDOWN:     *is_extended = true; return 0x22;
        case SDL_SCANCODE_RIGHT:        *is_extended = true; return 0x27;
        case SDL_SCANCODE_LEFT:         *is_extended = true; return 0x25;
        case SDL_SCANCODE_DOWN:         *is_extended = true; return 0x28;
        case SDL_SCANCODE_UP:           *is_extended = true; return 0x26;

        case SDL_SCANCODE_NUMLOCKCLEAR: return 0x90;
        case SDL_SCANCODE_KP_DIVIDE:    *is_extended = true; return 0x6F;
        case SDL_SCANCODE_KP_MULTIPLY:  return 0x6A;
        case SDL_SCANCODE_KP_MINUS:     return 0x6D;
        case SDL_SCANCODE_KP_PLUS:      return 0x6B;
        case SDL_SCANCODE_KP_ENTER:     *is_extended = true; return 0x0D;
        case SDL_SCANCODE_KP_1:         return 0x61;
        case SDL_SCANCODE_KP_2:         return 0x62;
        case SDL_SCANCODE_KP_3:         return 0x63;
        case SDL_SCANCODE_KP_4:         return 0x64;
        case SDL_SCANCODE_KP_5:         return 0x65;
        case SDL_SCANCODE_KP_6:         return 0x66;
        case SDL_SCANCODE_KP_7:         return 0x67;
        case SDL_SCANCODE_KP_8:         return 0x68;
        case SDL_SCANCODE_KP_9:         return 0x69;
        case SDL_SCANCODE_KP_0:         return 0x60;
        case SDL_SCANCODE_KP_PERIOD:    return 0x6E;

        case SDL_SCANCODE_LSHIFT:       return 0xA0;
        case SDL_SCANCODE_RSHIFT:       return 0xA1;
        case SDL_SCANCODE_LCTRL:        return 0xA2;
        case SDL_SCANCODE_RCTRL:        *is_extended = true; return 0xA3;
        case SDL_SCANCODE_LALT:         return 0xA4;
        case SDL_SCANCODE_RALT:         *is_extended = true; return 0xA5;
        case SDL_SCANCODE_LGUI:         *is_extended = true; return 0x5B;
        case SDL_SCANCODE_RGUI:         *is_extended = true; return 0x5C;
        case SDL_SCANCODE_APPLICATION:  *is_extended = true; return 0x5D;

        default: return 0;
    }
}

static uint16_t sdl_keycode_to_vk(SDL_Keycode sym, bool *is_extended) {
    *is_extended = false;
    if (sym >= SDLK_a && sym <= SDLK_z) {
        return (uint16_t)(0x41 + (sym - SDLK_a));
    }
    if (sym >= SDLK_0 && sym <= SDLK_9) {
        return (uint16_t)(0x30 + (sym - SDLK_0));
    }
    if (sym >= SDLK_F1 && sym <= SDLK_F12) {
        return (uint16_t)(0x70 + (sym - SDLK_F1));
    }
    switch (sym) {
        case SDLK_RETURN:       return 0x0D;
        case SDLK_ESCAPE:       return 0x1B;
        case SDLK_BACKSPACE:    return 0x08;
        case SDLK_TAB:          return 0x09;
        case SDLK_SPACE:        return 0x20;
        case SDLK_MINUS:        return 0xBD;
        case SDLK_EQUALS:       return 0xBB;
        case SDLK_LEFTBRACKET:  return 0xDB;
        case SDLK_RIGHTBRACKET: return 0xDD;
        case SDLK_BACKSLASH:    return 0xDC;
        case SDLK_SEMICOLON:    return 0xBA;
        case SDLK_QUOTE:        return 0xDE;
        case SDLK_BACKQUOTE:    return 0xC0;
        case SDLK_COMMA:        return 0xBC;
        case SDLK_PERIOD:       return 0xBE;
        case SDLK_SLASH:        return 0xBF;
        case SDLK_CAPSLOCK:     return 0x14;
        case SDLK_INSERT:       *is_extended = true; return 0x2D;
        case SDLK_HOME:         *is_extended = true; return 0x24;
        case SDLK_PAGEUP:       *is_extended = true; return 0x21;
        case SDLK_DELETE:       *is_extended = true; return 0x2E;
        case SDLK_END:          *is_extended = true; return 0x23;
        case SDLK_PAGEDOWN:     *is_extended = true; return 0x22;
        case SDLK_RIGHT:        *is_extended = true; return 0x27;
        case SDLK_LEFT:         *is_extended = true; return 0x25;
        case SDLK_DOWN:         *is_extended = true; return 0x28;
        case SDLK_UP:           *is_extended = true; return 0x26;
        case SDLK_LSHIFT:       return 0xA0;
        case SDLK_RSHIFT:       return 0xA1;
        case SDLK_LCTRL:        return 0xA2;
        case SDLK_RCTRL:        *is_extended = true; return 0xA3;
        case SDLK_LALT:         return 0xA4;
        case SDLK_RALT:         *is_extended = true; return 0xA5;
        case SDLK_LGUI:         *is_extended = true; return 0x5B;
        case SDLK_RGUI:         *is_extended = true; return 0x5C;
        default: return 0;
    }
}

static uint16_t remap_ctrl_cmd_vk(uint16_t vk, bool *is_extended) {
    if (!g_swap_ctrl_cmd) return vk;
    switch (vk) {
        case 0xA2: *is_extended = true;  return 0x5B; /* Left Ctrl  -> Left Command */
        case 0xA3: *is_extended = true;  return 0x5C; /* Right Ctrl -> Right Command */
        case 0x5B: *is_extended = false; return 0xA2; /* Left Win   -> Left Control */
        case 0x5C: *is_extended = true;  return 0xA3; /* Right Win  -> Right Control */
        default: return vk;
    }
}

static char sdl_mods_to_moonlight(SDL_Keymod mod) {
    char m = 0;
    if (mod & KMOD_SHIFT) m |= MODIFIER_SHIFT;
    if (mod & KMOD_ALT)   m |= MODIFIER_ALT;
    if (g_swap_ctrl_cmd) {
        if (mod & KMOD_CTRL) m |= MODIFIER_META;
        if (mod & KMOD_GUI)  m |= MODIFIER_CTRL;
    } else {
        if (mod & KMOD_CTRL) m |= MODIFIER_CTRL;
        if (mod & KMOD_GUI)  m |= MODIFIER_META;
    }
    return m;
}

static void track_key_down(uint16_t vk, bool extended) {
    for (int i = 0; i < g_pressed_count; i++) {
        if (g_pressed_keys[i].vk == vk && g_pressed_keys[i].extended == extended) {
            return;
        }
    }
    if (g_pressed_count < MAX_PRESSED_KEYS) {
        g_pressed_keys[g_pressed_count].vk = vk;
        g_pressed_keys[g_pressed_count].extended = extended;
        g_pressed_count++;
    }
}

static void track_key_up(uint16_t vk, bool extended) {
    for (int i = 0; i < g_pressed_count; i++) {
        if (g_pressed_keys[i].vk == vk && g_pressed_keys[i].extended == extended) {
            g_pressed_keys[i] = g_pressed_keys[g_pressed_count - 1];
            g_pressed_count--;
            return;
        }
    }
}

static void send_moonlight_key(uint16_t vk, bool down, char mods, bool extended) {
    if (extended) {
        mods |= MODIFIER_EXTENDED;
    }
    short encoded = (short)(0x8000 | (vk & 0xFF));
    LiSendKeyboardEvent2(encoded, down ? KEY_ACTION_DOWN : KEY_ACTION_UP, mods, 0);
}

static void raise_all_keys(void) {
    for (int i = g_pressed_count - 1; i >= 0; i--) {
        send_moonlight_key(g_pressed_keys[i].vk, false, 0, g_pressed_keys[i].extended);
    }
    g_pressed_count = 0;
}

/* ---- Aspect-ratio letterbox / fill-screen geometry ---- */
static SDL_Rect compute_letterbox_rect(int container_w, int container_h, int video_w, int video_h) {
    SDL_Rect r = {0, 0, container_w, container_h};
    if (g_fill_screen || container_w <= 0 || container_h <= 0 || video_w <= 0 || video_h <= 0) {
        return r;
    }
    double win_aspect = (double)container_w / (double)container_h;
    double vid_aspect = (double)video_w / (double)video_h;
    if (win_aspect > vid_aspect) {
        r.h = container_h;
        r.w = (int)((double)container_h * vid_aspect + 0.5);
        if (r.w < 1) r.w = 1;
        r.x = (container_w - r.w) / 2;
        r.y = 0;
    } else {
        r.w = container_w;
        r.h = (int)((double)container_w / vid_aspect + 0.5);
        if (r.h < 1) r.h = 1;
        r.x = 0;
        r.y = (container_h - r.h) / 2;
    }
    return r;
}

static void send_absolute_mouse(int mx, int my) {
    int win_w = 1, win_h = 1;
    SDL_GetWindowSize(g_window, &win_w, &win_h);
    SDL_Rect dst = compute_letterbox_rect(win_w, win_h, g_video_w, g_video_h);
    int rel_x = mx - dst.x;
    int rel_y = my - dst.y;
    if (rel_x < 0) rel_x = 0;
    if (rel_y < 0) rel_y = 0;
    if (rel_x >= dst.w) rel_x = dst.w - 1;
    if (rel_y >= dst.h) rel_y = dst.h - 1;
    LiSendMousePositionEvent((short)rel_x, (short)rel_y, (short)dst.w, (short)dst.h);
}

static void set_relative_mouse(bool enabled) {
    g_relative_mouse = enabled;
    SDL_SetRelativeMouseMode(enabled ? SDL_TRUE : SDL_FALSE);
    if (enabled) {
        g_menu_open = false;
        g_orb_dragging = false;
#ifdef _WIN32
        show_hud_toast(g_lang_zh ? "相对鼠标已锁定 · Ctrl+Alt+Shift+M 退出" : "Rel Mouse Locked · Ctrl+Alt+Shift+M to exit");
#else
        show_hud_toast("Rel Mouse Locked · Ctrl+Alt+Shift+M to exit");
#endif
    } else {
#ifdef _WIN32
        show_hud_toast(g_lang_zh ? "已恢复绝对鼠标模式" : "Abs Mouse Restored");
#else
        show_hud_toast("Abs Mouse Restored");
#endif
    }
    g_hud_dirty = true;
    raise_all_keys();
}

static void toggle_fullscreen(void) {
    g_fullscreen = !g_fullscreen;
    SDL_SetWindowFullscreen(g_window, g_fullscreen ? SDL_WINDOW_FULLSCREEN_DESKTOP : 0);
    raise_all_keys();
}

static void toggle_fill_screen(void) {
    g_fill_screen = !g_fill_screen;
#ifdef _WIN32
    show_hud_toast(g_lang_zh
        ? (g_fill_screen ? "铺满屏幕 · 开（无黑边）" : "原始比例 · 已恢复")
        : (g_fill_screen ? "Fill Screen: ON (No Black Bars)" : "Aspect Fit Restored"));
#else
    show_hud_toast(g_fill_screen ? "Fill Screen: ON" : "Aspect Fit Restored");
#endif
    g_hud_dirty = true;
}

/* ---- Direct texture upload (NV12 via SDL_UpdateNVTexture with automatic IYUV fallback) ---- */
static bool upload_frame_to_texture(const AVFrame *frame) {
    if (!frame || frame->width <= 0 || frame->height <= 0) return false;

    const AVFrame *src = frame;
    Uint32 desired_fmt = (src->format == AV_PIX_FMT_NV12 && !g_nv12_tex_broken)
        ? SDL_PIXELFORMAT_NV12
        : SDL_PIXELFORMAT_IYUV;

    if (src->format == AV_PIX_FMT_NV12 && desired_fmt == SDL_PIXELFORMAT_IYUV) {
        /* Fallback path: convert NV12 -> YUV420P on main thread if D3D11 NV12 texture is unsupported */
        if (!g_upload_iyuv) {
            g_upload_iyuv = av_frame_alloc();
        }
        if (!g_upload_iyuv) return false;
        if (g_upload_iyuv->width != src->width || g_upload_iyuv->height != src->height ||
            g_upload_iyuv->format != AV_PIX_FMT_YUV420P) {
            av_frame_unref(g_upload_iyuv);
            g_upload_iyuv->format = AV_PIX_FMT_YUV420P;
            g_upload_iyuv->width = src->width;
            g_upload_iyuv->height = src->height;
            if (av_frame_get_buffer(g_upload_iyuv, 32) < 0) return false;
        }
        if (!g_upload_sws || g_upload_sws_w != src->width || g_upload_sws_h != src->height) {
            if (g_upload_sws) sws_freeContext(g_upload_sws);
            g_upload_sws_w = src->width;
            g_upload_sws_h = src->height;
            g_upload_sws = sws_getContext(
                src->width, src->height, AV_PIX_FMT_NV12,
                src->width, src->height, AV_PIX_FMT_YUV420P,
                SWS_FAST_BILINEAR, NULL, NULL, NULL
            );
        }
        if (!g_upload_sws) return false;
        sws_scale(
            g_upload_sws,
            (const uint8_t *const *)src->data, src->linesize,
            0, src->height,
            g_upload_iyuv->data, g_upload_iyuv->linesize
        );
        src = g_upload_iyuv;
    }

    if (!g_texture || g_tex_w != src->width || g_tex_h != src->height || g_tex_format != desired_fmt) {
        if (g_texture) {
            SDL_DestroyTexture(g_texture);
            g_texture = NULL;
        }
        g_tex_w = src->width;
        g_tex_h = src->height;
        g_tex_format = desired_fmt;
        SDL_SetHint(SDL_HINT_RENDER_SCALE_QUALITY, "1");
        g_texture = SDL_CreateTexture(g_renderer, desired_fmt, SDL_TEXTUREACCESS_STREAMING, g_tex_w, g_tex_h);
        if (!g_texture && desired_fmt == SDL_PIXELFORMAT_NV12) {
            fprintf(stderr, "[nodedeck-stream] SDL NV12 texture unavailable (%s), falling back to IYUV\n", SDL_GetError());
            fflush(stderr);
            g_nv12_tex_broken = true;
            return upload_frame_to_texture(frame);
        }
    }
    if (!g_texture) return false;

    if (desired_fmt == SDL_PIXELFORMAT_IYUV) {
        return SDL_UpdateYUVTexture(
            g_texture, NULL,
            src->data[0], src->linesize[0],
            src->data[1], src->linesize[1],
            src->data[2], src->linesize[2]
        ) == 0;
    } else {
        if (SDL_UpdateNVTexture(
                g_texture, NULL,
                src->data[0], src->linesize[0],
                src->data[1], src->linesize[1]) == 0) {
            return true;
        }
        fprintf(stderr, "[nodedeck-stream] SDL_UpdateNVTexture failed (%s), falling back to IYUV\n", SDL_GetError());
        fflush(stderr);
        g_nv12_tex_broken = true;
        SDL_DestroyTexture(g_texture);
        g_texture = NULL;
        return upload_frame_to_texture(frame);
    }
}

/* ---- Headless Loopback Texture Pipe (NDFR Protocol — Windows & Linux) ---- */

#define NDFR_HEADER_SIZE 9u
#define NDFR_VIDEO_META_SIZE 12u
#define NDFR_KIND_VIDEO 1u
#define NDFR_KIND_TELEMETRY 2u
#define NDFR_KIND_INPUT 3u
#define NDFR_MAX_INCOMING_BYTES (1024u * 1024u)

static void nd_put_u32_le(uint8_t *dst, uint32_t v) {
    dst[0] = (uint8_t)(v & 0xFFu);
    dst[1] = (uint8_t)((v >> 8) & 0xFFu);
    dst[2] = (uint8_t)((v >> 16) & 0xFFu);
    dst[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static uint32_t nd_get_u32_le(const uint8_t *src) {
    return (uint32_t)src[0]
         | ((uint32_t)src[1] << 8)
         | ((uint32_t)src[2] << 16)
         | ((uint32_t)src[3] << 24);
}

static void nd_sock_close(nd_sock_t s) {
    if (s == ND_INVALID_SOCK) return;
#ifdef _WIN32
    closesocket(s);
#else
    close(s);
#endif
}

static void nd_sock_shutdown(nd_sock_t s) {
    if (s == ND_INVALID_SOCK) return;
#ifdef _WIN32
    shutdown(s, SD_BOTH);
#else
    shutdown(s, SHUT_RDWR);
#endif
}

static bool nd_sock_send_all(nd_sock_t s, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        size_t rem = len - off;
        if (rem > (1u << 20)) rem = (1u << 20);
#ifdef _WIN32
        int n = send(s, (const char *)(buf + off), (int)rem, 0);
        if (n <= 0) return false;
        off += (size_t)n;
#else
#ifdef MSG_NOSIGNAL
        int sflags = MSG_NOSIGNAL;
#else
        int sflags = 0;
#endif
        ssize_t n = send(s, buf + off, rem, sflags);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += (size_t)n;
#endif
    }
    return true;
}

static bool nd_sock_recv_exact(nd_sock_t s, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        size_t rem = len - off;
        if (rem > (1u << 20)) rem = (1u << 20);
#ifdef _WIN32
        int n = recv(s, (char *)(buf + off), (int)rem, 0);
        if (n <= 0) return false;
        off += (size_t)n;
#else
        ssize_t n = recv(s, buf + off, rem, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += (size_t)n;
#endif
    }
    return true;
}

static bool nd_sock_recv_line(nd_sock_t s, char *out, size_t max_len) {
    if (!out || max_len < 2) return false;
    size_t pos = 0;
    char ch = 0;
    while (pos + 1 < max_len) {
#ifdef _WIN32
        int n = recv(s, &ch, 1, 0);
        if (n <= 0) return false;
#else
        ssize_t n = recv(s, &ch, 1, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
#endif
        if (ch == '\n') {
            if (pos > 0 && out[pos - 1] == '\r') pos--;
            out[pos] = '\0';
            return true;
        }
        out[pos++] = ch;
    }
    out[pos] = '\0';
    return false;
}

/* ---- Minimal Self-Contained JSON Parser for kind=3 Input Events ---- */

static const char *json_skip_ws(const char *p) {
    while (p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) p++;
    return p;
}

static const char *json_skip_string(const char *p) {
    if (!p || *p != '"') return NULL;
    p++;
    while (*p) {
        if (*p == '\\') {
            p++;
            if (!*p) return NULL;
            p++;
        } else if (*p == '"') {
            return p + 1;
        } else {
            p++;
        }
    }
    return NULL;
}

static const char *json_skip_value(const char *p) {
    p = json_skip_ws(p);
    if (!p || !*p) return NULL;
    if (*p == '"') {
        return json_skip_string(p);
    }
    if (*p == '{' || *p == '[') {
        char open_ch = *p;
        char close_ch = (open_ch == '{') ? '}' : ']';
        int depth = 1;
        p++;
        while (*p && depth > 0) {
            if (*p == '"') {
                p = json_skip_string(p);
                if (!p) return NULL;
                continue;
            }
            if (*p == open_ch) depth++;
            else if (*p == close_ch) depth--;
            p++;
        }
        return depth == 0 ? p : NULL;
    }
    while (*p && *p != ',' && *p != '}' && *p != ']' &&
           *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n') {
        p++;
    }
    return p;
}

static const char *json_find_key(const char *json, const char *key) {
    const char *p = json_skip_ws(json);
    if (!p || *p != '{') return NULL;
    p++;
    size_t klen = strlen(key);
    for (;;) {
        p = json_skip_ws(p);
        if (!p || !*p || *p == '}') return NULL;
        if (*p == ',') { p++; continue; }
        if (*p != '"') return NULL;
        const char *kstart = p + 1;
        const char *kend = json_skip_string(p);
        if (!kend) return NULL;
        size_t raw_len = (size_t)((kend - 1) - kstart);
        bool match = (raw_len == klen && memcmp(kstart, key, klen) == 0);
        p = json_skip_ws(kend);
        if (!p || *p != ':') return NULL;
        p = json_skip_ws(p + 1);
        if (!p || !*p) return NULL;
        if (match) return p;
        p = json_skip_value(p);
        if (!p) return NULL;
    }
}

static int json_hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

static bool json_parse_hex4(const char *p, uint32_t *out) {
    uint32_t val = 0;
    for (int i = 0; i < 4; i++) {
        int d = json_hex_nibble(p[i]);
        if (d < 0) return false;
        val = (val << 4) | (uint32_t)d;
    }
    *out = val;
    return true;
}

static void json_append_utf8(char *out, size_t out_cap, size_t *pos, uint32_t cp) {
    if (cp <= 0x7Fu) {
        if (*pos + 1 < out_cap) out[(*pos)++] = (char)cp;
    } else if (cp <= 0x7FFu) {
        if (*pos + 2 < out_cap) {
            out[(*pos)++] = (char)(0xC0u | (cp >> 6));
            out[(*pos)++] = (char)(0x80u | (cp & 0x3Fu));
        }
    } else if (cp <= 0xFFFFu) {
        if (*pos + 3 < out_cap) {
            out[(*pos)++] = (char)(0xE0u | (cp >> 12));
            out[(*pos)++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
            out[(*pos)++] = (char)(0x80u | (cp & 0x3Fu));
        }
    } else if (cp <= 0x10FFFFu) {
        if (*pos + 4 < out_cap) {
            out[(*pos)++] = (char)(0xF0u | (cp >> 18));
            out[(*pos)++] = (char)(0x80u | ((cp >> 12) & 0x3Fu));
            out[(*pos)++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
            out[(*pos)++] = (char)(0x80u | (cp & 0x3Fu));
        }
    }
}

static bool json_parse_string(const char *p, char *out, size_t out_cap, size_t *out_len) {
    p = json_skip_ws(p);
    if (!p || *p != '"' || !out || out_cap == 0) return false;
    p++;
    size_t pos = 0;
    while (*p && *p != '"') {
        if (*p == '\\') {
            p++;
            if (!*p) return false;
            switch (*p) {
                case '"':  if (pos + 1 < out_cap) out[pos++] = '"';  p++; break;
                case '\\': if (pos + 1 < out_cap) out[pos++] = '\\'; p++; break;
                case '/':  if (pos + 1 < out_cap) out[pos++] = '/';  p++; break;
                case 'b':  if (pos + 1 < out_cap) out[pos++] = '\b'; p++; break;
                case 'f':  if (pos + 1 < out_cap) out[pos++] = '\f'; p++; break;
                case 'n':  if (pos + 1 < out_cap) out[pos++] = '\n'; p++; break;
                case 'r':  if (pos + 1 < out_cap) out[pos++] = '\r'; p++; break;
                case 't':  if (pos + 1 < out_cap) out[pos++] = '\t'; p++; break;
                case 'u': {
                    uint32_t cp = 0;
                    if (!p[1] || !p[2] || !p[3] || !p[4] || !json_parse_hex4(p + 1, &cp)) {
                        return false;
                    }
                    p += 5;
                    if (cp >= 0xD800u && cp <= 0xDBFFu &&
                        p[0] == '\\' && p[1] == 'u' && p[2] && p[3] && p[4] && p[5]) {
                        uint32_t low = 0;
                        if (json_parse_hex4(p + 2, &low) && low >= 0xDC00u && low <= 0xDFFFu) {
                            cp = 0x10000u + ((cp - 0xD800u) << 10) + (low - 0xDC00u);
                            p += 6;
                        }
                    }
                    json_append_utf8(out, out_cap, &pos, cp);
                    break;
                }
                default:
                    if (pos + 1 < out_cap) out[pos++] = *p;
                    p++;
                    break;
            }
        } else {
            if (pos + 1 < out_cap) out[pos++] = *p;
            p++;
        }
    }
    if (*p != '"') return false;
    out[pos] = '\0';
    if (out_len) *out_len = pos;
    return true;
}

static bool json_parse_double(const char *p, double *out) {
    p = json_skip_ws(p);
    if (!p || !*p) return false;
    if (*p != '-' && *p != '+' && (*p < '0' || *p > '9')) return false;
    char *end = NULL;
    double v = strtod(p, &end);
    if (end == p || !isfinite(v)) return false;
    *out = v;
    return true;
}

static bool json_parse_int64(const char *p, int64_t *out) {
    double v = 0.0;
    if (!json_parse_double(p, &v)) return false;
    *out = (int64_t)llround(v);
    return true;
}

static bool json_parse_bool(const char *p, bool *out) {
    p = json_skip_ws(p);
    if (!p || !*p) return false;
    if (strncmp(p, "true", 4) == 0) { *out = true; return true; }
    if (strncmp(p, "false", 5) == 0) { *out = false; return true; }
    int64_t iv = 0;
    if (json_parse_int64(p, &iv)) { *out = (iv != 0); return true; }
    return false;
}

static bool is_extended_vk(uint16_t vk) {
    switch (vk) {
        case 0x21: case 0x22: case 0x23: case 0x24:
        case 0x25: case 0x26: case 0x27: case 0x28:
        case 0x2C: case 0x2D: case 0x2E:
        case 0x5B: case 0x5C: case 0x5D:
        case 0x6F: case 0xA1: case 0xA3: case 0xA5:
            return true;
        default:
            return false;
    }
}

static short clamp_i16_from_double(double v) {
    if (!isfinite(v)) return 0;
    long long r = llround(v);
    if (r < -32768) return -32768;
    if (r > 32767) return 32767;
    return (short)r;
}

static SDL_GameController *g_controllers[4] = { NULL, NULL, NULL, NULL };
static SDL_JoystickID g_controller_ids[4] = { -1, -1, -1, -1 };
static uint16_t g_controller_mask = 0;

static short gamepad_axis_negate(Sint16 raw) {
    int v = -(int)raw;
    if (v > 32767) v = 32767;
    if (v < -32768) v = -32768;
    return (short)v;
}

static uint8_t gamepad_detect_type(SDL_GameController *gc) {
    const char *name = SDL_GameControllerName(gc);
    if (!name) return LI_CTYPE_XBOX;
    char low[128];
    size_t i = 0;
    for (; name[i] && i + 1 < sizeof(low); i++) {
        char c = name[i];
        low[i] = (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c;
    }
    low[i] = '\0';
    if (strstr(low, "dualshock") || strstr(low, "dualsense") || strstr(low, "playstation") || strstr(low, "ps4") || strstr(low, "ps5")) {
        return LI_CTYPE_PS;
    }
    if (strstr(low, "switch") || strstr(low, "pro controller") || strstr(low, "joy-con") || strstr(low, "nintendo")) {
        return LI_CTYPE_NINTENDO;
    }
    return LI_CTYPE_XBOX;
}

static void gamepad_send_state_slot(int slot) {
    if (slot < 0 || slot >= 4 || !g_controllers[slot]) return;
    SDL_GameController *gc = g_controllers[slot];
    int flags = 0;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_A)) flags |= A_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_B)) flags |= B_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_X)) flags |= X_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_Y)) flags |= Y_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_DPAD_UP)) flags |= UP_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_DPAD_DOWN)) flags |= DOWN_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_DPAD_LEFT)) flags |= LEFT_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_DPAD_RIGHT)) flags |= RIGHT_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_LEFTSHOULDER)) flags |= LB_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_RIGHTSHOULDER)) flags |= RB_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_START)) flags |= PLAY_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_BACK)) flags |= BACK_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_LEFTSTICK)) flags |= LS_CLK_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_RIGHTSTICK)) flags |= RS_CLK_FLAG;
    if (SDL_GameControllerGetButton(gc, SDL_CONTROLLER_BUTTON_GUIDE)) flags |= SPECIAL_FLAG;

    int lti = SDL_GameControllerGetAxis(gc, SDL_CONTROLLER_AXIS_TRIGGERLEFT);
    int rti = SDL_GameControllerGetAxis(gc, SDL_CONTROLLER_AXIS_TRIGGERRIGHT);
    unsigned char lt = (unsigned char)((lti > 0 ? lti : 0) * 255 / 32767);
    unsigned char rt = (unsigned char)((rti > 0 ? rti : 0) * 255 / 32767);
    short lx = SDL_GameControllerGetAxis(gc, SDL_CONTROLLER_AXIS_LEFTX);
    short ly = gamepad_axis_negate(SDL_GameControllerGetAxis(gc, SDL_CONTROLLER_AXIS_LEFTY));
    short rx = SDL_GameControllerGetAxis(gc, SDL_CONTROLLER_AXIS_RIGHTX);
    short ry = gamepad_axis_negate(SDL_GameControllerGetAxis(gc, SDL_CONTROLLER_AXIS_RIGHTY));

    if (g_input_mutex) SDL_LockMutex(g_input_mutex);
    if (g_input_allowed) {
        LiSendMultiControllerEvent((uint8_t)slot, g_controller_mask, flags, lt, rt, lx, ly, rx, ry);
    }
    if (g_input_mutex) SDL_UnlockMutex(g_input_mutex);
}

static void gamepad_poll(void) {
    SDL_GameControllerUpdate();
    /* Remove disconnected controllers */
    for (int s = 0; s < 4; s++) {
        if (g_controllers[s] && !SDL_GameControllerGetAttached(g_controllers[s])) {
            SDL_GameControllerClose(g_controllers[s]);
            g_controllers[s] = NULL;
            g_controller_ids[s] = -1;
            g_controller_mask &= (uint16_t)~(1u << s);
            if (g_input_mutex) SDL_LockMutex(g_input_mutex);
            if (g_input_allowed) {
                LiSendMultiControllerEvent((uint8_t)s, g_controller_mask, 0, 0, 0, 0, 0, 0, 0);
            }
            if (g_input_mutex) SDL_UnlockMutex(g_input_mutex);
        }
    }
    /* Attach newly connected controllers */
    int n = SDL_NumJoysticks();
    for (int i = 0; i < n; i++) {
        if (!SDL_IsGameController(i)) continue;
        SDL_JoystickID jid = SDL_JoystickGetDeviceInstanceID(i);
        bool exists = false;
        int free_slot = -1;
        for (int s = 0; s < 4; s++) {
            if (g_controllers[s] && g_controller_ids[s] == jid) {
                exists = true;
                break;
            }
            if (!g_controllers[s] && free_slot < 0) free_slot = s;
        }
        if (exists || free_slot < 0) continue;
        SDL_GameController *gc = SDL_GameControllerOpen(i);
        if (!gc) continue;
        g_controllers[free_slot] = gc;
        g_controller_ids[free_slot] = SDL_JoystickInstanceID(SDL_GameControllerGetJoystick(gc));
        g_controller_mask |= (uint16_t)(1u << free_slot);
        uint8_t ctype = gamepad_detect_type(gc);
        uint32_t supported = (uint32_t)(A_FLAG | B_FLAG | X_FLAG | Y_FLAG |
            UP_FLAG | DOWN_FLAG | LEFT_FLAG | RIGHT_FLAG |
            LB_FLAG | RB_FLAG | PLAY_FLAG | BACK_FLAG |
            LS_CLK_FLAG | RS_CLK_FLAG | SPECIAL_FLAG);
        if (g_input_mutex) SDL_LockMutex(g_input_mutex);
        if (g_input_allowed) {
            LiSendControllerArrivalEvent((uint8_t)free_slot, g_controller_mask, ctype, supported, LI_CCAP_ANALOG_TRIGGERS);
        }
        if (g_input_mutex) SDL_UnlockMutex(g_input_mutex);
    }
    for (int s = 0; s < 4; s++) {
        if (g_controllers[s]) gamepad_send_state_slot(s);
    }
}

static void gamepad_shutdown(void) {
    for (int s = 0; s < 4; s++) {
        if (g_controllers[s]) {
            SDL_GameControllerClose(g_controllers[s]);
            g_controllers[s] = NULL;
            g_controller_ids[s] = -1;
        }
    }
    g_controller_mask = 0;
}

static void release_all_remote_modifiers(void) {
    static const struct { uint16_t vk; bool extended; } kMods[] = {
        { 0x10, false }, { 0x11, false }, { 0x12, false },
        { 0xA0, false }, { 0xA1, true },
        { 0xA2, false }, { 0xA3, true },
        { 0xA4, false }, { 0xA5, true },
        { 0x5B, true  }, { 0x5C, true },
    };
    if (g_input_mutex) SDL_LockMutex(g_input_mutex);
    if (g_input_allowed) {
        for (size_t i = 0; i < sizeof(kMods) / sizeof(kMods[0]); i++) {
            short encoded = (short)(0x8000 | (kMods[i].vk & 0xFF));
            char mods = kMods[i].extended ? (char)MODIFIER_EXTENDED : 0;
            LiSendKeyboardEvent2(encoded, KEY_ACTION_UP, mods, 0);
        }
        LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_LEFT);
        LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_RIGHT);
        LiSendMouseButtonEvent(BUTTON_ACTION_RELEASE, BUTTON_MIDDLE);
    }
    if (g_input_mutex) SDL_UnlockMutex(g_input_mutex);
}

static void texpipe_send_ctrl_alt_del(void) {
    if (!g_input_mutex) return;
    SDL_LockMutex(g_input_mutex);
    if (g_input_allowed) {
        send_moonlight_key(0x11, true, MODIFIER_CTRL, false);
        send_moonlight_key(0x12, true, MODIFIER_CTRL | MODIFIER_ALT, false);
        send_moonlight_key(0x2E, true, MODIFIER_CTRL | MODIFIER_ALT, true);
    }
    SDL_UnlockMutex(g_input_mutex);
    SDL_Delay(25);
    SDL_LockMutex(g_input_mutex);
    if (g_input_allowed) {
        send_moonlight_key(0x2E, false, MODIFIER_CTRL | MODIFIER_ALT, true);
        send_moonlight_key(0x12, false, MODIFIER_CTRL, false);
        send_moonlight_key(0x11, false, 0, false);
    }
    SDL_UnlockMutex(g_input_mutex);
}

static void texpipe_handle_input_json(const char *json, size_t json_len) {
    char op[64] = {0};
    if (!json_parse_string(json_find_key(json, "op"), op, sizeof(op), NULL)) {
        return;
    }

    if (strcmp(op, "mouse_abs") == 0) {
        double x = 0.0, y = 0.0;
        if (!json_parse_double(json_find_key(json, "x"), &x) ||
            !json_parse_double(json_find_key(json, "y"), &y)) {
            return;
        }
        SDL_LockMutex(g_frame_mutex);
        int fb_w = g_video_w > 0 ? g_video_w : 1920;
        int fb_h = g_video_h > 0 ? g_video_h : 1080;
        SDL_UnlockMutex(g_frame_mutex);

        int64_t raw_w = 0, raw_h = 0;
        int ref_w = (json_parse_int64(json_find_key(json, "w"), &raw_w) && raw_w > 0) ? (int)raw_w : fb_w;
        int ref_h = (json_parse_int64(json_find_key(json, "h"), &raw_h) && raw_h > 0) ? (int)raw_h : fb_h;
        if (ref_w < 1) ref_w = 1;
        if (ref_w > 32767) ref_w = 32767;
        if (ref_h < 1) ref_h = 1;
        if (ref_h > 32767) ref_h = 32767;

        long long px, py;
        if (x >= 0.0 && x <= 1.0 && y >= 0.0 && y <= 1.0) {
            px = llround(x * (double)(ref_w - 1));
            py = llround(y * (double)(ref_h - 1));
        } else {
            px = llround(x);
            py = llround(y);
        }
        if (px < 0) px = 0;
        if (px >= ref_w) px = ref_w - 1;
        if (py < 0) py = 0;
        if (py >= ref_h) py = ref_h - 1;

        SDL_LockMutex(g_input_mutex);
        if (g_input_allowed) {
            LiSendMousePositionEvent((short)px, (short)py, (short)ref_w, (short)ref_h);
        }
        SDL_UnlockMutex(g_input_mutex);
    } else if (strcmp(op, "mouse_rel") == 0) {
        double dx_d = 0.0, dy_d = 0.0;
        json_parse_double(json_find_key(json, "dx"), &dx_d);
        json_parse_double(json_find_key(json, "dy"), &dy_d);
        short dx = clamp_i16_from_double(dx_d);
        short dy = clamp_i16_from_double(dy_d);
        if (dx != 0 || dy != 0) {
            SDL_LockMutex(g_input_mutex);
            if (g_input_allowed) {
                LiSendMouseMoveEvent(dx, dy);
            }
            SDL_UnlockMutex(g_input_mutex);
        }
    } else if (strcmp(op, "mouse_btn") == 0) {
        int64_t button = 0;
        bool down = false;
        if (!json_parse_int64(json_find_key(json, "button"), &button) ||
            !json_parse_bool(json_find_key(json, "down"), &down)) {
            return;
        }
        int ml_btn = 0;
        switch (button) {
            case 1: ml_btn = BUTTON_LEFT; break;
            case 2: ml_btn = BUTTON_MIDDLE; break;
            case 3: ml_btn = BUTTON_RIGHT; break;
            case 4: ml_btn = BUTTON_X1; break;
            case 5: ml_btn = BUTTON_X2; break;
            default: return;
        }
        char action = (char)(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE);
        SDL_LockMutex(g_input_mutex);
        if (g_input_allowed) {
            LiSendMouseButtonEvent(action, ml_btn);
        }
        SDL_UnlockMutex(g_input_mutex);
    } else if (strcmp(op, "scroll") == 0) {
        double dx_d = 0.0, dy_d = 0.0;
        json_parse_double(json_find_key(json, "dx"), &dx_d);
        json_parse_double(json_find_key(json, "dy"), &dy_d);
        short dx = clamp_i16_from_double(dx_d);
        short dy = clamp_i16_from_double(dy_d);
        SDL_LockMutex(g_input_mutex);
        if (g_input_allowed) {
            if (dy != 0) LiSendHighResScrollEvent(dy);
            if (dx != 0) LiSendHighResHScrollEvent(dx);
        }
        SDL_UnlockMutex(g_input_mutex);
    } else if (strcmp(op, "key") == 0) {
        int64_t vk_int = 0;
        bool down = false;
        if (!json_parse_int64(json_find_key(json, "vk"), &vk_int) ||
            !json_parse_bool(json_find_key(json, "down"), &down)) {
            return;
        }
        int64_t mods_int = 0;
        json_parse_int64(json_find_key(json, "mods"), &mods_int);
        uint16_t raw_vk = (uint16_t)(vk_int & 0xFF);
        char mod_byte = (char)(mods_int & 0xFF);
        bool explicit_ext = false;
        json_parse_bool(json_find_key(json, "extended"), &explicit_ext);
        if (explicit_ext || is_extended_vk(raw_vk)) {
            mod_byte |= (char)MODIFIER_EXTENDED;
        }
        short encoded_key = (short)(0x8000 | raw_vk);
        char action = (char)(down ? KEY_ACTION_DOWN : KEY_ACTION_UP);
        SDL_LockMutex(g_input_mutex);
        if (g_input_allowed) {
            LiSendKeyboardEvent(encoded_key, action, mod_byte);
        }
        SDL_UnlockMutex(g_input_mutex);
    } else if (strcmp(op, "text") == 0) {
        const char *tval = json_find_key(json, "text");
        if (!tval) return;
        size_t cap = json_len + 1;
        char *text_buf = (char *)malloc(cap);
        if (!text_buf) return;
        size_t text_len = 0;
        if (json_parse_string(tval, text_buf, cap, &text_len) && text_len > 0) {
            SDL_LockMutex(g_input_mutex);
            if (g_input_allowed) {
                LiSendUtf8TextEvent(text_buf, (unsigned int)text_len);
            }
            SDL_UnlockMutex(g_input_mutex);
        }
        free(text_buf);
    } else if (strcmp(op, "stop") == 0) {
        fprintf(stderr, "[nodedeck-stream] Received stop command over texture pipe\n");
        fflush(stderr);
        g_running = false;
        if (g_connecting) {
            LiInterruptConnection();
        }
    } else if (strcmp(op, "mute") == 0) {
        bool muted = false;
        if (json_parse_bool(json_find_key(json, "muted"), &muted)) {
            g_audio_muted = muted;
            if (g_audio_dev != 0) {
                if (muted) {
                    SDL_ClearQueuedAudio(g_audio_dev);
                }
                SDL_PauseAudioDevice(g_audio_dev, muted ? 1 : 0);
            }
        }
    } else if (strcmp(op, "ctrl_alt_del") == 0) {
        texpipe_send_ctrl_alt_del();
    } else if (strcmp(op, "release_all") == 0) {
        release_all_remote_modifiers();
    }
}

static void texpipe_enqueue_frame(const AVFrame *src) {
    if (!g_tp_send_mutex || !src || src->width <= 0 || src->height <= 0) return;
    SDL_LockMutex(g_tp_send_mutex);
    if (!g_tp_closed && g_tp_pending_frame) {
        if (g_tp_has_frame) {
            g_tp_dropped_frames++;
        }
        av_frame_unref(g_tp_pending_frame);
        if (av_frame_ref(g_tp_pending_frame, src) == 0) {
            g_tp_has_frame = true;
            SDL_CondSignal(g_tp_send_cond);
        }
    }
    SDL_UnlockMutex(g_tp_send_mutex);
}

static void texpipe_enqueue_telemetry(const char *json) {
    if (!g_tp_send_mutex || !json || !json[0]) return;
    SDL_LockMutex(g_tp_send_mutex);
    if (!g_tp_closed) {
        snprintf(g_tp_pending_telemetry, sizeof(g_tp_pending_telemetry), "%s", json);
        g_tp_has_telemetry = true;
        SDL_CondSignal(g_tp_send_cond);
    }
    SDL_UnlockMutex(g_tp_send_mutex);
}

static int texpipe_send_thread(void *userdata) {
    (void)userdata;
    AVFrame *frame = av_frame_alloc();
    struct SwsContext *sws = NULL;
    uint8_t *bgra = NULL;
    size_t bgra_cap = 0;
    enum AVPixelFormat last_fmt = AV_PIX_FMT_NONE;
    int last_w = 0, last_h = 0, last_range = -1, last_cs = -1;

    if (!frame) {
        return -1;
    }

    while (g_running && !g_tp_closed) {
        char tele_buf[512];
        bool has_tele = false;
        bool has_frame = false;

        SDL_LockMutex(g_tp_send_mutex);
        while (g_running && !g_tp_closed && !g_tp_has_telemetry && !g_tp_has_frame) {
            SDL_CondWaitTimeout(g_tp_send_cond, g_tp_send_mutex, 50);
        }
        if (!g_running || g_tp_closed) {
            SDL_UnlockMutex(g_tp_send_mutex);
            break;
        }
        if (g_tp_has_telemetry) {
            snprintf(tele_buf, sizeof(tele_buf), "%s", g_tp_pending_telemetry);
            g_tp_has_telemetry = false;
            has_tele = true;
        }
        if (g_tp_has_frame && g_tp_pending_frame) {
            av_frame_unref(frame);
            av_frame_move_ref(frame, g_tp_pending_frame);
            g_tp_has_frame = false;
            has_frame = true;
        }
        SDL_UnlockMutex(g_tp_send_mutex);

        if (has_tele) {
            uint32_t tlen = (uint32_t)strlen(tele_buf);
            uint8_t hdr[NDFR_HEADER_SIZE];
            hdr[0] = 'N'; hdr[1] = 'D'; hdr[2] = 'F'; hdr[3] = 'R';
            hdr[4] = NDFR_KIND_TELEMETRY;
            nd_put_u32_le(hdr + 5, tlen);
            if (!nd_sock_send_all(g_tp_sock, hdr, NDFR_HEADER_SIZE) ||
                (tlen > 0 && !nd_sock_send_all(g_tp_sock, (const uint8_t *)tele_buf, tlen))) {
                fprintf(stderr, "[nodedeck-stream] Texture pipe write failed (telemetry)\n");
                fflush(stderr);
                g_tp_closed = true;
                g_running = false;
                break;
            }
        }

        if (has_frame) {
            int w = frame->width;
            int h = frame->height;
            if (w > 0 && w <= 16384 && h > 0 && h <= 16384) {
                uint32_t stride = (uint32_t)w * 4u;
                size_t pixel_bytes = (size_t)stride * (size_t)h;
                if (pixel_bytes > bgra_cap) {
                    uint8_t *nb = (uint8_t *)realloc(bgra, pixel_bytes);
                    if (nb) {
                        bgra = nb;
                        bgra_cap = pixel_bytes;
                    }
                }
                if (bgra && bgra_cap >= pixel_bytes) {
                    enum AVPixelFormat src_fmt = (enum AVPixelFormat)frame->format;
                    sws = sws_getCachedContext(
                        sws,
                        w, h, src_fmt,
                        w, h, AV_PIX_FMT_BGRA,
                        SWS_FAST_BILINEAR, NULL, NULL, NULL
                    );
                    if (sws) {
                        int src_range = (frame->color_range == AVCOL_RANGE_JPEG) ? 1 : 0;
                        int cs_code = (frame->colorspace == AVCOL_SPC_BT470BG ||
                                       frame->colorspace == AVCOL_SPC_SMPTE170M)
                            ? SWS_CS_ITU601 : SWS_CS_ITU709;
                        if (last_fmt != src_fmt || last_w != w || last_h != h ||
                            last_range != src_range || last_cs != cs_code) {
                            const AVPixFmtDescriptor *desc = av_pix_fmt_desc_get(src_fmt);
                            if (desc && !(desc->flags & AV_PIX_FMT_FLAG_RGB)) {
                                const int *coeffs = sws_getCoefficients(cs_code);
                                if (coeffs) {
                                    sws_setColorspaceDetails(sws, coeffs, src_range, coeffs, 1, 0, 1 << 16, 1 << 16);
                                }
                            }
                            last_fmt = src_fmt;
                            last_w = w;
                            last_h = h;
                            last_range = src_range;
                            last_cs = cs_code;
                        }

                        uint8_t *dst_planes[4] = { bgra, NULL, NULL, NULL };
                        int dst_linesizes[4] = { (int)stride, 0, 0, 0 };
                        sws_scale(
                            sws,
                            (const uint8_t *const *)frame->data, frame->linesize,
                            0, h,
                            dst_planes, dst_linesizes
                        );

                        uint8_t prefix[NDFR_HEADER_SIZE + NDFR_VIDEO_META_SIZE];
                        prefix[0] = 'N'; prefix[1] = 'D'; prefix[2] = 'F'; prefix[3] = 'R';
                        prefix[4] = NDFR_KIND_VIDEO;
                        nd_put_u32_le(prefix + 5, NDFR_VIDEO_META_SIZE + (uint32_t)pixel_bytes);
                        nd_put_u32_le(prefix + 9, (uint32_t)w);
                        nd_put_u32_le(prefix + 13, (uint32_t)h);
                        nd_put_u32_le(prefix + 17, stride);

                        if (!nd_sock_send_all(g_tp_sock, prefix, sizeof(prefix)) ||
                            !nd_sock_send_all(g_tp_sock, bgra, pixel_bytes)) {
                            fprintf(stderr, "[nodedeck-stream] Texture pipe write failed (video frame)\n");
                            fflush(stderr);
                            g_tp_closed = true;
                            g_running = false;
                            av_frame_unref(frame);
                            break;
                        }
                    }
                }
            }
            av_frame_unref(frame);
        }
    }

    if (sws) sws_freeContext(sws);
    free(bgra);
    av_frame_free(&frame);
    return 0;
}

static int texpipe_recv_thread(void *userdata) {
    (void)userdata;
    uint8_t hdr[NDFR_HEADER_SIZE];
    uint8_t *payload = NULL;
    size_t payload_cap = 0;

    while (g_running && !g_tp_closed) {
        if (!nd_sock_recv_exact(g_tp_sock, hdr, NDFR_HEADER_SIZE)) {
            if (g_running && !g_tp_closed) {
                fprintf(stderr, "[nodedeck-stream] Texture pipe closed by peer (EOF)\n");
                fflush(stderr);
            }
            break;
        }
        if (hdr[0] != 'N' || hdr[1] != 'D' || hdr[2] != 'F' || hdr[3] != 'R') {
            fprintf(stderr, "[nodedeck-stream] Texture pipe invalid NDFR framing header\n");
            fflush(stderr);
            break;
        }
        uint8_t kind = hdr[4];
        uint32_t plen = nd_get_u32_le(hdr + 5);
        if (plen > NDFR_MAX_INCOMING_BYTES) {
            fprintf(stderr, "[nodedeck-stream] Texture pipe payload too large (%u bytes)\n", (unsigned)plen);
            fflush(stderr);
            break;
        }
        if ((size_t)plen + 1 > payload_cap) {
            uint8_t *nb = (uint8_t *)realloc(payload, (size_t)plen + 1);
            if (!nb) break;
            payload = nb;
            payload_cap = (size_t)plen + 1;
        }
        if (plen > 0 && !nd_sock_recv_exact(g_tp_sock, payload, plen)) {
            if (g_running && !g_tp_closed) {
                fprintf(stderr, "[nodedeck-stream] Texture pipe EOF while reading payload\n");
                fflush(stderr);
            }
            break;
        }
        payload[plen] = '\0';

        if (kind == NDFR_KIND_INPUT && plen > 0) {
            texpipe_handle_input_json((const char *)payload, plen);
        }
    }

    free(payload);
    g_tp_closed = true;
    if (g_running) {
        g_running = false;
        if (g_connecting) {
            LiInterruptConnection();
        }
    }
    if (g_tp_send_mutex && g_tp_send_cond) {
        SDL_LockMutex(g_tp_send_mutex);
        SDL_CondBroadcast(g_tp_send_cond);
        SDL_UnlockMutex(g_tp_send_mutex);
    }
    return 0;
}

static bool texpipe_connect_and_auth(uint16_t port, const char *token) {
    nd_sock_t s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == ND_INVALID_SOCK) {
        fprintf(stderr, "[nodedeck-stream] Texture pipe socket() failed\n");
        fflush(stderr);
        return false;
    }

    int nodelay = 1;
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&nodelay, sizeof(nodelay));

    int sndbuf = 4 * 1024 * 1024;
    setsockopt(s, SOL_SOCKET, SO_SNDBUF, (const char *)&sndbuf, sizeof(sndbuf));

#ifdef _WIN32
    DWORD timeout_ms = 5000;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (const char *)&timeout_ms, sizeof(timeout_ms));
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, (const char *)&timeout_ms, sizeof(timeout_ms));
#else
    struct timeval tv;
    tv.tv_sec = 5;
    tv.tv_usec = 0;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
#endif

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");

    if (connect(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        fprintf(stderr, "[nodedeck-stream] Failed to connect to texture pipe 127.0.0.1:%u\n", (unsigned)port);
        fflush(stderr);
        nd_sock_close(s);
        return false;
    }

    char auth_line[320];
    int alen = snprintf(auth_line, sizeof(auth_line), "AUTH %s\n", token);
    if (alen <= 0 || (size_t)alen >= sizeof(auth_line) ||
        !nd_sock_send_all(s, (const uint8_t *)auth_line, (size_t)alen)) {
        fprintf(stderr, "[nodedeck-stream] Failed to send AUTH handshake to texture pipe\n");
        fflush(stderr);
        nd_sock_close(s);
        return false;
    }

    char resp[256] = {0};
    if (!nd_sock_recv_line(s, resp, sizeof(resp)) || strcmp(resp, "OK") != 0) {
        fprintf(stderr, "[nodedeck-stream] Texture pipe AUTH rejected (got '%s', expected 'OK')\n", resp);
        fflush(stderr);
        nd_sock_close(s);
        return false;
    }

    /* Clear receive timeout for long-lived blocking input reader; keep 5s send timeout. */
#ifdef _WIN32
    DWORD zero_ms = 0;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (const char *)&zero_ms, sizeof(zero_ms));
#else
    struct timeval zero_tv;
    zero_tv.tv_sec = 0;
    zero_tv.tv_usec = 0;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &zero_tv, sizeof(zero_tv));
#endif

    g_tp_sock = s;
    g_tp_closed = false;
    g_tp_has_frame = false;
    g_tp_has_telemetry = false;
    g_tp_dropped_frames = 0;
    g_tp_send_mutex = SDL_CreateMutex();
    g_tp_send_cond = SDL_CreateCond();
    g_input_mutex = SDL_CreateMutex();
    g_tp_pending_frame = av_frame_alloc();
    if (!g_tp_send_mutex || !g_tp_send_cond || !g_input_mutex || !g_tp_pending_frame) {
        nd_sock_close(s);
        g_tp_sock = ND_INVALID_SOCK;
        return false;
    }

    fprintf(stderr, "[nodedeck-stream] Connected to headless NDFR texture pipe on 127.0.0.1:%u\n", (unsigned)port);
    fflush(stderr);
    return true;
}

static bool texpipe_start_threads(void) {
    g_tp_send_thr = SDL_CreateThread(texpipe_send_thread, "nd-tp-send", NULL);
    g_tp_recv_thr = SDL_CreateThread(texpipe_recv_thread, "nd-tp-recv", NULL);
    return (g_tp_send_thr != NULL && g_tp_recv_thr != NULL);
}

static void texpipe_signal_stop(void) {
    if (g_tp_send_mutex) {
        SDL_LockMutex(g_tp_send_mutex);
        g_tp_closed = true;
        g_tp_has_frame = false;
        g_tp_has_telemetry = false;
        if (g_tp_pending_frame) {
            av_frame_unref(g_tp_pending_frame);
        }
        if (g_tp_send_cond) {
            SDL_CondBroadcast(g_tp_send_cond);
        }
        SDL_UnlockMutex(g_tp_send_mutex);
    } else {
        g_tp_closed = true;
    }
    if (g_tp_sock != ND_INVALID_SOCK) {
        nd_sock_shutdown(g_tp_sock);
    }
}

static void texpipe_join_and_cleanup(void) {
    if (g_tp_send_thr) {
        SDL_WaitThread(g_tp_send_thr, NULL);
        g_tp_send_thr = NULL;
    }
    if (g_tp_recv_thr) {
        SDL_WaitThread(g_tp_recv_thr, NULL);
        g_tp_recv_thr = NULL;
    }
    if (g_tp_sock != ND_INVALID_SOCK) {
        nd_sock_close(g_tp_sock);
        g_tp_sock = ND_INVALID_SOCK;
    }
    if (g_tp_pending_frame) {
        av_frame_free(&g_tp_pending_frame);
    }
    if (g_tp_send_cond) {
        SDL_DestroyCond(g_tp_send_cond);
        g_tp_send_cond = NULL;
    }
    if (g_tp_send_mutex) {
        SDL_DestroyMutex(g_tp_send_mutex);
        g_tp_send_mutex = NULL;
    }
    if (g_input_mutex) {
        SDL_DestroyMutex(g_input_mutex);
        g_input_mutex = NULL;
    }
}

static void run_stream_stall_watchdog(
    uint32_t frames,
    uint32_t submitted,
    int *zero_frame_secs,
    int *active_stall_secs,
    int *decoder_stall_secs
) {
    if (g_total_decoded_frames == 0) {
        (*zero_frame_secs)++;
        if (submitted > 0 && *zero_frame_secs >= 3 && g_hw_pix_fmt != AV_PIX_FMT_NONE) {
            fprintf(stderr, "[nodedeck-stream] Initial HW decode stall (submitted=%u, frames=0), forcing SW fallback\n",
                    (unsigned)submitted);
            fflush(stderr);
            g_pending_hw_fallback = true;
            LiRequestIdrFrame();
        } else if (*zero_frame_secs == 3 || *zero_frame_secs == 6 || *zero_frame_secs == 9) {
            fprintf(stderr, "[nodedeck-stream] No initial frame after %ds, requesting IDR keyframe\n", *zero_frame_secs);
            fflush(stderr);
            LiRequestIdrFrame();
        }
        if (*zero_frame_secs >= 12) {
            fprintf(stderr, "[nodedeck-stream] ERROR: No video frames received for %ds (UDP 47998 blocked or host session terminated)\n", *zero_frame_secs);
            fflush(stderr);
            g_remote_terminated = true;
            g_terminated_code = -100;
            g_running = false;
        }
    } else {
        *zero_frame_secs = 0;
        if (frames == 0) {
            (*active_stall_secs)++;
            if (submitted > 0) {
                (*decoder_stall_secs)++;
                if (*decoder_stall_secs == 2) {
                    fprintf(stderr, "[nodedeck-stream] Decoder stall (submitted=%u, frames=0), flushing & requesting IDR\n",
                            (unsigned)submitted);
                    fflush(stderr);
                    g_pending_decoder_flush = true;
                    LiRequestIdrFrame();
                } else if (*decoder_stall_secs >= 4) {
                    if (g_hw_pix_fmt != AV_PIX_FMT_NONE) {
                        fprintf(stderr, "[nodedeck-stream] Persistent HW decoder stall (%ds), switching to SW\n",
                                *decoder_stall_secs);
                        fflush(stderr);
                        g_pending_hw_fallback = true;
                    } else {
                        g_pending_decoder_flush = true;
                    }
                    LiRequestIdrFrame();
                    *decoder_stall_secs = 0;
                }
            } else {
                *decoder_stall_secs = 0;
                if (*active_stall_secs == 2 || *active_stall_secs == 4 || *active_stall_secs == 7 ||
                    (*active_stall_secs > 7 && (*active_stall_secs - 7) % 3 == 0)) {
                    fprintf(stderr, "[nodedeck-stream] Video stall detected (%ds, submitted=0), requesting IDR keyframe\n",
                            *active_stall_secs);
                    fflush(stderr);
                    LiRequestIdrFrame();
                }
            }
        } else {
            *active_stall_secs = 0;
            *decoder_stall_secs = 0;
        }
    }
}

int main(int argc, char **argv) {
    const char *host = NULL;
    const char *appver = "7.1.431.0";
    const char *gfever = "3.23.0.74";
    const char *rtsp = NULL;
    const char *rikey_hex = NULL;
    const char *route_label = NULL;
    const char *alias_arg = NULL;
    const char *codec_pref = "auto";
    const char *remote_os = "";
    uint32_t rikeyid = 1;
    int width = 1920, height = 1080, fps = 60, bitrate = 20000, codec_support = 0;
    bool start_fullscreen = false;
    bool secondary_display_mode = false;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            printf("NodeDeck Native Hardware Streamer (SDL2 + FFmpeg + Moonlight)\n");
            printf("Usage: nodedeck-stream --host IP --rtsp URL --rikey HEX --rikeyid ID [--width W --height H --fps F --bitrate KBPS --codec auto|hevc|h264|av1 --hwaccel auto|d3d11va|dxva2|vaapi|cuda|none --remote-os linux|macos|windows --route LABEL --route-file PATH --exit-file PATH --texture-port PORT --texture-token TOKEN --fullscreen --fill-screen --secondary-display]\n");
            fflush(stdout);
            return 0;
        }
        if (strcmp(argv[i], "--fullscreen") == 0) { start_fullscreen = true; continue; }
        if (strcmp(argv[i], "--fill-screen") == 0) { g_fill_screen = true; continue; }
        if (strcmp(argv[i], "--secondary-display") == 0) { secondary_display_mode = true; continue; }
        if (i + 1 >= argc) break;
        if (strcmp(argv[i], "--host") == 0) { host = argv[++i]; }
        else if (strcmp(argv[i], "--alias") == 0) { alias_arg = argv[++i]; }
        else if (strcmp(argv[i], "--appver") == 0) { appver = argv[++i]; }
        else if (strcmp(argv[i], "--gfever") == 0) { gfever = argv[++i]; }
        else if (strcmp(argv[i], "--rtsp") == 0) { rtsp = argv[++i]; }
        else if (strcmp(argv[i], "--rikey") == 0) { rikey_hex = argv[++i]; }
        else if (strcmp(argv[i], "--rikeyid") == 0) { rikeyid = (uint32_t)strtoul(argv[++i], NULL, 10); }
        else if (strcmp(argv[i], "--width") == 0) { width = atoi(argv[++i]); }
        else if (strcmp(argv[i], "--height") == 0) { height = atoi(argv[++i]); }
        else if (strcmp(argv[i], "--fps") == 0) { fps = atoi(argv[++i]); }
        else if (strcmp(argv[i], "--bitrate") == 0) { bitrate = atoi(argv[++i]); }
        else if (strcmp(argv[i], "--codec-support") == 0) { codec_support = atoi(argv[++i]); }
        else if (strcmp(argv[i], "--codec") == 0) { codec_pref = argv[++i]; }
        else if (strcmp(argv[i], "--hwaccel") == 0) { snprintf(g_hwaccel_pref, sizeof(g_hwaccel_pref), "%s", argv[++i]); }
        else if (strcmp(argv[i], "--remote-os") == 0) { remote_os = argv[++i]; }
        else if (strcmp(argv[i], "--lang") == 0) { g_lang_zh = (strcmp(argv[++i], "en") != 0); }
        else if (strcmp(argv[i], "--route") == 0) { route_label = argv[++i]; }
        else if (strcmp(argv[i], "--route-file") == 0) { snprintf(g_route_file, sizeof(g_route_file), "%s", argv[++i]); }
        else if (strcmp(argv[i], "--exit-file") == 0) { snprintf(g_exit_file, sizeof(g_exit_file), "%s", argv[++i]); }
        else if (strcmp(argv[i], "--texture-port") == 0) {
            int tp = atoi(argv[++i]);
            if (tp > 0 && tp <= 65535) g_texture_port = (uint16_t)tp;
        }
        else if (strcmp(argv[i], "--texture-token") == 0) {
            snprintf(g_texture_token, sizeof(g_texture_token), "%s", argv[++i]);
        }
    }

    if (!host || !rtsp || !rikey_hex) {
        fprintf(stderr, "Usage: nodedeck-stream --host IP --rtsp URL --rikey HEX --rikeyid ID [--hwaccel auto|d3d11va|vaapi|cuda|none] [--texture-port PORT --texture-token TOKEN]\n");
        return 1;
    }

    g_texture_pipe_mode = (g_texture_port > 0 && g_texture_token[0] != '\0');

    if (ascii_strcasestr(remote_os, "mac") || ascii_strcasestr(remote_os, "darwin")) {
        g_remote_is_macos = true;
    } else if (!remote_os[0] && alias_arg && ascii_strcasestr(alias_arg, "mac")) {
        g_remote_is_macos = true;
    }
    g_swap_ctrl_cmd = g_remote_is_macos;
    g_caps_to_ime = g_remote_is_macos;

#ifdef _WIN32
    WSADATA wsa_data;
    WSAStartup(MAKEWORD(2, 2), &wsa_data);
#else
    signal(SIGPIPE, SIG_IGN);
#endif
    if (!g_texture_pipe_mode) {
        /* Prevent local Windows/Linux IME from swallowing physical WM_KEYDOWN/KeyPress events */
        SDL_SetHint(SDL_HINT_IME_INTERNAL_EDITING, "0");
        SDL_SetHint(SDL_HINT_IME_SHOW_UI, "0");
        SDL_SetHint(SDL_HINT_ALLOW_ALT_TAB_WHILE_GRABBED, "1");
#ifdef _WIN32
        SDL_SetHint(SDL_HINT_WINDOWS_DPI_AWARENESS, "permonitorv2");
        SDL_SetHint(SDL_HINT_RENDER_DRIVER, "direct3d11");
        SDL_SetHint(SDL_HINT_WINDOWS_NO_CLOSE_ON_ALT_F4, "1");
#endif
    }

    signal(SIGINT, handle_sigint);
    signal(SIGTERM, handle_sigint);

#ifdef _WIN32
    SDL_SetMainReady();
#endif
    SDL_SetHint(SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS, "1");
    if (g_texture_pipe_mode) {
        /* Headless mode: NEVER initialize SDL_INIT_VIDEO or create an SDL window/renderer */
        if (SDL_Init(SDL_INIT_AUDIO | SDL_INIT_TIMER | SDL_INIT_GAMECONTROLLER) != 0) {
            if (SDL_Init(SDL_INIT_AUDIO | SDL_INIT_TIMER) != 0) {
                fprintf(stderr, "[nodedeck-stream] SDL audio init failed (%s), continuing with timer-only headless mode\n", SDL_GetError());
                fflush(stderr);
                if (SDL_Init(SDL_INIT_TIMER) != 0) {
                    fprintf(stderr, "SDL_Init(SDL_INIT_TIMER) failed: %s\n", SDL_GetError());
#ifdef _WIN32
                    WSACleanup();
#endif
                    return 2;
                }
            }
        }
    } else {
        if (SDL_Init(SDL_INIT_VIDEO | SDL_INIT_AUDIO | SDL_INIT_EVENTS | SDL_INIT_GAMECONTROLLER) != 0) {
            if (SDL_Init(SDL_INIT_VIDEO | SDL_INIT_AUDIO | SDL_INIT_EVENTS) != 0) {
                fprintf(stderr, "SDL_Init failed: %s\n", SDL_GetError());
#ifdef _WIN32
                WSACleanup();
#endif
                return 2;
            }
        }
    }

    g_frame_mutex = SDL_CreateMutex();
    g_route_mutex = SDL_CreateMutex();
    g_target_fps = fps;
    snprintf(g_target_host, sizeof(g_target_host), "%s", host);
    if (alias_arg && alias_arg[0]) {
        snprintf(g_target_alias, sizeof(g_target_alias), "%s", alias_arg);
    }
    if (route_label && route_label[0]) {
        set_live_route(route_label, classify_route_kind(route_label));
    } else if (strncmp(host, "10.99.", 6) == 0 || strncmp(host, "10.100.", 7) == 0) {
        set_live_route(strncmp(host, "10.100.", 7) == 0 ? "Room Mesh" : "Mesh", ROUTE_DIRECT);
    }

    char title[256];
    title[0] = '\0';
    if (g_texture_pipe_mode) {
        if (!texpipe_connect_and_auth(g_texture_port, g_texture_token) || !texpipe_start_threads()) {
            texpipe_signal_stop();
            texpipe_join_and_cleanup();
            if (g_frame_mutex) SDL_DestroyMutex(g_frame_mutex);
            if (g_route_mutex) SDL_DestroyMutex(g_route_mutex);
            SDL_Quit();
#ifdef _WIN32
            WSACleanup();
#endif
            return 4;
        }
    } else {
        if (secondary_display_mode) {
            snprintf(title, sizeof(title), g_lang_zh ? "NodeDeck 无线副屏 — %s" : "NodeDeck Side Display — %s",
                     (alias_arg && alias_arg[0]) ? alias_arg : host);
        } else {
            snprintf(title, sizeof(title), "NodeDeck Remote Desktop — %s", host);
        }
        Uint32 win_flags = SDL_WINDOW_RESIZABLE | SDL_WINDOW_ALLOW_HIGHDPI;
        if (start_fullscreen) {
            win_flags |= SDL_WINDOW_FULLSCREEN_DESKTOP;
        }
        g_window = SDL_CreateWindow(
            title,
            SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED,
            1280, 720,
            win_flags
        );
        if (start_fullscreen) {
            g_fullscreen = true;
        }
        g_renderer = SDL_CreateRenderer(g_window, -1, SDL_RENDERER_ACCELERATED);
        if (!g_renderer) {
            g_renderer = SDL_CreateRenderer(g_window, -1, SDL_RENDERER_SOFTWARE);
        }
        SDL_RaiseWindow(g_window);
        disable_local_ime(g_window, true);
        if (g_swap_ctrl_cmd) {
#ifdef _WIN32
            show_hud_toast(g_lang_zh
                ? "Ctrl ↔ ⌘ 已开启 · Ctrl+C/V 直接复制粘贴"
                : "Ctrl <-> Cmd ON · Use Ctrl+C/V to Copy/Paste");
#else
            show_hud_toast("Ctrl <-> Cmd ON · Use Ctrl+C/V to Copy/Paste");
#endif
            g_hud_toast_until = SDL_GetTicks() + 3500;
        }
    }

    SERVER_INFORMATION serverInfo;
    LiInitializeServerInformation(&serverInfo);
    serverInfo.address = host;
    serverInfo.serverInfoAppVersion = appver;
    serverInfo.serverInfoGfeVersion = gfever;
    serverInfo.rtspSessionUrl = rtsp;
    serverInfo.serverCodecModeSupport = codec_support;

    STREAM_CONFIGURATION streamConfig;
    LiInitializeStreamConfiguration(&streamConfig);
    streamConfig.width = width;
    streamConfig.height = height;
    streamConfig.fps = fps;
    streamConfig.clientRefreshRateX100 = fps * 100;
    streamConfig.bitrate = bitrate;
    if (strncmp(host, "10.99.", 6) == 0 || strncmp(host, "10.100.", 7) == 0) {
        /* EasyTier mesh TUN MTU is 1360; cap RTP payload to 1024 to prevent UDP IP fragmentation & packet loss */
        streamConfig.packetSize = 1024;
        streamConfig.streamingRemotely = STREAM_CFG_REMOTE;
    } else {
        streamConfig.packetSize = 1392;
        streamConfig.streamingRemotely = STREAM_CFG_AUTO;
    }
    streamConfig.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    if (strcmp(codec_pref, "h264") == 0) {
        streamConfig.supportedVideoFormats = VIDEO_FORMAT_H264;
    } else if (strcmp(codec_pref, "hevc") == 0 || strcmp(codec_pref, "h265") == 0) {
        streamConfig.supportedVideoFormats = VIDEO_FORMAT_H265;
    } else if (strcmp(codec_pref, "av1") == 0 && (avcodec_find_decoder_by_name("libdav1d") != NULL || avcodec_find_decoder(AV_CODEC_ID_AV1) != NULL)) {
        streamConfig.supportedVideoFormats = VIDEO_FORMAT_AV1_MAIN8 | VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264;
    } else {
        /* Auto mode: advertise HEVC + H.264 universally (matches macOS/iOS/Android; rock-solid HW/SW
           decode across all Intel/AMD/NVIDIA GPUs without AV1 HW-only driver quirks). */
        streamConfig.supportedVideoFormats = VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264;
    }
    streamConfig.colorSpace = COLORSPACE_REC_709;
    streamConfig.colorRange = COLOR_RANGE_LIMITED;

    hex_to_bytes(rikey_hex, (uint8_t *)streamConfig.remoteInputAesKey, 16);
    streamConfig.remoteInputAesIv[0] = (char)((rikeyid >> 24) & 0xFF);
    streamConfig.remoteInputAesIv[1] = (char)((rikeyid >> 16) & 0xFF);
    streamConfig.remoteInputAesIv[2] = (char)((rikeyid >> 8) & 0xFF);
    streamConfig.remoteInputAesIv[3] = (char)(rikeyid & 0xFF);

    DECODER_RENDERER_CALLBACKS dr = {0};
    LiInitializeVideoCallbacks(&dr);
    dr.setup = video_setup;
    dr.cleanup = video_cleanup;
    dr.submitDecodeUnit = video_submit_decode_unit;
    /* Deliberately omit CAPABILITY_DIRECT_SUBMIT so moonlight-common-c runs a dedicated
       VideoDecoderThreadProc, keeping VideoReceiveThreadProc 100% free to drain UDP packets.
       Advertise RFI for AVC/HEVC (negotiated only if Sunshine host confirms support). */
    dr.capabilities = CAPABILITY_REFERENCE_FRAME_INVALIDATION_AVC | CAPABILITY_REFERENCE_FRAME_INVALIDATION_HEVC;

    AUDIO_RENDERER_CALLBACKS ar = {0};
    LiInitializeAudioCallbacks(&ar);
    ar.init = audio_init;
    ar.cleanup = audio_cleanup;
    ar.decodeAndPlaySample = audio_decode_and_play;
    ar.capabilities = CAPABILITY_DIRECT_SUBMIT;

    CONNECTION_LISTENER_CALLBACKS cl = {0};
    LiInitializeConnectionCallbacks(&cl);
    cl.connectionTerminated = conn_terminated;
    cl.stageFailed = stage_failed;
    cl.logMessage = conn_log_message;

    g_connecting = true;
    int rc = LiStartConnection(&serverInfo, &streamConfig, &cl, &dr, &ar, NULL, 0, NULL, 0);
    g_connecting = false;
    if (rc != 0) {
        fprintf(stderr, "LiStartConnection failed: %d\n", rc);
        fflush(stderr);
        if (g_texture_pipe_mode) {
            texpipe_signal_stop();
            texpipe_join_and_cleanup();
        }
        if (g_renderer) SDL_DestroyRenderer(g_renderer);
        if (g_window) SDL_DestroyWindow(g_window);
        if (g_frame_mutex) SDL_DestroyMutex(g_frame_mutex);
        if (g_route_mutex) SDL_DestroyMutex(g_route_mutex);
        SDL_Quit();
#ifdef _WIN32
        WSACleanup();
#endif
        return 3;
    }

    if (g_texture_pipe_mode && g_input_mutex) {
        SDL_LockMutex(g_input_mutex);
        g_input_allowed = true;
        SDL_UnlockMutex(g_input_mutex);
    }

    SDL_Thread *route_thr = (g_running && (!g_texture_pipe_mode || g_route_file[0] != '\0'))
        ? SDL_CreateThread(route_poll_thread, "nd-route-poll", NULL)
        : NULL;

    Uint32 last_stats_tick = SDL_GetTicks();
    int zero_frame_secs = 0;
    int active_stall_secs = 0;
    int decoder_stall_secs = 0;
    bool force_reupload = false;

    if (g_texture_pipe_mode) {
        int half_tick_count = 0;
        uint32_t accum_frames_1s = 0;
        uint32_t accum_submitted_1s = 0;
        uint64_t accum_bytes_1s = 0;
        Uint32 last_1s_tick = last_stats_tick;

        while (g_running) {
            gamepad_poll();
            SDL_Delay(16);
            if (!g_running) break;

            Uint32 now = SDL_GetTicks();
            if (now - last_stats_tick >= 500) {
                double sec = (double)(now - last_stats_tick) / 1000.0;
                if (sec < 0.001) sec = 0.5;
                SDL_LockMutex(g_frame_mutex);
                uint32_t frames = g_stat_frames;
                uint32_t submitted = g_stat_submitted;
                uint64_t bytes = g_stat_bytes;
                double dec_ms_sum = g_stat_decode_ms_sum;
                uint32_t dec_ms_cnt = g_stat_decode_ms_cnt;
                int svw = g_video_w, svh = g_video_h;
                g_stat_frames = 0;
                g_stat_submitted = 0;
                g_stat_bytes = 0;
                g_stat_decode_ms_sum = 0.0;
                g_stat_decode_ms_cnt = 0;
                SDL_UnlockMutex(g_frame_mutex);

                uint64_t dropped = 0;
                if (g_tp_send_mutex) {
                    SDL_LockMutex(g_tp_send_mutex);
                    dropped = g_tp_dropped_frames;
                    SDL_UnlockMutex(g_tp_send_mutex);
                }

                uint32_t rtt = 0, rtt_var = 0;
                LiGetEstimatedRttInfo(&rtt, &rtt_var);
                double fps_val = (double)frames / sec;
                double mbps_val = ((double)bytes * 8.0) / (sec * 1000000.0);
                double avg_dec_ms = (dec_ms_cnt > 0) ? (dec_ms_sum / (double)dec_ms_cnt) : 0.0;
                const char *codec_str = (g_codec_id == AV_CODEC_ID_AV1)
                    ? "AV1"
                    : (g_codec_id == AV_CODEC_ID_HEVC ? "HEVC" : "H.264");

                char tele_json[512];
                snprintf(
                    tele_json, sizeof(tele_json),
                    "{\"bitrate_mbps\":%.2f,\"codec\":\"%s\",\"decode_ms\":%.2f,\"dropped\":%llu,\"fps\":%.1f,\"height\":%d,\"rtt_ms\":%.1f,\"width\":%d}",
                    mbps_val, codec_str, avg_dec_ms, (unsigned long long)dropped,
                    fps_val, svh, (double)rtt, svw
                );
                texpipe_enqueue_telemetry(tele_json);

                accum_frames_1s += frames;
                accum_submitted_1s += submitted;
                accum_bytes_1s += bytes;
                last_stats_tick = now;
                half_tick_count++;

                if (half_tick_count >= 2) {
                    double sec_1s = (double)(now - last_1s_tick) / 1000.0;
                    if (sec_1s < 0.001) sec_1s = 1.0;
                    g_measured_fps = (int)((double)accum_frames_1s / sec_1s + 0.5);
                    g_measured_mbps = ((double)accum_bytes_1s * 8.0) / (sec_1s * 1000000.0);
                    g_measured_rtt = rtt;
                    fprintf(stderr, "[nodedeck-stream] STATS fps=%d mbps=%.1f rtt=%u backend=%s frames=%llu submitted=%u\n",
                            g_measured_fps, g_measured_mbps, rtt, g_decoder_backend,
                            (unsigned long long)accum_frames_1s, (unsigned)accum_submitted_1s);
                    fflush(stderr);

                    run_stream_stall_watchdog(
                        accum_frames_1s, accum_submitted_1s,
                        &zero_frame_secs, &active_stall_secs, &decoder_stall_secs
                    );

                    accum_frames_1s = 0;
                    accum_submitted_1s = 0;
                    accum_bytes_1s = 0;
                    half_tick_count = 0;
                    last_1s_tick = now;
                }
            }
        }
    } else while (g_running) {
        SDL_Event ev;
        while (SDL_PollEvent(&ev)) {
            if (ev.type == SDL_QUIT) {
                g_running = false;
            } else if (ev.type == SDL_RENDER_TARGETS_RESET || ev.type == SDL_RENDER_DEVICE_RESET) {
                fprintf(stderr, "[nodedeck-stream] SDL render device/target reset (event=%u), recreating textures\n", (unsigned)ev.type);
                fflush(stderr);
                if (g_texture) {
                    SDL_DestroyTexture(g_texture);
                    g_texture = NULL;
                }
#ifdef _WIN32
                nd_win_hud_reset();
#endif
                force_reupload = true;
                g_hud_dirty = true;
            } else if (ev.type == SDL_WINDOWEVENT) {
                if (ev.window.event == SDL_WINDOWEVENT_FOCUS_LOST ||
                    ev.window.event == SDL_WINDOWEVENT_MINIMIZED) {
                    raise_all_keys();
                    if (g_relative_mouse) {
                        set_relative_mouse(false);
                    }
                } else if (ev.window.event == SDL_WINDOWEVENT_SIZE_CHANGED ||
                           ev.window.event == SDL_WINDOWEVENT_RESIZED ||
                           ev.window.event == SDL_WINDOWEVENT_EXPOSED ||
                           ev.window.event == SDL_WINDOWEVENT_RESTORED) {
                    g_hud_dirty = true;
                } else if (ev.window.event == SDL_WINDOWEVENT_LEAVE) {
                    if (g_orb_hover && !g_orb_dragging) {
                        g_orb_hover = false;
                        g_hud_dirty = true;
                    }
                } else if (ev.window.event == SDL_WINDOWEVENT_FOCUS_GAINED ||
                           ev.window.event == SDL_WINDOWEVENT_SHOWN) {
                    disable_local_ime(g_window, false);
                    g_hud_dirty = true;
                }
            } else if (ev.type == SDL_TEXTINPUT) {
                /* Safety fallback: if a third-party IME bypasses IMM32 and commits non-ASCII UTF-8,
                   forward it cleanly and re-disable local IME so physical keys aren't hijacked. */
                if (ev.text.text[0] != '\0' && ((unsigned char)ev.text.text[0] >= 0x80)) {
                    LiSendUtf8TextEvent(ev.text.text, (unsigned int)strlen(ev.text.text));
                }
                disable_local_ime(g_window, false);
            } else if (ev.type == SDL_MOUSEMOTION) {
                if (g_relative_mouse) {
                    LiSendMouseMoveEvent((short)ev.motion.xrel, (short)ev.motion.yrel);
                } else {
                    if (!handle_hud_mouse_move(ev.motion.x, ev.motion.y)) {
                        send_absolute_mouse(ev.motion.x, ev.motion.y);
                    }
                }
            } else if (ev.type == SDL_MOUSEBUTTONDOWN || ev.type == SDL_MOUSEBUTTONUP) {
                unsigned int btn_bit = (ev.button.button < 16) ? (1u << ev.button.button) : 0u;
                if (ev.type == SDL_MOUSEBUTTONDOWN) {
                    if (handle_hud_mouse_down(ev.button.x, ev.button.y, ev.button.button)) {
                        g_suppress_mouse_up_mask |= btn_bit;
                        continue;
                    }
                } else if (g_suppress_mouse_up_mask & btn_bit) {
                    g_suppress_mouse_up_mask &= ~btn_bit;
                    handle_hud_mouse_up(ev.button.x, ev.button.y, ev.button.button);
                    continue;
                }
                if (!g_relative_mouse) {
                    send_absolute_mouse(ev.button.x, ev.button.y);
                }
                int btn = 0;
                switch (ev.button.button) {
                    case SDL_BUTTON_LEFT:   btn = BUTTON_LEFT; break;
                    case SDL_BUTTON_RIGHT:  btn = BUTTON_RIGHT; break;
                    case SDL_BUTTON_MIDDLE: btn = BUTTON_MIDDLE; break;
                    case SDL_BUTTON_X1:     btn = BUTTON_X1; break;
                    case SDL_BUTTON_X2:     btn = BUTTON_X2; break;
                    default: break;
                }
                if (btn != 0) {
                    char act = ev.type == SDL_MOUSEBUTTONDOWN ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE;
                    LiSendMouseButtonEvent(act, btn);
                }
            } else if (ev.type == SDL_MOUSEWHEEL) {
                int flip = (ev.wheel.direction == SDL_MOUSEWHEEL_FLIPPED) ? -1 : 1;
                if (ev.wheel.y != 0) {
                    LiSendHighResScrollEvent((short)(ev.wheel.y * 120 * flip));
                }
                if (ev.wheel.x != 0) {
                    LiSendHighResHScrollEvent((short)(ev.wheel.x * 120 * flip));
                }
            } else if (ev.type == SDL_KEYDOWN || ev.type == SDL_KEYUP) {
                if (ev.type == SDL_KEYDOWN && ev.key.repeat != 0) {
                    continue;
                }

                SDL_Keymod kmod = (SDL_Keymod)ev.key.keysym.mod;
                bool combo = (kmod & KMOD_CTRL) && (kmod & KMOD_ALT) && (kmod & KMOD_SHIFT);

                if (ev.type == SDL_KEYDOWN) {
                    if (ev.key.keysym.scancode == SDL_SCANCODE_F11 || (combo && ev.key.keysym.scancode == SDL_SCANCODE_F)) {
                        toggle_fullscreen();
                        continue;
                    }
                    if (combo && ev.key.keysym.scancode == SDL_SCANCODE_Q) {
                        raise_all_keys();
                        g_running = false;
                        continue;
                    }
                    if (combo && ev.key.keysym.scancode == SDL_SCANCODE_M) {
                        set_relative_mouse(!g_relative_mouse);
                        continue;
                    }
                    if (combo && ev.key.keysym.scancode == SDL_SCANCODE_Z) {
                        set_relative_mouse(false);
                        continue;
                    }
                    if (combo && ev.key.keysym.scancode == SDL_SCANCODE_K) {
                        toggle_swap_ctrl_cmd();
                        continue;
                    }
                    if (combo && ev.key.keysym.scancode == SDL_SCANCODE_A) {
                        toggle_fill_screen();
                        continue;
                    }
                    if (combo && ev.key.keysym.scancode == SDL_SCANCODE_S) {
                        g_show_stats_title = !g_show_stats_title;
                        g_hud_dirty = true;
                        if (!g_show_stats_title) {
                            char rtmp[64];
                            SDL_LockMutex(g_route_mutex);
                            snprintf(rtmp, sizeof(rtmp), "%s", g_route_label);
                            SDL_UnlockMutex(g_route_mutex);
                            snprintf(title, sizeof(title), "NodeDeck Remote Desktop — %s [%s]", host, rtmp);
                            SDL_SetWindowTitle(g_window, title);
                        }
                        continue;
                    }
                }

                bool is_extended = false;
                uint16_t vk = sdl_scancode_to_vk(ev.key.keysym.scancode, &is_extended);
                if (vk == 0) {
                    vk = sdl_keycode_to_vk(ev.key.keysym.sym, &is_extended);
                }
                if (vk == 0x14 && g_caps_to_ime && !(kmod & (KMOD_SHIFT | KMOD_CTRL | KMOD_ALT | KMOD_GUI))) {
                    /* macOS host: map CapsLock press -> Ctrl+Space so input method switches reliably.
                       Hold Shift+CapsLock to send normal VK_CAPITAL when real ALL-CAPS is needed. */
                    Uint32 now_ms = SDL_GetTicks();
                    if (ev.type == SDL_KEYDOWN) {
                        g_caps_last_down_tick = now_ms;
                        g_caps_handled_down = true;
                        send_macos_ime_switch();
                    } else {
                        /* Support locking-toggle CapsLock keyboards (e.g. macOS/Parallels) where
                           the second tap emits only KEYUP long after the initial KEYDOWN. */
                        if (!g_caps_handled_down || (now_ms - g_caps_last_down_tick) >= 500) {
                            send_macos_ime_switch();
                        }
                        g_caps_handled_down = false;
                    }
                    continue;
                }
                if (vk != 0) {
                    vk = remap_ctrl_cmd_vk(vk, &is_extended);
                    char mods = sdl_mods_to_moonlight(kmod);
                    bool down = (ev.type == SDL_KEYDOWN);
                    if (down) {
                        track_key_down(vk, is_extended);
                    } else {
                        track_key_up(vk, is_extended);
                    }
                    send_moonlight_key(vk, down, mods, is_extended);
                }
            }
        }

        /* Present newest frame via O(1) pointer swap under lock; upload texture completely outside lock */
        bool need_present = false;
        bool got_new_frame = false;
        int vw = g_video_w, vh = g_video_h;
        SDL_LockMutex(g_frame_mutex);
        if (g_has_new_frame && g_present_frame && g_present_frame->width > 0) {
            AVFrame *tmp = g_render_frame;
            g_render_frame = g_present_frame;
            g_present_frame = tmp;
            g_has_new_frame = false;
            got_new_frame = true;
        }
        SDL_UnlockMutex(g_frame_mutex);

        if ((got_new_frame || force_reupload) && g_render_frame && g_render_frame->width > 0) {
            if (upload_frame_to_texture(g_render_frame)) {
                vw = g_render_frame->width;
                vh = g_render_frame->height;
                need_present = true;
            }
            force_reupload = false;
        }

        if (need_present || g_hud_dirty) {
            bool dirty_now = g_hud_dirty;
            g_hud_dirty = false;
            int out_w = 1, out_h = 1;
            SDL_GetRendererOutputSize(g_renderer, &out_w, &out_h);
            SDL_Rect dst = compute_letterbox_rect(out_w, out_h, vw, vh);

            SDL_SetRenderDrawColor(g_renderer, 0, 0, 0, 255);
            SDL_RenderClear(g_renderer);
            if (g_texture) {
                SDL_RenderCopy(g_renderer, g_texture, NULL, &dst);
            }
            render_hud_overlay(out_w, out_h, dirty_now);
            SDL_RenderPresent(g_renderer);
        } else {
            SDL_Delay(1);
        }

        /* Update live telemetry every 1s */
        Uint32 now = SDL_GetTicks();
        if (now - last_stats_tick >= 1000) {
            double sec = (double)(now - last_stats_tick) / 1000.0;
            SDL_LockMutex(g_frame_mutex);
            uint32_t frames = g_stat_frames;
            uint32_t submitted = g_stat_submitted;
            uint64_t bytes = g_stat_bytes;
            int svw = g_video_w, svh = g_video_h;
            g_stat_frames = 0;
            g_stat_submitted = 0;
            g_stat_bytes = 0;
            g_stat_decode_ms_sum = 0.0;
            g_stat_decode_ms_cnt = 0;
            SDL_UnlockMutex(g_frame_mutex);

            uint32_t rtt = 0, rtt_var = 0;
            LiGetEstimatedRttInfo(&rtt, &rtt_var);
            g_measured_fps = (int)(frames / sec + 0.5);
            g_measured_mbps = ((double)bytes * 8.0) / (sec * 1000000.0);
            g_measured_rtt = rtt;
            g_hud_dirty = true;
            fprintf(stderr, "[nodedeck-stream] STATS fps=%d mbps=%.1f rtt=%u backend=%s frames=%llu submitted=%u\n",
                    g_measured_fps, g_measured_mbps, rtt, g_decoder_backend,
                    (unsigned long long)frames, (unsigned)submitted);
            fflush(stderr);

            run_stream_stall_watchdog(
                frames, submitted,
                &zero_frame_secs, &active_stall_secs, &decoder_stall_secs
            );

            if (g_show_stats_title) {
                char rtmp[64];
                SDL_LockMutex(g_route_mutex);
                snprintf(rtmp, sizeof(rtmp), "%s", g_route_label);
                SDL_UnlockMutex(g_route_mutex);
                snprintf(
                    title, sizeof(title),
                    "NodeDeck — %s [%s | %s %dx%d @ %dfps | %.1f Mbps | %ums | %s] (Ctrl+Alt+Shift+M/F/Q)",
                    host, rtmp, g_decoder_backend, svw, svh, g_measured_fps, g_measured_mbps, rtt,
                    g_relative_mouse ? "RelMouse" : "AbsMouse"
                );
                SDL_SetWindowTitle(g_window, title);
            }
            last_stats_tick = now;
        }
    }

    if (g_exit_file[0] != '\0') {
        FILE *ef = fopen(g_exit_file, "wb");
        if (ef) {
            fprintf(ef, "{\"remote_terminated\":%s,\"code\":%d}\n",
                    g_remote_terminated ? "true" : "false", g_terminated_code);
            fclose(ef);
        }
    }
    if (g_texture_pipe_mode) {
        release_all_remote_modifiers();
        if (g_input_mutex) {
            SDL_LockMutex(g_input_mutex);
            g_input_allowed = false;
            SDL_UnlockMutex(g_input_mutex);
        }
        texpipe_signal_stop();
        LiStopConnection();
        if (route_thr) {
            SDL_WaitThread(route_thr, NULL);
        }
        texpipe_join_and_cleanup();
    } else {
        SDL_SetRelativeMouseMode(SDL_FALSE);
        raise_all_keys();
        LiStopConnection();
        if (route_thr) {
            SDL_WaitThread(route_thr, NULL);
        }
#ifdef _WIN32
        nd_win_hud_shutdown();
#endif
        if (g_texture) SDL_DestroyTexture(g_texture);
        if (g_renderer) SDL_DestroyRenderer(g_renderer);
        if (g_window) SDL_DestroyWindow(g_window);
    }
    if (g_frame_mutex) SDL_DestroyMutex(g_frame_mutex);
    if (g_route_mutex) SDL_DestroyMutex(g_route_mutex);
    gamepad_shutdown();
    SDL_Quit();
#ifdef _WIN32
    WSACleanup();
#endif
    return 0;
}
