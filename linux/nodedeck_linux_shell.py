#!/usr/bin/env python3
"""NodeDeck Linux Desktop Shell (Native GTK3 + WebKit2 hosting the unified 1:1 macOS/Windows UI)."""

import atexit
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

APP_DIR = Path(__file__).resolve().parent
CONF_DIR = Path.home() / ".config" / "nodedeck"


def resolve_backend_bin() -> Path:
    candidates = [
        APP_DIR / "nodedeck-desktop",
        Path("/opt/nodedeck/nodedeck-desktop"),
        APP_DIR.parent / "crates" / "nodedeck-win" / "target" / "release" / "NodeDeck",
    ]
    for cand in candidates:
        if cand.is_file() and os.access(cand, os.X_OK):
            return cand
    raise FileNotFoundError(
        "NodeDeck desktop backend binary not found (expected /opt/nodedeck/nodedeck-desktop)."
    )


def start_backend() -> tuple[subprocess.Popen, str]:
    backend = resolve_backend_bin()
    CONF_DIR.mkdir(parents=True, exist_ok=True)
    log_path = CONF_DIR / "desktop-backend.log"
    log_fh = open(log_path, "w", encoding="utf-8", errors="replace")
    proc = subprocess.Popen(
        [str(backend)],
        stdout=subprocess.PIPE,
        stderr=log_fh,
        text=True,
        bufsize=1,
    )

    def _cleanup():
        if proc.poll() is None:
            try:
                proc.terminate()
                proc.wait(timeout=3)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
        try:
            log_fh.close()
        except Exception:
            pass

    atexit.register(_cleanup)
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            signal.signal(sig, lambda _s, _f: (_cleanup(), sys.exit(0)))
        except Exception:
            pass

    url = None
    deadline = time.time() + 12.0
    assert proc.stdout is not None
    while time.time() < deadline:
        line = proc.stdout.readline()
        if not line:
            if proc.poll() is not None:
                break
            time.sleep(0.05)
            continue
        line = line.strip()
        if line.startswith("NODEDECK_URL="):
            url = line.split("=", 1)[1].strip()
            break
    if not url:
        _cleanup()
        err_out = ""
        try:
            err_out = log_path.read_text(encoding="utf-8", errors="ignore").strip()[-500:]
        except Exception:
            pass
        raise RuntimeError(f"Failed to start NodeDeck UI server. {err_out}")

    # Continuously drain backend stdout so the pipe buffer can never fill and deadlock
    def _drain_stdout():
        try:
            assert proc.stdout is not None
            for extra in proc.stdout:
                try:
                    log_fh.write(extra)
                    log_fh.flush()
                except Exception:
                    break
        except Exception:
            pass

    threading.Thread(target=_drain_stdout, daemon=True).start()
    return proc, url


def run_browser_fallback(proc: subprocess.Popen, url: str) -> int:
    profile = CONF_DIR / "web-app"
    profile.mkdir(parents=True, exist_ok=True)
    for browser in ("chromium", "chromium-browser", "google-chrome", "microsoft-edge", "brave-browser"):
        if shutil.which(browser):
            child = subprocess.Popen([
                browser,
                f"--app={url}",
                f"--user-data-dir={profile}",
                "--window-size=1240,800",
            ])
            child.wait()
            return 0
    if shutil.which("xdg-open"):
        subprocess.Popen(["xdg-open", url])
        try:
            proc.wait()
        except KeyboardInterrupt:
            pass
        return 0
    print(f"NodeDeck UI available at: {url}", file=sys.stderr)
    try:
        proc.wait()
    except KeyboardInterrupt:
        pass
    return 0


