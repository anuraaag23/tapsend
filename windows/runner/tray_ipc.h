#ifndef RUNNER_TRAY_IPC_H_
#define RUNNER_TRAY_IPC_H_

#include <windows.h>

#include <string>

inline constexpr wchar_t kTapSendTrayDaemonExe[] = L"tapsend_tray.exe";
inline constexpr wchar_t kTapSendGuiExe[] = L"Tap Send.exe";
inline constexpr wchar_t kTapSendGuiMutex[] =
    L"Local\\TapSend_SingleInstance_Mutex_com.tapsend.app";
inline constexpr wchar_t kTapSendTrayMutex[] =
    L"Local\\TapSend_TrayDaemon_Mutex_com.tapsend.app";
inline constexpr wchar_t kTapSendTrayStopEvent[] =
    L"Local\\TapSend_TrayStop_Event_com.tapsend.app";
inline constexpr wchar_t kTapSendTrayWindowClass[] = L"TapSend_TrayDaemon_Wnd";
inline constexpr wchar_t kTapSendTrayHandoffArg[] = L"--tray-handoff";

inline std::wstring TrayGetCurrentExeDir() {
  std::wstring buf(MAX_PATH, L'\0');
  DWORD len = ::GetModuleFileNameW(nullptr, buf.data(),
                                   static_cast<DWORD>(buf.size()));
  while (len == buf.size() && buf.size() < 4096) {
    buf.resize(buf.size() * 2);
    len = ::GetModuleFileNameW(nullptr, buf.data(),
                               static_cast<DWORD>(buf.size()));
  }
  buf.resize(len);
  const size_t sep = buf.find_last_of(L"\\/");
  if (sep == std::wstring::npos) return {};
  return buf.substr(0, sep);
}

inline bool TrayLaunchDaemon(const std::wstring& exe_dir, DWORD wait_pid,
                             bool show_hint, bool from_login) {
  if (exe_dir.empty()) return false;
  const std::wstring exe_path = exe_dir + L"\\" + kTapSendTrayDaemonExe;
  if (::GetFileAttributesW(exe_path.c_str()) == INVALID_FILE_ATTRIBUTES) {
    return false;
  }

  std::wstring cmd = L"\"" + exe_path + L"\"";
  if (wait_pid != 0) {
    cmd += L" --wait-pid " + std::to_wstring(wait_pid);
  }
  if (show_hint) {
    cmd += L" --show-hint";
  }
  if (from_login) {
    cmd += L" --from-login";
  }

  STARTUPINFOW si{};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi{};
  const DWORD flags = CREATE_NO_WINDOW | DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP;
  if (!::CreateProcessW(exe_path.c_str(), cmd.data(), nullptr, nullptr, FALSE,
                        flags, nullptr, exe_dir.c_str(), &si, &pi)) {
    return false;
  }
  ::CloseHandle(pi.hThread);
  ::CloseHandle(pi.hProcess);
  return true;
}

inline void TrayStopDaemonAndWait(DWORD timeout_ms = 2500) {
  HANDLE hStop = ::OpenEventW(EVENT_MODIFY_STATE, FALSE, kTapSendTrayStopEvent);
  if (hStop != nullptr) {
    ::SetEvent(hStop);
    ::CloseHandle(hStop);
  } else {
    // Check if the daemon mutex is held at all before sleeping.
    HANDLE hProbe = ::OpenMutexW(SYNCHRONIZE, FALSE, kTapSendTrayMutex);
    if (hProbe == nullptr) {
      return;
    }
    ::CloseHandle(hProbe);
  }

  const ULONGLONG deadline = ::GetTickCount64() + timeout_ms;
  while (::GetTickCount64() < deadline) {
    HANDLE hMutex = ::OpenMutexW(SYNCHRONIZE, FALSE, kTapSendTrayMutex);
    if (hMutex == nullptr) {
      return;
    }
    const DWORD wait_rc = ::WaitForSingleObject(hMutex, 50);
    if (wait_rc == WAIT_OBJECT_0 || wait_rc == WAIT_ABANDONED) {
      ::ReleaseMutex(hMutex);
      ::CloseHandle(hMutex);
      return;
    }
    ::CloseHandle(hMutex);
    ::Sleep(25);
  }
}

#endif  // RUNNER_TRAY_IPC_H_
