#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <objidl.h>
#include <gdiplus.h>
#include <cmath>
#include <cstdio>
#include <cstring>

#include "win_hud.h"

using namespace Gdiplus;

enum {
    WBTN_NONE = 0,
    WBTN_PILL = 1,
    WBTN_ORB = 2,
    WBTN_CLOSE = 3,
    WBTN_PIN_HUD = 4,
    WBTN_FS = 5,
    WBTN_MOUSE = 6,
    WBTN_CAPS_IME = 7,
    WBTN_CAD = 8,
    WBTN_SUPER = 9,
    WBTN_DISC = 10
};

struct WBuf {
    wchar_t s[256];
    int len;
};

static WBuf utf8_to_wbuf(const char *src) {
    WBuf b;
    b.s[0] = L'\0';
    b.len = 0;
    if (!src || !src[0]) return b;
    int n = MultiByteToWideChar(CP_UTF8, 0, src, -1, b.s, 255);
    if (n > 1) {
        b.s[n - 1] = L'\0';
        b.len = n - 1;
    }
    return b;
}

static ULONG_PTR g_gdip_token = 0;

struct CachedWidget {
    SDL_Texture *tex;
    int w;
    int h;
};

static CachedWidget g_tex_pill = {nullptr, 0, 0};
static CachedWidget g_tex_orb = {nullptr, 0, 0};
static CachedWidget g_tex_panel = {nullptr, 0, 0};
static SDL_Renderer *g_cached_renderer = nullptr;
static bool g_has_cached = false;

static SDL_Rect g_draw_pill = {0, 0, 0, 0};
static SDL_Rect g_draw_orb = {0, 0, 0, 0};
static SDL_Rect g_draw_panel = {0, 0, 0, 0};
static NdWinHudLayout g_last_layout;

static void destroy_widget(CachedWidget *w) {
    if (w->tex) {
        SDL_DestroyTexture(w->tex);
        w->tex = nullptr;
    }
    w->w = 0;
    w->h = 0;
}

void nd_win_hud_init(void) {
    if (g_gdip_token == 0) {
        GdiplusStartupInput input;
        GdiplusStartup(&g_gdip_token, &input, nullptr);
    }
}

void nd_win_hud_shutdown(void) {
    destroy_widget(&g_tex_pill);
    destroy_widget(&g_tex_orb);
    destroy_widget(&g_tex_panel);
    g_cached_renderer = nullptr;
    g_has_cached = false;
    if (g_gdip_token != 0) {
        GdiplusShutdown(g_gdip_token);
        g_gdip_token = 0;
    }
}

static bool pt_in_rect(int x, int y, const SDL_Rect &r) {
    return r.w > 0 && r.h > 0 && x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h;
}

static Color route_color(int kind) {
    switch (kind) {
        case 1:  return Color(255, 61, 201, 124);  /* P2P UDP: macOS online green */
        case 2:  return Color(255, 44, 196, 174);  /* P2P TCP: NodeDeck teal */
        case 3:  return Color(255, 240, 164, 66);  /* UDP Relay: amber */
        case 4:  return Color(255, 237, 106, 111); /* TCP Relay: coral red */
        default: return Color(255, 61, 201, 124);  /* Direct / LAN: green */
    }
}

static void add_rounded_rect(GraphicsPath &path, REAL x, REAL y, REAL w, REAL h, REAL r) {
    if (r < 0.5f) {
        path.AddRectangle(RectF(x, y, w, h));
        return;
    }
    REAL max_r = (w < h ? w : h) * 0.5f;
    if (r > max_r) r = max_r;
    REAL d = r * 2.0f;
    path.AddArc(x, y, d, d, 180.0f, 90.0f);
    path.AddArc(x + w - d, y, d, d, 270.0f, 90.0f);
    path.AddArc(x + w - d, y + h - d, d, d, 0.0f, 90.0f);
    path.AddArc(x, y + h - d, d, d, 90.0f, 90.0f);
    path.CloseFigure();
}

static void fill_rounded_rect(Graphics &g, REAL x, REAL y, REAL w, REAL h, REAL r, Color c) {
    GraphicsPath path;
    add_rounded_rect(path, x, y, w, h, r);
    SolidBrush br(c);
    g.FillPath(&br, &path);
}

static void stroke_rounded_rect(Graphics &g, REAL x, REAL y, REAL w, REAL h, REAL r, Color c, REAL width) {
    GraphicsPath path;
    add_rounded_rect(path, x, y, w, h, r);
    Pen pen(c, width);
    g.DrawPath(&pen, &path);
}

static void draw_soft_rounded_shadow(Graphics &g, REAL x, REAL y, REAL w, REAL h, REAL r, float sc) {
    for (int i = 4; i >= 1; i--) {
        REAL spread = i * 2.0f * sc;
        BYTE alpha = (BYTE)(34 / i);
        fill_rounded_rect(g, x - spread * 0.5f, y + (2.0f * sc) - spread * 0.25f, w + spread, h + spread, r + spread * 0.5f, Color(alpha, 0, 0, 0));
    }
}