def run_webkit_window(proc: subprocess.Popen, url: str) -> int:
    import gi

    gi.require_version("Gdk", "3.0")
    gi.require_version("Gtk", "3.0")
    webkit_loaded = False
    for ver in ("4.1", "4.0"):
        try:
            gi.require_version("WebKit2", ver)
            webkit_loaded = True
            break
        except ValueError:
            continue

    if not webkit_loaded:
        return run_browser_fallback(proc, url)

    from gi.repository import Gdk, GLib, Gtk, WebKit2

    GLib.set_prgname("nodedeck")
    GLib.set_application_name("NodeDeck")

    # Enforce dark window chrome to match macOS/Windows warm neutral charcoal (#1E1E1E)
    settings = Gtk.Settings.get_default()
    if settings is not None:
        settings.set_property("gtk-application-prefer-dark-theme", True)

    css_provider = Gtk.CssProvider()
    css_provider.load_from_data(b"window { background-color: #1e1e1e; }")
    screen = Gdk.Screen.get_default()
    if screen is not None:
        Gtk.StyleContext.add_provider_for_screen(
            screen, css_provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        )

    win = Gtk.Window(title="NodeDeck")
    win.set_default_size(1240, 800)
    win.set_size_request(960, 640)
    win.set_position(Gtk.WindowPosition.CENTER)

    for icon_cand in (
        APP_DIR / "nodedeck.png",
        Path("/opt/nodedeck/nodedeck.png"),
        Path("/usr/share/icons/hicolor/256x256/apps/nodedeck.png"),
    ):
        if icon_cand.is_file():
            try:
                win.set_icon_from_file(str(icon_cand))
                break
            except Exception:
                pass

    wk_settings = WebKit2.Settings()
    wk_settings.set_enable_javascript(True)
    wk_settings.set_enable_smooth_scrolling(True)
    wk_settings.set_enable_developer_extras(os.environ.get("NODEDECK_DEVTOOLS") == "1")
    if os.environ.get("NODEDECK_DEBUG") == "1":
        wk_settings.set_enable_write_console_messages_to_stdout(True)

    webview = WebKit2.WebView.new_with_settings(wk_settings)
    bg = Gdk.RGBA()
    bg.parse("#1e1e1e")
    webview.set_background_color(bg)

    # Keep native copy/paste inside text inputs, suppress noisy browser context menu elsewhere
    def _on_context_menu(_wv, _menu, _event, hit_test):
        if os.environ.get("NODEDECK_DEVTOOLS") == "1":
            return False
        if hit_test.context_is_editable() or hit_test.context_is_selection():
            return False
        return True

    webview.connect("context-menu", _on_context_menu)

    # Support external links cleanly via xdg-open
    def _on_decide_policy(_wv, decision, decision_type):
        if decision_type in (
            WebKit2.PolicyDecisionType.NAVIGATION_ACTION,
            WebKit2.PolicyDecisionType.NEW_WINDOW_ACTION,
        ):
            nav = decision.get_navigation_action()
            req = nav.get_request() if nav else None
            uri = req.get_uri() if req else ""
            if uri and not uri.startswith("http://127.0.0.1:") and not uri.startswith("about:"):
                if shutil.which("xdg-open"):
                    subprocess.Popen(["xdg-open", uri])
                decision.ignore()
                return True
        return False

    webview.connect("decide-policy", _on_decide_policy)

    # Native GTK file chooser for SFTP uploads
    def _on_file_chooser(_wv, request):
        dlg = Gtk.FileChooserDialog(
            title="Select File to Upload",
            parent=win,
            action=Gtk.FileChooserAction.OPEN,
        )
        dlg.add_buttons(
            Gtk.STOCK_CANCEL, Gtk.ResponseType.CANCEL,
            Gtk.STOCK_OPEN, Gtk.ResponseType.ACCEPT,
        )
        resp = dlg.run()
        if resp == Gtk.ResponseType.ACCEPT:
            path = dlg.get_filename()
            if path:
                request.select_files([path])
            else:
                request.cancel()
        else:
            request.cancel()
        dlg.destroy()
        return True

    webview.connect("run-file-chooser", _on_file_chooser)

    win.add(webview)

    # Optional screenshot capture hook for visual verification
    shot_path = os.environ.get("NODEDECK_SCREENSHOT", "").strip()
    if shot_path:
        def _capture_snapshot():
            try:
                gdk_win = win.get_window()
                if gdk_win is not None:
                    w = gdk_win.get_width()
                    h = gdk_win.get_height()
                    pb = Gdk.pixbuf_get_from_window(gdk_win, 0, 0, w, h)
                    if pb is not None:
                        pb.savev(shot_path, "png", [], [])
            except Exception as exc:
                print(f"Screenshot error: {exc}", file=sys.stderr)
            Gtk.main_quit()
            return False

        def _on_load_changed(_wv, load_event):
            if load_event == WebKit2.LoadEvent.FINISHED:
                GLib.timeout_add(3200, _capture_snapshot)

        webview.connect("load-changed", _on_load_changed)

    def _on_destroy(_w):
        Gtk.main_quit()

    win.connect("destroy", _on_destroy)
    win.show_all()
    webview.load_uri(url)
    Gtk.main()
    return 0


def main() -> int:
    proc, url = start_backend()
    try:
        return run_webkit_window(proc, url)
    finally:
        if proc.poll() is None:
            try:
                proc.terminate()
                proc.wait(timeout=3)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass


if __name__ == "__main__":
    sys.exit(main())
