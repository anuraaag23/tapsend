#ifndef RUNNER_BLE_MESH_WINRT_H_
#define RUNNER_BLE_MESH_WINRT_H_

#include <windows.h>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <flutter/method_channel.h>

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

// Window message used to marshal WinRT BLE callbacks safely onto Flutter's UI thread.
inline constexpr UINT kBleMeshEventWindowMessage = WM_APP + 142;

class BleMeshWinrt {
 public:
  BleMeshWinrt(HWND hwnd, flutter::BinaryMessenger* messenger);
  ~BleMeshWinrt();

  BleMeshWinrt(const BleMeshWinrt&) = delete;
  BleMeshWinrt& operator=(const BleMeshWinrt&) = delete;

  // Drains queued UI-thread callbacks when kBleMeshEventWindowMessage arrives.
  void ProcessPendingEvents();

  void Shutdown();

 private:
  struct Impl;
  std::shared_ptr<Impl> impl_;
};

#endif  // RUNNER_BLE_MESH_WINRT_H_
