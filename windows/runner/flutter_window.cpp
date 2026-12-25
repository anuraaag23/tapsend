#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             const std::wstring& initial_command_line)
    : project_(project), initial_command_line_(initial_command_line) {}

FlutterWindow::~FlutterWindow() {}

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
  ble_mesh_ = std::make_unique<BleMeshWinrt>(
      GetHandle(), flutter_controller_->engine()->messenger());
  win_audio_ =
      std::make_unique<WinAudioStream>(flutter_controller_->engine()->messenger());
  win_camera_ = std::make_unique<WinCameraStream>(
      GetHandle(), flutter_controller_->engine()->messenger());
  win_desktop_ = std::make_unique<WinDesktopBridge>(
      GetHandle(), flutter_controller_->engine()->messenger(),
      initial_command_line_);
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  const bool start_minimized =
      WinDesktopBridge::HasStartMinimizedArg(initial_command_line_);
  if (start_minimized && win_desktop_) {
    // Hide immediately so a later first-frame callback can never re-hide the
    // window after the user clicks the tray icon or Desktop shortcut.
    win_desktop_->StartHiddenInTray();
  } else {
    flutter_controller_->engine()->SetNextFrameCallback([this]() {
      this->Show();
      if (win_desktop_) {
        win_desktop_->NotifyVisibilityChanged(true, true);
        win_desktop_->NotifyFocusChanged(win_desktop_->IsWindowFocused(), true);
      }
    });
  }

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (win_desktop_) {
    win_desktop_->Shutdown();
    win_desktop_ = nullptr;
  }
  if (win_camera_) {
    win_camera_->Shutdown();
    win_camera_ = nullptr;
  }
  if (win_audio_) {
    win_audio_->Shutdown();
    win_audio_ = nullptr;
  }
  if (ble_mesh_) {
    ble_mesh_->Shutdown();
    ble_mesh_ = nullptr;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  if (win_desktop_ && win_desktop_->HandleTaskbarCreated(message)) {
    return 0;
  }

  switch (message) {
    case kBleMeshEventWindowMessage:
      if (ble_mesh_) {
        ble_mesh_->ProcessPendingEvents();
      }
      return 0;
    case kWinCameraEventWindowMessage:
      if (win_camera_) {
        win_camera_->ProcessPendingEvents();
      }
      return 0;
    case kWinDesktopEventWindowMessage:
      if (win_desktop_) {
        win_desktop_->ProcessPendingEvents();
      }
      return 0;
    case kWinDesktopTrayWindowMessage:
      if (win_desktop_ && win_desktop_->HandleTrayMessage(wparam, lparam)) {
        return 0;
      }
      break;
    case WM_CLOSE:
      if (win_desktop_ && !win_desktop_->ShouldAllowQuit()) {
        if (!win_desktop_->HandoffToTrayDaemonAndQuit()) {
          return 0;
        }
      }
      break;
    case WM_QUERYENDSESSION:
      if (win_desktop_) {
        win_desktop_->AllowQuit();
      }
      return TRUE;
    case WM_SHOWWINDOW:
      if (win_desktop_) {
        const bool now_visible = (wparam == TRUE) && !::IsIconic(hwnd);
        win_desktop_->NotifyVisibilityChanged(now_visible);
      }
      break;
    case WM_ACTIVATE:
      if (win_desktop_) {
        const bool is_active = (LOWORD(wparam) != WA_INACTIVE) &&
                               ::IsWindowVisible(hwnd) && !::IsIconic(hwnd);
        if (is_active) {
          win_desktop_->NotifyVisibilityChanged(true);
        }
        win_desktop_->NotifyFocusChanged(is_active);
      }
      break;
    case WM_SIZE:
      if (win_desktop_) {
        if (wparam == SIZE_MINIMIZED) {
          win_desktop_->NotifyVisibilityChanged(false);
        } else if (wparam == SIZE_RESTORED || wparam == SIZE_MAXIMIZED) {
          if (::IsWindowVisible(hwnd)) {
            win_desktop_->NotifyVisibilityChanged(true);
          }
        }
      }
      break;
    case WM_COPYDATA:
      if (win_desktop_ &&
          win_desktop_->HandleCopyData(reinterpret_cast<const COPYDATASTRUCT*>(lparam))) {
        return TRUE;
      }
      break;
    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
