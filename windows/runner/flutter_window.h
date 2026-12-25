#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "ble_mesh_winrt.h"
#include "win32_window.h"
#include "win_audio_stream.h"
#include "win_camera_stream.h"
#include "win_desktop_bridge.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project,
                         const std::wstring& initial_command_line = L"");
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Native C++/WinRT dual-role BLE GATT Mesh host for Windows 10/11.
  std::unique_ptr<BleMeshWinrt> ble_mesh_;

  // Native full-duplex WinMM + UDP voice engine for PC calls.
  std::unique_ptr<WinAudioStream> win_audio_;

  // Native Media Foundation + WIC streaming camera for smooth 480p/720p/1080p video calls.
  std::unique_ptr<WinCameraStream> win_camera_;

  // Native Win32/WinRT desktop toast, focus check, and click-to-open bridge.
  std::wstring initial_command_line_;
  std::unique_ptr<WinDesktopBridge> win_desktop_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
