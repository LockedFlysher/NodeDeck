#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <cstdlib>
#include <fstream>
#include <optional>
#include <sstream>
#include <string>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "stream_texture_plugin.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool start_silent,
                             std::string initial_deep_link,
                             bool force_show)
    : project_(project),
      start_silent_(start_silent),
      force_show_(force_show),
      pending_deep_link_(std::move(initial_deep_link)) {
  LoadSettingsHints();
}

FlutterWindow::~FlutterWindow() {}

void FlutterWindow::LoadSettingsHints() {
  wchar_t appdata[MAX_PATH]{};
  DWORD len = GetEnvironmentVariableW(L"APPDATA", appdata, MAX_PATH);
  if (len == 0 || len >= MAX_PATH) return;
  std::wstring path = std::wstring(appdata) + L"\\NodeDeck\\settings.json";
  std::ifstream ifs(path);
  if (!ifs.is_open()) return;
  std::ostringstream oss;
  oss << ifs.rdbuf();
  const std::string content = oss.str();
  if (content.find("\"language\":\"en\"") != std::string::npos ||
      content.find("\"language\": \"en\"") != std::string::npos) {
    lang_zh_ = false;
  }
  if (!force_show_ && pending_deep_link_.empty() &&
      (content.find("\"silent_start\":true") != std::string::npos ||
       content.find("\"silent_start\": true") != std::string::npos)) {
    start_silent_ = true;
  }
}

void FlutterWindow::RegisterDeepLinkChannel() {
  if (!flutter_controller_ || !flutter_controller_->engine()) return;
  deeplink_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.nodedeck.app/deeplink",
          &flutter::StandardMethodCodec::GetInstance());
  deeplink_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "getInitialDeepLink") {
          deeplink_ready_ = true;
          if (!pending_deep_link_.empty()) {
            std::string link = std::move(pending_deep_link_);
            pending_deep_link_.clear();
            result->Success(flutter::EncodableValue(link));
          } else {
            result->Success(flutter::EncodableValue());
          }
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::DeliverDeepLink(const std::string& uri) {
  if (uri.empty()) return;
  if (deeplink_ready_ && deeplink_channel_) {
    deeplink_channel_->InvokeMethod(
        "onDeepLink",
        std::make_unique<flutter::EncodableValue>(uri));
  } else {
    pending_deep_link_ = uri;
  }
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  if (auto* registrar =
          flutter::PluginRegistrarManager::GetInstance()
              ->GetRegistrar<flutter::PluginRegistrarWindows>(
                  flutter_controller_->engine()->GetRegistrarForPlugin(
                      "StreamTexturePlugin"))) {
    StreamTexturePlugin::RegisterWithRegistrar(registrar);
  }
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  RegisterDeepLinkChannel();
  AddTrayIcon();

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    if (!start_silent_ || !tray_icon_added_) {
      this->Show();
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  RemoveTrayIcon();

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::AddTrayIcon() {
  HWND hwnd = GetHandle();
  if (!hwnd || tray_icon_added_) {
    return;
  }

  tray_icon_data_ = {};
  tray_icon_data_.cbSize = sizeof(NOTIFYICONDATAW);
  tray_icon_data_.hWnd = hwnd;
  tray_icon_data_.uID = kTrayIconId;
  tray_icon_data_.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  tray_icon_data_.uCallbackMessage = kTrayCallbackMessage;

  HINSTANCE instance = GetModuleHandleW(nullptr);
  HICON hicon = static_cast<HICON>(LoadImageW(
      instance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
      GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON),
      LR_DEFAULTCOLOR | LR_SHARED));
  if (!hicon) {
    hicon = LoadIconW(instance, MAKEINTRESOURCEW(IDI_APP_ICON));
  }
  tray_icon_data_.hIcon = hicon;

  constexpr int kTipCapacity =
      static_cast<int>(sizeof(tray_icon_data_.szTip) /
                       sizeof(tray_icon_data_.szTip[0]));
  lstrcpynW(tray_icon_data_.szTip, L"NodeDeck", kTipCapacity);

  if (Shell_NotifyIconW(NIM_ADD, &tray_icon_data_)) {
    tray_icon_added_ = true;
  }
}

void FlutterWindow::RemoveTrayIcon() {
  if (!tray_icon_added_) {
    return;
  }
  Shell_NotifyIconW(NIM_DELETE, &tray_icon_data_);
  tray_icon_added_ = false;
}

void FlutterWindow::RestoreFromTray() {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }
  ShowWindow(hwnd, SW_SHOW);
  ShowWindow(hwnd, SW_RESTORE);
  SetForegroundWindow(hwnd);
}

void FlutterWindow::ShowTrayContextMenu() {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return;
  }

  HMENU menu = CreatePopupMenu();
  if (!menu) {
    return;
  }

  AppendMenuW(menu, MF_STRING, kTrayMenuShowId,
              lang_zh_ ? L"显示 NodeDeck" : L"Show NodeDeck");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kTrayMenuQuitId,
              lang_zh_ ? L"退出 NodeDeck" : L"Quit NodeDeck");

  POINT cursor_pos{};
  GetCursorPos(&cursor_pos);
  SetForegroundWindow(hwnd);

  UINT selected = TrackPopupMenu(
      menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY,
      cursor_pos.x, cursor_pos.y, 0, hwnd, nullptr);
  PostMessageW(hwnd, WM_NULL, 0, 0);
  DestroyMenu(menu);

  if (selected == kTrayMenuShowId) {
    RestoreFromTray();
  } else if (selected == kTrayMenuQuitId) {
    quit_requested_ = true;
    RemoveTrayIcon();
    // Post WM_CLOSE (instead of raw DestroyWindow) so Flutter invokes
    // didRequestAppExit() and cleanly shuts down the owned nodedeck-engine.
    PostMessageW(hwnd, WM_CLOSE, 0, 0);
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_COPYDATA && lparam != 0) {
    const auto* cds = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (cds->dwData == kDeepLinkCopyDataTag && cds->lpData != nullptr &&
        cds->cbData > 0 && cds->cbData < 4096) {
      std::string uri(static_cast<const char*>(cds->lpData), cds->cbData);
      DeliverDeepLink(uri);
      RestoreFromTray();
      return TRUE;
    }
  }

  // Intercept window close before Flutter's lifecycle handler so clicking the
  // titlebar close button hides to the system tray and keeps nodedeck-engine
  // alive in the background.
  if (message == WM_CLOSE && !quit_requested_ && tray_icon_added_) {
    ShowWindow(hwnd, SW_HIDE);
    return 0;
  }

  if (message == kTrayCallbackMessage) {
    switch (LOWORD(lparam)) {
      case WM_LBUTTONUP:
      case WM_LBUTTONDBLCLK:
        RestoreFromTray();
        return 0;
      case WM_RBUTTONUP:
      case WM_CONTEXTMENU:
        ShowTrayContextMenu();
        return 0;
    }
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_CLOSE:
      RemoveTrayIcon();
      break;
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
