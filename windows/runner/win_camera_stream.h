#ifndef RUNNER_WIN_CAMERA_STREAM_H_
#define RUNNER_WIN_CAMERA_STREAM_H_

#include <windows.h>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <flutter/method_channel.h>

#include <memory>

// Window message used to marshal Media Foundation camera frames onto Flutter's UI thread.
inline constexpr UINT kWinCameraEventWindowMessage = WM_APP + 145;

class WinCameraStream {
 public:
  WinCameraStream(HWND hwnd, flutter::BinaryMessenger* messenger);
  ~WinCameraStream();

  WinCameraStream(const WinCameraStream&) = delete;
  WinCameraStream& operator=(const WinCameraStream&) = delete;

  // Drains queued UI-thread callbacks when kWinCameraEventWindowMessage arrives.
  void ProcessPendingEvents();

  void Shutdown();

 private:
  struct Impl;
  std::shared_ptr<Impl> impl_;
};

#endif  // RUNNER_WIN_CAMERA_STREAM_H_