static void draw_soft_circle_shadow(Graphics &g, REAL cx, REAL cy, REAL r, float sc) {
    for (int i = 4; i >= 1; i--) {
        REAL rr = r + i * 1.8f * sc;
        BYTE alpha = (BYTE)(38 / i);
        SolidBrush br(Color(alpha, 0, 0, 0));
        g.FillEllipse(&br, cx - rr, cy + 1.8f * sc - rr, rr * 2.0f, rr * 2.0f);
    }
}

static void upload_bitmap_to_widget(SDL_Renderer *renderer, Bitmap &bmp, CachedWidget *dst) {
    int w = (int)bmp.GetWidth();
    int h = (int)bmp.GetHeight();
    if (w <= 0 || h <= 0) return;

    if (!dst->tex || dst->w != w || dst->h != h) {
        destroy_widget(dst);
        dst->tex = SDL_CreateTexture(renderer, SDL_PIXELFORMAT_ARGB8888, SDL_TEXTUREACCESS_STREAMING, w, h);
        if (!dst->tex) return;
        SDL_SetTextureBlendMode(dst->tex, SDL_BLENDMODE_BLEND);
        dst->w = w;
        dst->h = h;
    }

    Rect lock_rc(0, 0, w, h);
    BitmapData bd;
    if (bmp.LockBits(&lock_rc, ImageLockModeRead, PixelFormat32bppARGB, &bd) == Ok) {
        SDL_UpdateTexture(dst->tex, nullptr, bd.Scan0, bd.Stride);
        bmp.UnlockBits(&bd);
    }
}

static Font *make_font(const wchar_t *primary, const wchar_t *fallback, REAL px_size, INT style) {
    FontFamily fam(primary);
    if (fam.IsAvailable()) {
        return new Font(&fam, px_size, style, UnitPixel);
    }
    FontFamily fb(fallback);
    if (fb.IsAvailable()) {
        return new Font(&fb, px_size, style, UnitPixel);
    }
    return new Font(FontFamily::GenericSansSerif(), px_size, style, UnitPixel);
}

static REAL measure_w(Graphics &g, const wchar_t *txt, const Font *f) {
    if (!txt || !txt[0] || !f) return 0.0f;
    StringFormat sf(StringFormat::GenericTypographic());
    sf.SetFormatFlags(sf.GetFormatFlags() | StringFormatFlagsMeasureTrailingSpaces);
    RectF out;
    g.MeasureString(txt, -1, f, PointF(0, 0), &sf, &out);
    return out.Width;
}

static void draw_text_left(Graphics &g, const wchar_t *txt, const Font *f, REAL x, REAL y, REAL w, REAL h, Color c) {
    if (!txt || !txt[0] || !f) return;
    SolidBrush br(c);
    StringFormat sf(StringFormat::GenericTypographic());
    sf.SetAlignment(StringAlignmentNear);
    sf.SetLineAlignment(StringAlignmentCenter);
    sf.SetTrimming(StringTrimmingEllipsisCharacter);
    sf.SetFormatFlags(sf.GetFormatFlags() | StringFormatFlagsNoWrap | StringFormatFlagsNoClip);
    g.DrawString(txt, -1, f, RectF(x, y, w, h), &sf, &br);
}

static void draw_text_center(Graphics &g, const wchar_t *txt, const Font *f, REAL x, REAL y, REAL w, REAL h, Color c) {
    if (!txt || !txt[0] || !f) return;
    SolidBrush br(c);
    StringFormat sf(StringFormat::GenericTypographic());
    sf.SetAlignment(StringAlignmentCenter);
    sf.SetLineAlignment(StringAlignmentCenter);
    sf.SetTrimming(StringTrimmingEllipsisCharacter);
    sf.SetFormatFlags(sf.GetFormatFlags() | StringFormatFlagsNoWrap | StringFormatFlagsNoClip);
    g.DrawString(txt, -1, f, RectF(x, y, w, h), &sf, &br);
}

static void draw_text_right(Graphics &g, const wchar_t *txt, const Font *f, REAL x, REAL y, REAL w, REAL h, Color c) {
    if (!txt || !txt[0] || !f) return;
    SolidBrush br(c);
    StringFormat sf(StringFormat::GenericTypographic());
    sf.SetAlignment(StringAlignmentFar);
    sf.SetLineAlignment(StringAlignmentCenter);
    sf.SetTrimming(StringTrimmingEllipsisCharacter);
    sf.SetFormatFlags(sf.GetFormatFlags() | StringFormatFlagsNoWrap | StringFormatFlagsNoClip);
    g.DrawString(txt, -1, f, RectF(x, y, w, h), &sf, &br);
}

