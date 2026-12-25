#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shobjidl.h>
#include <windows.h>

#include "flutter_window.h"
#include "tray_ipc.h"
#include "utils.h"
#include "win_desktop_bridge.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Ensure Windows binds this process and its toast notifications to "Tap Send".
  ::SetCurrentProcessExplicitAppUserModelID(L"com.tapsend.app");

  const std::wstring raw_cmd_line = command_line ? std::wstring(command_line) : L"";
  const bool start_minimized = WinDesktopBridge::HasStartMinimizedArg(raw_cmd_line);
  const bool is_tray_handoff =
      raw_cmd_line.find(kTapSendTrayHandoffArg) != std::wstring::npos;

  // Prevent multiple simultaneous instances of Tap Send
  HANDLE hMutex = ::CreateMutexW(nullptr, TRUE, kTapSendGuiMutex);
  if (::GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND existingHwnd = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"Tap Send");
    if (existingHwnd) {
      if (!raw_cmd_line.empty() &&
          raw_cmd_line.find(L"tapsend://") != std::wstring::npos) {
        COPYDATASTRUCT cds{};
        cds.dwData = kTapSendCopyDataMagic;
        cds.cbData = static_cast<DWORD>((raw_cmd_line.size() + 1) * sizeof(wchar_t));
        cds.lpData = const_cast<wchar_t*>(raw_cmd_line.c_str());
        ::SendMessageW(existingHwnd, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&cds));
      }
      if (!start_minimized) {
        WinDesktopBridge::RestoreAndFocusWindow(existingHwnd);
      }
    }
    if (hMutex) {
      ::CloseHandle(hMutex);
    }
    return EXIT_SUCCESS;
  }

  // On Windows login autostart (--minimized), launch the lightweight native tray
  // daemon directly and exit without initializing Flutter, Dart, Skia, or GPU.
  if (start_minimized && TrayLaunchDaemon(TrayGetCurrentExeDir(), ::GetCurrentProcessId(), false, true)) {
    if (hMutex) {
      ::CloseHandle(hMutex);
    }
    return EXIT_SUCCESS;
  }

  // Wait for the lightweight tray daemon to release ports 45455/45456 cleanly
  // before binding LocalServer and NetworkService (skipped during relay handoff
  // because the daemon already released the listening sockets first).
  if (!is_tray_handoff) {
    TrayStopDaemonAndWait(2500);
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

  // Disable Impeller (OpenGLESSDF) on Windows to avoid Flutter 3.47 high VRAM/PM
  // usage, 144Hz GPU thrashing, and UI stalls; prefer integrated GPU on Optimus
  // laptops (automatically falls back to discrete GPU when no iGPU exists).
  project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);
  project.set_gpu_preference(flutter::GpuPreference::LowPowerPreference);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, raw_cmd_line);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"Tap Send", origin, size)) {
    ::CoUninitialize();
    if (hMutex) ::CloseHandle(hMutex);
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (hMutex) ::CloseHandle(hMutex);
  return EXIT_SUCCESS;
}
