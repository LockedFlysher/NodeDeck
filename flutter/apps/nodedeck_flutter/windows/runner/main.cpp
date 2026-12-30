#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Single-instance guard: restore an existing tray/background NodeDeck window
  // (and forward any nodedeck:// deep link via WM_COPYDATA) instead of spawning duplicates.
  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();
  std::string initial_deep_link;
  bool start_silent = false;
  bool force_show = false;
  for (const auto& arg : command_line_arguments) {
    if (arg == "--silent" || arg == "--background") {
      start_silent = true;
    } else if (arg == "--show") {
      force_show = true;
    } else if (arg.rfind("nodedeck://", 0) == 0 || arg.rfind("NODEDECK://", 0) == 0) {
      initial_deep_link = arg;
    }
  }
  if (!initial_deep_link.empty() || force_show) {
    start_silent = false;
  }

  HANDLE single_instance_mutex =
      ::CreateMutexW(nullptr, TRUE, L"Local\\NodeDeckFlutterSingleInstance");
  if (single_instance_mutex && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"NodeDeck");
    if (existing) {
      if (!initial_deep_link.empty()) {
        COPYDATASTRUCT cds{};
        cds.dwData = 0x4E44444C;  // "NDDL"
        cds.cbData = static_cast<DWORD>(initial_deep_link.size());
        cds.lpData = const_cast<char*>(initial_deep_link.data());
        ::SendMessageW(existing, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&cds));
      }
      ::ShowWindow(existing, SW_SHOW);
      ::ShowWindow(existing, SW_RESTORE);
      ::SetForegroundWindow(existing);
    }
    ::CloseHandle(single_instance_mutex);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, start_silent, initial_deep_link, force_show);
  Win32Window::Size size(1240, 820);
  RECT work_area{};
  int origin_x = 10;
  int origin_y = 10;
  if (::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0)) {
    const int wa_w = work_area.right - work_area.left;
    const int wa_h = work_area.bottom - work_area.top;
    if (wa_w > static_cast<int>(size.width)) {
      origin_x = work_area.left + (wa_w - static_cast<int>(size.width)) / 2;
    } else {
      origin_x = work_area.left;
    }
    if (wa_h > static_cast<int>(size.height)) {
      origin_y = work_area.top + (wa_h - static_cast<int>(size.height)) / 2;
    } else {
      origin_y = work_area.top;
    }
  }
  Win32Window::Point origin(origin_x, origin_y);
  if (!window.Create(L"NodeDeck", origin, size)) {
    if (single_instance_mutex) {
      ::CloseHandle(single_instance_mutex);
    }
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (single_instance_mutex) {
    ::ReleaseMutex(single_instance_mutex);
    ::CloseHandle(single_instance_mutex);
  }
  return EXIT_SUCCESS;
}