static void draw_ios_switch(Graphics &g, REAL x, REAL y, REAL w, REAL h, bool on, bool hovered, bool pressed, float sc) {
    Color track = on
        ? (pressed ? Color(255, 16, 110, 96) : (hovered ? Color(255, 24, 154, 136) : Color(255, 20, 133, 117)))
        : (pressed ? Color(220, 62, 65, 74)  : (hovered ? Color(230, 88, 92, 102) : Color(210, 74, 77, 86)));
    fill_rounded_rect(g, x, y, w, h, h * 0.5f, track);
    REAL pad = 2.0f * sc;
    REAL knob = h - pad * 2.0f;
    REAL kx = on ? (x + w - knob - pad) : (x + pad);
    SolidBrush shadow(Color(55, 0, 0, 0));
    g.FillEllipse(&shadow, kx, y + pad + 0.8f * sc, knob, knob);
    SolidBrush kb(Color(255, 250, 252, 255));
    g.FillEllipse(&kb, kx, y + pad, knob, knob);
}

static void draw_button_gdip(
    Graphics &g, REAL x, REAL y, REAL w, REAL h,
    const wchar_t *label, const Font *font,
    bool active, bool danger, bool hovered, bool pressed, float sc
) {
    Color bg;
    Color border;
    if (danger) {
        bg = pressed ? Color(250, 168, 42, 46)
           : (hovered ? Color(245, 218, 66, 70) : Color(235, 199, 59, 64));
        border = Color(pressed ? 110 : 50, 255, 255, 255);
    } else if (active) {
        bg = pressed ? Color(250, 15, 106, 93)
           : (hovered ? Color(245, 24, 152, 134) : Color(235, 20, 133, 117));
        border = Color(pressed ? 120 : 60, 255, 255, 255);
    } else {
        bg = pressed ? Color(235, 42, 44, 50)
           : (hovered ? Color(220, 74, 77, 86) : Color(195, 58, 60, 68));
        border = Color(pressed ? 95 : (hovered ? 60 : 34), 255, 255, 255);
    }
    REAL rad = 7.0f * sc;
    fill_rounded_rect(g, x, y, w, h, rad, bg);
    stroke_rounded_rect(g, x + 0.5f, y + 0.5f, w - 1.0f, h - 1.0f, rad, border, 1.0f);
    REAL y_shift = pressed ? (0.8f * sc) : 0.0f;
    draw_text_center(g, label, font, x + 4.0f * sc, y + y_shift, w - 8.0f * sc, h, Color(255, 245, 247, 250));
}

