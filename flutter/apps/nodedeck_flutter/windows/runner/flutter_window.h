#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <shellapi.h>

#include <memory>
#include <string>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project,
                         bool start_silent = false,
                         std::string initial_deep_link = "",
                         bool force_show = false);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  static constexpr UINT kTrayCallbackMessage = WM_APP + 1;
  static constexpr UINT kTrayIconId = 1;
  static constexpr UINT kTrayMenuShowId = 1001;
  static constexpr UINT kTrayMenuQuitId = 1002;
  static constexpr ULONG_PTR kDeepLinkCopyDataTag = 0x4E44444C;

  void AddTrayIcon();
  void RemoveTrayIcon();
  void RestoreFromTray();
  void ShowTrayContextMenu();
  void RegisterDeepLinkChannel();
  void DeliverDeepLink(const std::string& uri);
  void LoadSettingsHints();

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      deeplink_channel_;

  bool start_silent_ = false;
  bool force_show_ = false;
  bool deeplink_ready_ = false;
  bool lang_zh_ = true;
  std::string pending_deep_link_;

  // Native Win32 system tray state for close-to-tray background keepalive.
  NOTIFYICONDATAW tray_icon_data_{};
  bool tray_icon_added_ = false;
  bool quit_requested_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
