#ifndef RUNNER_WIN_DESKTOP_BRIDGE_H_
#define RUNNER_WIN_DESKTOP_BRIDGE_H_

#include <windows.h>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>
#include <string>

// Window message used to marshal WinRT toast activations safely onto Flutter's UI thread.
inline constexpr UINT kWinDesktopEventWindowMessage = WM_APP + 143;

// Window message delivered by Shell_NotifyIconW for the Tap Send system tray icon.
inline constexpr UINT kWinDesktopTrayWindowMessage = WM_APP + 144;

// WM_COPYDATA identifier for forwarding tapsend:// toast click URIs between instances.
inline constexpr ULONG_PTR kTapSendCopyDataMagic = 0x54534E44;  // "TSND"

class WinDesktopBridge {
 public:
  WinDesktopBridge(HWND hwnd, flutter::BinaryMessenger* messenger,
                   const std::wstring& initial_command_line);
  ~WinDesktopBridge();

  WinDesktopBridge(const WinDesktopBridge&) = delete;
  WinDesktopBridge& operator=(const WinDesktopBridge&) = delete;

  // Brings the main Tap Send window to the foreground, restoring if hidden/minimized.
  void BringToFront();

  // Hides the window to the Windows system tray without stopping background listeners.
  void HideToTray();

  // Spawns the lightweight native tray daemon and prepares this GUI process to exit.
  // Returns true if handoff succeeded (caller should let WM_CLOSE destroy & quit).
  bool HandoffToTrayDaemonAndQuit();

  // Starts silently hidden in the system tray when launched with --minimized on login.
  void StartHiddenInTray();

  // True only when the user explicitly selected Quit or Windows is shutting down.
  bool ShouldAllowQuit() const;

  // Marks explicit shutdown so WM_CLOSE proceeds to destroy the window cleanly.
  void AllowQuit();

  // Handles tray icon clicks & context menu commands.
  bool HandleTrayMessage(WPARAM wparam, LPARAM lparam);

  // Handles Explorer restart broadcast so the tray icon is automatically restored.
  bool HandleTaskbarCreated(UINT message);

  // Notifies Dart when window visibility/background state changes (minimize/hide/show).
  void NotifyVisibilityChanged(bool visible, bool force = false);

  // Notifies Dart when window foreground focus changes (WM_ACTIVATE).
  void NotifyFocusChanged(bool focused, bool force = false);

  // Returns true only when visible, not minimized, and actively foreground-focused.
  bool IsWindowFocused() const;

  // Handles WM_COPYDATA forwarded from a duplicate instance launched by a toast click.
  bool HandleCopyData(const COPYDATASTRUCT* cds);

  // Drains queued UI-thread toast activation payloads.
  void ProcessPendingEvents();

  void Shutdown();

  // Parses a tapsend://notify?p=<hex> URI from a command line; returns UTF-8 payload.
  static std::string ExtractPayloadFromCommandLine(const std::wstring& cmd_line);

  // Returns true if the command line contains the standalone --minimized flag.
  static bool HasStartMinimizedArg(const std::wstring& cmd_line);

  // Restores and brings an existing Tap Send window to the foreground.
  static void RestoreAndFocusWindow(HWND hwnd);

 private:
  struct Impl;
  std::shared_ptr<Impl> impl_;
};

#endif  // RUNNER_WIN_DESKTOP_BRIDGE_H_