void nd_win_hud_render(
    SDL_Renderer *renderer,
    int out_w,
    int out_h,
    float sc,
    bool dirty,
    const NdWinHudState *st,
    NdWinHudLayout *L
) {
    if (!renderer || !st || !L || out_w <= 0 || out_h <= 0) return;
    if (g_gdip_token == 0) nd_win_hud_init();
    if (renderer != g_cached_renderer) {
        destroy_widget(&g_tex_pill);
        destroy_widget(&g_tex_orb);
        destroy_widget(&g_tex_panel);
        g_cached_renderer = renderer;
        g_has_cached = false;
    }

    if (dirty || !g_has_cached) {
        Color accent = route_color(st->route_kind);
        bool relay_warn = (st->route_kind == 3 || st->route_kind == 4);

        Font *f_pill   = make_font(L"Cascadia Code", L"Consolas", 11.5f * sc, FontStyleBold);
        Font *f_pill_m = make_font(L"Cascadia Code", L"Consolas", 11.5f * sc, FontStyleRegular);
        Font *f_title  = make_font(L"Microsoft YaHei UI", L"Segoe UI", 13.5f * sc, FontStyleBold);
        Font *f_body   = make_font(L"Microsoft YaHei UI", L"Segoe UI", 12.0f * sc, FontStyleRegular);
        Font *f_btn    = make_font(L"Microsoft YaHei UI", L"Segoe UI", 12.0f * sc, FontStyleBold);
        Font *f_cap    = make_font(L"Microsoft YaHei UI", L"Segoe UI", 10.5f * sc, FontStyleRegular);
        Font *f_val    = make_font(L"Cascadia Code", L"Consolas", 11.5f * sc, FontStyleBold);

        /* ---- 1. Top-Center Frosted Transport Pill ---- */
        {
            char route_utf8[96];
            if (st->route_kind == 4) {
                snprintf(route_utf8, sizeof(route_utf8), "! %s", st->route_label ? st->route_label : "TCP Relay");
            } else {
                snprintf(route_utf8, sizeof(route_utf8), "%s", st->route_label ? st->route_label : "Direct");
            }
            WBuf w_route = utf8_to_wbuf(route_utf8);

            char rest_utf8[192];
            if (st->toast_active && !st->menu_open && st->toast_text && st->toast_text[0]) {
                snprintf(rest_utf8, sizeof(rest_utf8), " \xC2\xB7 %s", st->toast_text);
            } else if (st->hud_expanded) {
                snprintf(rest_utf8, sizeof(rest_utf8),
                    " \xC2\xB7 %d/%d FPS \xC2\xB7 %.1f Mbps \xC2\xB7 %dx%d \xC2\xB7 %s \xC2\xB7 %ums",
                    st->measured_fps, st->target_fps, st->measured_mbps,
                    st->video_w, st->video_h, st->decoder_backend ? st->decoder_backend : "SW", st->measured_rtt);
            } else if (st->measured_rtt > 0) {
                snprintf(rest_utf8, sizeof(rest_utf8), " \xC2\xB7 %ums \xC2\xB7 %.1f Mbps", st->measured_rtt, st->measured_mbps);
            } else {
                snprintf(rest_utf8, sizeof(rest_utf8), " \xC2\xB7 %.1f Mbps", st->measured_mbps);
            }
            WBuf w_rest = utf8_to_wbuf(rest_utf8);

            Bitmap measure_bmp(1, 1, PixelFormat32bppARGB);
            Graphics mg(&measure_bmp);
            mg.SetTextRenderingHint(TextRenderingHintAntiAliasGridFit);
            REAL wr = measure_w(mg, w_route.s, f_pill);
            REAL wt = measure_w(mg, w_rest.s, f_pill_m);

            REAL pad_x = 12.0f * sc;
            REAL dot_d = 7.0f * sc;
            REAL dot_gap = 7.0f * sc;
            REAL pill_w = pad_x * 2.0f + dot_d + dot_gap + wr + wt + 4.0f * sc;
            REAL pill_h = 26.0f * sc;
            int margin = (int)std::ceil(8.0f * sc);
            int tex_w = (int)std::ceil(pill_w) + margin * 2;
            int tex_h = (int)std::ceil(pill_h) + margin * 2;

            int pill_x = (out_w - (int)std::ceil(pill_w)) / 2;
            int pill_y = (int)(10.0f * sc);
            L->pill_rect = { pill_x, pill_y, (int)std::ceil(pill_w), (int)std::ceil(pill_h) };
            g_draw_pill = { pill_x - margin, pill_y - margin, tex_w, tex_h };

            Bitmap bmp(tex_w, tex_h, PixelFormat32bppARGB);
            Graphics g(&bmp);
            g.SetSmoothingMode(SmoothingModeHighQuality);
            g.SetTextRenderingHint(TextRenderingHintAntiAliasGridFit);
            g.Clear(Color(0, 0, 0, 0));

            bool prs = (st->pressed_btn == WBTN_PILL) && pt_in_rect(st->mouse_px, st->mouse_py, L->pill_rect);
            draw_soft_rounded_shadow(g, (REAL)margin, (REAL)margin, pill_w, pill_h, pill_h * 0.5f, sc);
            fill_rounded_rect(g, (REAL)margin, (REAL)margin, pill_w, pill_h, pill_h * 0.5f,
                prs ? Color(225, 42, 44, 50) : Color(195, 24, 25, 30));
            stroke_rounded_rect(g, (REAL)margin + 0.5f, (REAL)margin + 0.5f, pill_w - 1.0f, pill_h - 1.0f, pill_h * 0.5f,
                Color(relay_warn ? 165 : 72, accent.GetR(), accent.GetG(), accent.GetB()), 1.0f);

            SolidBrush dot_br(accent);
            g.FillEllipse(&dot_br, (REAL)margin + pad_x, (REAL)margin + (pill_h - dot_d) * 0.5f, dot_d, dot_d);
            REAL tx = (REAL)margin + pad_x + dot_d + dot_gap;
            draw_text_left(g, w_route.s, f_pill, tx, (REAL)margin, wr + 4.0f * sc, pill_h, relay_warn ? accent : Color(255, 244, 246, 250));
            draw_text_left(g, w_rest.s, f_pill_m, tx + wr, (REAL)margin, wt + 6.0f * sc, pill_h, Color(215, 226, 232, 240));

            upload_bitmap_to_widget(renderer, bmp, &g_tex_pill);
        }

        /* ---- 2. 1:1 macOS & iPad 44pt Edge-Docked Floating Orb ---- */
        REAL orb_d = 44.0f * sc;
        REAL orb_r = orb_d * 0.5f;
        int min_cy = (int)(48.0f * sc);
        int max_cy = out_h - (int)(48.0f * sc);
        if (max_cy < min_cy) max_cy = min_cy;
        int cy = (int)(out_h * st->orb_y_ratio) + (st->orb_dragging ? st->orb_drag_dy : 0);
        if (cy < min_cy) cy = min_cy;
        if (cy > max_cy) cy = max_cy;

        bool expanded = st->orb_hover || st->menu_open || st->orb_dragging;
        int base_cx = st->orb_docked_right
            ? (expanded ? (out_w - (int)(orb_r + 12.0f * sc)) : (out_w - (int)(8.0f * sc)))
            : (expanded ? (int)(orb_r + 12.0f * sc) : (int)(8.0f * sc));
        int cx = base_cx + (st->orb_dragging ? st->orb_drag_dx : 0);
        if (cx < (int)(orb_r * 0.4f)) cx = (int)(orb_r * 0.4f);
        if (cx > out_w - (int)(orb_r * 0.4f)) cx = out_w - (int)(orb_r * 0.4f);

        L->orb_rect = { cx - (int)orb_r, cy - (int)orb_r, (int)std::ceil(orb_d), (int)std::ceil(orb_d) };
        int hit_x = st->orb_docked_right
            ? (expanded ? L->orb_rect.x : out_w - (int)(28.0f * sc))
            : (expanded ? L->orb_rect.x : 0);
        int hit_w = expanded ? L->orb_rect.w : (int)(28.0f * sc);
        L->orb_hit_rect = { hit_x, L->orb_rect.y - (int)(4.0f * sc), hit_w, L->orb_rect.h + (int)(8.0f * sc) };

        {
            int margin = (int)std::ceil(12.0f * sc);
            int tex_s = (int)std::ceil(orb_d) + margin * 2;
            g_draw_orb = { L->orb_rect.x - margin, L->orb_rect.y - margin, tex_s, tex_s };

            Bitmap bmp(tex_s, tex_s, PixelFormat32bppARGB);
            Graphics g(&bmp);
            g.SetSmoothingMode(SmoothingModeHighQuality);
            g.Clear(Color(0, 0, 0, 0));

            REAL ocx = (REAL)margin + orb_r;
            REAL ocy = (REAL)margin + orb_r;
            bool prs = (st->pressed_btn == WBTN_ORB);

            draw_soft_circle_shadow(g, ocx, ocy, orb_r, sc);

            Color fill_c = prs
                ? Color(238, 20, 133, 117)
                : (st->menu_open ? Color(232, 42, 44, 52) : (expanded ? Color(224, 36, 38, 44) : Color(196, 30, 32, 38)));
            SolidBrush orb_br(fill_c);
            g.FillEllipse(&orb_br, (REAL)margin, (REAL)margin, orb_d, orb_d);

            Pen rim(Color(expanded ? 92 : 56, 255, 255, 255), 1.0f);
            g.DrawEllipse(&rim, (REAL)margin + 0.5f, (REAL)margin + 0.5f, orb_d - 1.0f, orb_d - 1.0f);

            REAL icy = ocy - 3.5f * sc;
            if (st->menu_open) {
                Pen xp(Color(245, 248, 250, 255), 2.0f * sc);
                xp.SetStartCap(LineCapRound);
                xp.SetEndCap(LineCapRound);
                REAL arm = 5.5f * sc;
                g.DrawLine(&xp, ocx - arm, icy - arm, ocx + arm, icy + arm);
                g.DrawLine(&xp, ocx + arm, icy - arm, ocx - arm, icy + arm);
            } else {
                Pen lp(Color(235, 245, 247, 252), 1.6f * sc);
                lp.SetStartCap(LineCapRound);
                lp.SetEndCap(LineCapRound);
                REAL lw = 15.0f * sc;
                REAL lx1 = ocx - lw * 0.5f, lx2 = ocx + lw * 0.5f;
                REAL sp = 4.3f * sc;
                g.DrawLine(&lp, lx1, icy - sp, lx2, icy - sp);
                g.DrawLine(&lp, lx1, icy,      lx2, icy);
                g.DrawLine(&lp, lx1, icy + sp, lx2, icy + sp);
                REAL kr = 2.2f * sc;
                SolidBrush kb(Color(255, 250, 252, 255));
                g.FillEllipse(&kb, lx1 + 3.2f * sc - kr,  icy - sp - kr, kr * 2.0f, kr * 2.0f);
                g.FillEllipse(&kb, lx2 - 3.5f * sc - kr,  icy - kr,      kr * 2.0f, kr * 2.0f);
                g.FillEllipse(&kb, ocx - 1.0f * sc - kr,  icy + sp - kr, kr * 2.0f, kr * 2.0f);
            }

            REAL sd = 5.5f * sc;
            SolidBrush sdot(accent);
            g.FillEllipse(&sdot, ocx - sd * 0.5f, ocy + 9.0f * sc - sd * 0.5f, sd, sd);

            upload_bitmap_to_widget(renderer, bmp, &g_tex_orb);
        }

        /* ---- 3. 1:1 macOS & iPad Popover Control Panel ---- */
        L->panel_rect = {0, 0, 0, 0};
        if (st->menu_open) {
            bool zh = st->is_zh;
            REAL pad = 14.0f * sc;
            REAL pw = 300.0f * sc;
            REAL hdr_h = 24.0f * sc;
            REAL card_h = 142.0f * sc;
            REAL btn_h = 30.0f * sc;
            REAL row_h = 30.0f * sc;
            REAL gap = 10.0f * sc;
            REAL toast_h = (st->toast_active && st->toast_text && st->toast_text[0]) ? (22.0f * sc) : 0.0f;
            REAL ph = pad + hdr_h + gap + card_h + gap + btn_h + gap + row_h + gap + 1.0f + gap + btn_h + toast_h + pad;

            int px = st->orb_docked_right
                ? (L->orb_rect.x - (int)std::ceil(pw) - (int)(12.0f * sc))
                : (L->orb_rect.x + L->orb_rect.w + (int)(12.0f * sc));
            if (px < (int)(10.0f * sc)) px = (int)(10.0f * sc);
            if (px + (int)pw > out_w - (int)(10.0f * sc)) px = out_w - (int)pw - (int)(10.0f * sc);
            int py = cy - (int)(ph * 0.25f);
            if (py < (int)(12.0f * sc)) py = (int)(12.0f * sc);
            if (py + (int)ph > out_h - (int)(12.0f * sc)) py = out_h - (int)ph - (int)(12.0f * sc);

            L->panel_rect = { px, py, (int)std::ceil(pw), (int)std::ceil(ph) };
            int margin = (int)std::ceil(16.0f * sc);
            int tex_w = L->panel_rect.w + margin * 2;
            int tex_h = L->panel_rect.h + margin * 2;
            g_draw_panel = { px - margin, py - margin, tex_w, tex_h };

            Bitmap bmp(tex_w, tex_h, PixelFormat32bppARGB);
            Graphics g(&bmp);
            g.SetSmoothingMode(SmoothingModeHighQuality);
            g.SetTextRenderingHint(TextRenderingHintAntiAliasGridFit);
            g.Clear(Color(0, 0, 0, 0));

            REAL bx = (REAL)margin, by = (REAL)margin;
            draw_soft_rounded_shadow(g, bx, by, pw, ph, 14.0f * sc, sc);
            fill_rounded_rect(g, bx, by, pw, ph, 14.0f * sc, Color(238, 37, 37, 40));
            stroke_rounded_rect(g, bx + 0.5f, by + 0.5f, pw - 1.0f, ph - 1.0f, 14.0f * sc, Color(52, 255, 255, 255), 1.0f);

            REAL ix = bx + pad;
            REAL iw = pw - pad * 2.0f;
            REAL cur_y = by + pad;

            REAL hd = 8.0f * sc;
            SolidBrush hdot(accent);
            g.FillEllipse(&hdot, ix, cur_y + (hdr_h - hd) * 0.5f, hd, hd);
            WBuf w_title = utf8_to_wbuf(st->stream_title && st->stream_title[0] ? st->stream_title : "NodeDeck");
            draw_text_left(g, w_title.s, f_title, ix + hd + 8.0f * sc, cur_y, iw - hd - 36.0f * sc, hdr_h, Color(255, 245, 247, 250));

            REAL cbd = 22.0f * sc;
            REAL cbx = bx + pw - pad - cbd;
            REAL cby = cur_y + (hdr_h - cbd) * 0.5f;
            L->btn_close_rect = { px + (int)(cbx - bx), py + (int)(cby - by), (int)std::ceil(cbd), (int)std::ceil(cbd) };
            bool cb_hov = pt_in_rect(st->mouse_px, st->mouse_py, L->btn_close_rect);
            bool cb_prs = (st->pressed_btn == WBTN_CLOSE) && cb_hov;
            SolidBrush cb_br(cb_prs ? Color(220, 110, 114, 124) : (cb_hov ? Color(200, 82, 85, 94) : Color(145, 62, 65, 72)));
            g.FillEllipse(&cb_br, cbx, cby, cbd, cbd);
            Pen cxp(Color(235, 240, 242, 248), 1.7f * sc);
            cxp.SetStartCap(LineCapRound); cxp.SetEndCap(LineCapRound);
            REAL carm = 3.8f * sc;
            g.DrawLine(&cxp, cbx + cbd * 0.5f - carm, cby + cbd * 0.5f - carm, cbx + cbd * 0.5f + carm, cby + cbd * 0.5f + carm);
            g.DrawLine(&cxp, cbx + cbd * 0.5f + carm, cby + cbd * 0.5f - carm, cbx + cbd * 0.5f - carm, cby + cbd * 0.5f + carm);
            cur_y += hdr_h + gap;

            /* Inset Telemetry Card */
            fill_rounded_rect(g, ix, cur_y, iw, card_h, 10.0f * sc, Color(115, 10, 10, 14));
            stroke_rounded_rect(g, ix + 0.5f, cur_y + 0.5f, iw - 1.0f, card_h - 1.0f, 10.0f * sc, Color(24, 255, 255, 255), 1.0f);

            REAL cp = 10.0f * sc;
            REAL sw_w = 34.0f * sc, sw_h = 19.0f * sc;
            draw_text_left(g, zh ? L"性能监测" : L"Telemetry", f_btn, ix + cp, cur_y + 7.0f * sc, 110.0f * sc, sw_h, Color(240, 244, 246, 250));

            REAL pin_lbl_w = 64.0f * sc;
            REAL sw_x = ix + iw - cp - sw_w;
            REAL sw_y = cur_y + 7.0f * sc;
            L->btn_hud_rect = { px + (int)(sw_x - pin_lbl_w - bx), py + (int)(sw_y - by), (int)std::ceil(sw_w + pin_lbl_w), (int)std::ceil(sw_h) };
            bool hud_hov = pt_in_rect(st->mouse_px, st->mouse_py, L->btn_hud_rect);
            bool hud_prs = (st->pressed_btn == WBTN_PIN_HUD) && hud_hov;
            draw_text_right(g, zh ? L"常驻浮窗" : L"Pin HUD", f_cap, sw_x - pin_lbl_w, sw_y, pin_lbl_w - 6.0f * sc, sw_h, Color(185, 220, 224, 234));
            draw_ios_switch(g, sw_x, sw_y, sw_w, sw_h, st->hud_expanded, hud_hov, hud_prs, sc);

            REAL col1 = ix + cp;
            REAL col2 = ix + iw * 0.5f + 4.0f * sc;
            REAL col_w = iw * 0.5f - cp - 4.0f * sc;
            REAL sy1 = cur_y + 33.0f * sc;
            REAL sstep = 35.0f * sc;
            char b_fps[32], b_mbps[32], b_res[32], b_rtt[32];
            snprintf(b_fps, sizeof(b_fps), "%d / %d fps", st->measured_fps, st->target_fps);
            snprintf(b_mbps, sizeof(b_mbps), "%.1f Mbps", st->measured_mbps);
            snprintf(b_res, sizeof(b_res), "%dx%d", st->video_w, st->video_h);
            snprintf(b_rtt, sizeof(b_rtt), st->measured_rtt > 0 ? "%u ms" : "—", st->measured_rtt);

            WBuf w_fps = utf8_to_wbuf(b_fps);
            WBuf w_mbps = utf8_to_wbuf(b_mbps);
            WBuf w_res = utf8_to_wbuf(b_res);
            WBuf w_dec = utf8_to_wbuf(st->decoder_backend ? st->decoder_backend : "SW");
            WBuf w_rtt = utf8_to_wbuf(b_rtt);
            WBuf w_rt = utf8_to_wbuf(st->route_label ? st->route_label : "Direct");

            Color white_c(255, 245, 247, 250);
            Color cap_c(165, 210, 216, 228);
            draw_text_left(g, L"FPS",                         f_cap, col1, sy1,            col_w, 15.0f * sc, cap_c);
            draw_text_left(g, w_fps.s,                        f_val, col1, sy1 + 15.0f*sc, col_w, 17.0f * sc, white_c);
            draw_text_left(g, zh ? L"码率" : L"Bitrate",      f_cap, col2, sy1,            col_w, 15.0f * sc, cap_c);
            draw_text_left(g, w_mbps.s,                       f_val, col2, sy1 + 15.0f*sc, col_w, 17.0f * sc, white_c);

            draw_text_left(g, zh ? L"分辨率" : L"Resolution", f_cap, col1, sy1 + sstep,            col_w, 15.0f * sc, cap_c);
            draw_text_left(g, w_res.s,                        f_val, col1, sy1 + sstep + 15.0f*sc, col_w, 17.0f * sc, white_c);
            draw_text_left(g, zh ? L"硬件解码" : L"Decoder",  f_cap, col2, sy1 + sstep,            col_w, 15.0f * sc, cap_c);
            draw_text_left(g, w_dec.s,                        f_val, col2, sy1 + sstep + 15.0f*sc, col_w, 17.0f * sc, white_c);

            draw_text_left(g, zh ? L"网络 RTT" : L"RTT",      f_cap, col1, sy1 + sstep*2,            col_w, 15.0f * sc, cap_c);
            draw_text_left(g, w_rtt.s,                        f_val, col1, sy1 + sstep*2 + 15.0f*sc, col_w, 17.0f * sc, white_c);
            draw_text_left(g, zh ? L"传输路径" : L"Route",    f_cap, col2, sy1 + sstep*2,            col_w, 15.0f * sc, cap_c);
            draw_text_left(g, w_rt.s,                         f_val, col2, sy1 + sstep*2 + 15.0f*sc, col_w, 17.0f * sc, accent);
            cur_y += card_h + gap;

            /* Quick 2-column buttons */
            REAL b_gap = 8.0f * sc;
            REAL half_w = (iw - b_gap) * 0.5f;
            L->btn_fs_rect = { px + (int)(ix - bx), py + (int)(cur_y - by), (int)std::ceil(half_w), (int)std::ceil(btn_h) };
            L->btn_mouse_rect = { px + (int)(ix + half_w + b_gap - bx), py + (int)(cur_y - by), (int)std::ceil(iw - half_w - b_gap), (int)std::ceil(btn_h) };
            draw_button_gdip(g, ix, cur_y, half_w, btn_h,
                st->fullscreen ? (zh ? L"退出全屏 (F11)" : L"Exit Fullscreen") : (zh ? L"全屏显示 (F11)" : L"Fullscreen (F11)"),
                f_btn, st->fullscreen, false,
                pt_in_rect(st->mouse_px, st->mouse_py, L->btn_fs_rect),
                st->pressed_btn == WBTN_FS && pt_in_rect(st->mouse_px, st->mouse_py, L->btn_fs_rect), sc);
            draw_button_gdip(g, ix + half_w + b_gap, cur_y, iw - half_w - b_gap, btn_h,
                st->relative_mouse ? (zh ? L"相对鼠标 · 开" : L"Rel Mouse · On") : (zh ? L"相对鼠标锁定" : L"Relative Mouse"),
                f_btn, st->relative_mouse, false,
                pt_in_rect(st->mouse_px, st->mouse_py, L->btn_mouse_rect),
                st->pressed_btn == WBTN_MOUSE && pt_in_rect(st->mouse_px, st->mouse_py, L->btn_mouse_rect), sc);
            cur_y += btn_h + gap;

            /* macOS-style Switch Row */
            L->btn_caps_ime_rect = { px + (int)(ix - bx), py + (int)(cur_y - by), (int)std::ceil(iw), (int)std::ceil(row_h) };
            bool cap_hov = pt_in_rect(st->mouse_px, st->mouse_py, L->btn_caps_ime_rect);
            bool cap_prs = (st->pressed_btn == WBTN_CAPS_IME) && cap_hov;
            if (cap_hov) {
                fill_rounded_rect(g, ix, cur_y, iw, row_h, 7.0f * sc, Color(24, 255, 255, 255));
            }
            draw_text_left(g, zh ? L"CapsLock 切换 macOS 输入法" : L"CapsLock -> macOS IME",
                f_body, ix + 4.0f * sc, cur_y, iw - sw_w - 14.0f * sc, row_h, Color(235, 242, 245, 250));
            draw_ios_switch(g, ix + iw - sw_w - 2.0f * sc, cur_y + (row_h - sw_h) * 0.5f, sw_w, sw_h, st->caps_to_ime, cap_hov, cap_prs, sc);
            cur_y += row_h + gap;

            Pen div_p(Color(38, 255, 255, 255), 1.0f);
            g.DrawLine(&div_p, ix, cur_y, ix + iw, cur_y);
            cur_y += 1.0f + gap;

            REAL sg = 7.0f * sc;
            REAL w_cad = 98.0f * sc;
            REAL w_sup = 68.0f * sc;
            REAL w_dis = iw - w_cad - w_sup - sg * 2.0f;
            L->btn_cad_rect   = { px + (int)(ix - bx), py + (int)(cur_y - by), (int)std::ceil(w_cad), (int)std::ceil(btn_h) };
            L->btn_super_rect = { px + (int)(ix + w_cad + sg - bx), py + (int)(cur_y - by), (int)std::ceil(w_sup), (int)std::ceil(btn_h) };
            L->btn_disc_rect  = { px + (int)(ix + w_cad + w_sup + sg * 2.0f - bx), py + (int)(cur_y - by), (int)std::ceil(w_dis), (int)std::ceil(btn_h) };

            draw_button_gdip(g, ix, cur_y, w_cad, btn_h, L"Ctrl+Alt+Del", f_btn, false, false,
                pt_in_rect(st->mouse_px, st->mouse_py, L->btn_cad_rect),
                st->pressed_btn == WBTN_CAD && pt_in_rect(st->mouse_px, st->mouse_py, L->btn_cad_rect), sc);
            draw_button_gdip(g, ix + w_cad + sg, cur_y, w_sup, btn_h, zh ? L"Win 键" : L"Super", f_btn, false, false,
                pt_in_rect(st->mouse_px, st->mouse_py, L->btn_super_rect),
                st->pressed_btn == WBTN_SUPER && pt_in_rect(st->mouse_px, st->mouse_py, L->btn_super_rect), sc);
            draw_button_gdip(g, ix + w_cad + w_sup + sg * 2.0f, cur_y, w_dis, btn_h, zh ? L"断开" : L"Disconnect", f_btn, false, true,
                pt_in_rect(st->mouse_px, st->mouse_py, L->btn_disc_rect),
                st->pressed_btn == WBTN_DISC && pt_in_rect(st->mouse_px, st->mouse_py, L->btn_disc_rect), sc);
            cur_y += btn_h;

            if (toast_h > 0.0f) {
                WBuf w_toast = utf8_to_wbuf(st->toast_text);
                draw_text_center(g, w_toast.s, f_cap, ix, cur_y + 4.0f * sc, iw, toast_h - 4.0f * sc, accent);
            }

            upload_bitmap_to_widget(renderer, bmp, &g_tex_panel);
        } else {
            g_draw_panel = {0, 0, 0, 0};
        }

        delete f_pill;
        delete f_pill_m;
        delete f_title;
        delete f_body;
        delete f_btn;
        delete f_cap;
        delete f_val;
        g_last_layout = *L;
        g_has_cached = true;
    } else {
        *L = g_last_layout;
    }

    if (g_tex_pill.tex && g_draw_pill.w > 0) {
        SDL_RenderCopy(renderer, g_tex_pill.tex, nullptr, &g_draw_pill);
    }
    if (g_tex_orb.tex && g_draw_orb.w > 0) {
        SDL_RenderCopy(renderer, g_tex_orb.tex, nullptr, &g_draw_orb);
    }
    if (st->menu_open && g_tex_panel.tex && g_draw_panel.w > 0) {
        SDL_RenderCopy(renderer, g_tex_panel.tex, nullptr, &g_draw_panel);
    }
}

#endif /* _WIN32 */
