#include "win_desktop_bridge.h"

#include <flutter/standard_method_codec.h>
#include <shellapi.h>

#include <winrt/Windows.Data.Xml.Dom.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.UI.Notifications.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <deque>
#include <functional>
#include <mutex>
#include <string>

#include "resource.h"
#include "tray_ipc.h"
#include <shlobj.h>

namespace {

using winrt::Windows::Data::Xml::Dom::XmlDocument;
using winrt::Windows::UI::Notifications::ToastNotification;
using winrt::Windows::UI::Notifications::ToastNotificationManager;

constexpr wchar_t kAppUserModelId[] = L"com.tapsend.app";
constexpr wchar_t kToastGroup[] = L"tapsend";
constexpr wchar_t kProtocolPrefix[] = L"tapsend://notify?p=";
constexpr wchar_t kStartupRunKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kStartupValueName[] = L"Tap Send";
constexpr size_t kMaxPayloadBytes = 8192;

constexpr UINT kTrayIconId = 1;
constexpr UINT_PTR kCmdTrayOpen = 41001;
constexpr UINT_PTR kCmdTrayQuit = 41002;

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  int len = MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                                static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) return {};
  std::wstring out(static_cast<size_t>(len), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                      out.data(), len);
  return out;
}

std::wstring EscapeXml(const std::wstring& input) {
  std::wstring out;
  out.reserve(input.size() + 16);
  for (wchar_t ch : input) {
    switch (ch) {
      case L'&':
        out += L"&amp;";
        break;
      case L'<':
        out += L"&lt;";
        break;
      case L'>':
        out += L"&gt;";
        break;
      case L'"':
        out += L"&quot;";
        break;
      case L'\'':
        out += L"&apos;";
        break;
      default:
        if (ch == 0x9 || ch == 0xA || ch == 0xD || ch >= 0x20) {
          out.push_back(ch);
        }
        break;
    }
  }
  return out;
}

std::wstring HexEncodeUtf8(const std::string& raw) {
  static constexpr wchar_t kHex[] = L"0123456789abcdef";
  const size_t n = std::min(raw.size(), kMaxPayloadBytes);
  std::wstring out;
  out.reserve(n * 2);
  for (size_t i = 0; i < n; ++i) {
    unsigned char b = static_cast<unsigned char>(raw[i]);
    out.push_back(kHex[(b >> 4) & 0x0F]);
    out.push_back(kHex[b & 0x0F]);
  }
  return out;
}

int HexNibble(wchar_t ch) {
  if (ch >= L'0' && ch <= L'9') return ch - L'0';
  if (ch >= L'a' && ch <= L'f') return 10 + (ch - L'a');
  if (ch >= L'A' && ch <= L'F') return 10 + (ch - L'A');
  return -1;
}

std::string HexDecodeToUtf8(const std::wstring& hex) {
  if (hex.empty() || (hex.size() % 2) != 0 || hex.size() > kMaxPayloadBytes * 2) {
    return {};
  }
  std::string out;
  out.reserve(hex.size() / 2);
  for (size_t i = 0; i < hex.size(); i += 2) {
    int hi = HexNibble(hex[i]);
    int lo = HexNibble(hex[i + 1]);
    if (hi < 0 || lo < 0) return {};
    out.push_back(static_cast<char>((hi << 4) | lo));
  }
  return out;
}

std::wstring GetCurrentExePath() {
  std::wstring buf(MAX_PATH, L'\0');
  DWORD len = ::GetModuleFileNameW(nullptr, buf.data(),
                                   static_cast<DWORD>(buf.size()));
  while (len == buf.size() && buf.size() < 4096) {
    buf.resize(buf.size() * 2);
    len = ::GetModuleFileNameW(nullptr, buf.data(),
                               static_cast<DWORD>(buf.size()));
  }
  buf.resize(len);
  return buf;
}

std::wstring GetDirectoryOf(const std::wstring& path) {
  size_t pos = path.find_last_of(L"\\/");
  if (pos == std::wstring::npos) return {};
  return path.substr(0, pos);
}

void WriteRegistryString(HKEY root, const wchar_t* subkey,
                         const wchar_t* value_name,
                         const std::wstring& data) {
  HKEY key = nullptr;
  if (::RegCreateKeyExW(root, subkey, 0, nullptr, REG_OPTION_NON_VOLATILE,
                        KEY_SET_VALUE, nullptr, &key, nullptr) == ERROR_SUCCESS) {
    const DWORD bytes =
        static_cast<DWORD>((data.size() + 1) * sizeof(wchar_t));
    ::RegSetValueExW(key, value_name, 0, REG_SZ,
                     reinterpret_cast<const BYTE*>(data.c_str()), bytes);
    ::RegCloseKey(key);
  }
}

void DeleteRegistryValueIfExists(HKEY root, const wchar_t* subkey,
                                 const wchar_t* value_name) {
  HKEY key = nullptr;
  if (::RegOpenKeyExW(root, subkey, 0, KEY_SET_VALUE, &key) == ERROR_SUCCESS) {
    ::RegDeleteValueW(key, value_name);
    ::RegCloseKey(key);
  }
}

std::wstring ToLowerWide(std::wstring s) {
  std::transform(s.begin(), s.end(), s.begin(),
                 [](wchar_t c) { return static_cast<wchar_t>(::towlower(c)); });
  return s;
}

bool IsStartupRunEntryEnabled(const std::wstring& exe_path) {
  if (exe_path.empty()) return false;
  HKEY key = nullptr;
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kStartupRunKey, 0, KEY_QUERY_VALUE,
                      &key) != ERROR_SUCCESS) {
    return false;
  }
  wchar_t buf[1024]{};
  DWORD type = 0;
  DWORD size = sizeof(buf) - sizeof(wchar_t);
  LONG rc = ::RegQueryValueExW(key, kStartupValueName, nullptr, &type,
                               reinterpret_cast<LPBYTE>(buf), &size);
  ::RegCloseKey(key);
  if (rc != ERROR_SUCCESS || (type != REG_SZ && type != REG_EXPAND_SZ)) {
    return false;
  }
  const std::wstring val_lower = ToLowerWide(std::wstring(buf));
  const std::wstring exe_lower = ToLowerWide(exe_path);
  return val_lower.find(exe_lower) != std::wstring::npos;
}

bool SetStartupRunEntry(const std::wstring& exe_path, bool enabled) {
  if (!enabled) {
    HKEY key = nullptr;
    LONG rc = ::RegOpenKeyExW(HKEY_CURRENT_USER, kStartupRunKey, 0,
                              KEY_SET_VALUE, &key);
    if (rc == ERROR_FILE_NOT_FOUND) return true;
    if (rc != ERROR_SUCCESS) return false;
    LONG del_rc = ::RegDeleteValueW(key, kStartupValueName);
    ::RegCloseKey(key);
    return del_rc == ERROR_SUCCESS || del_rc == ERROR_FILE_NOT_FOUND;
  }
  if (exe_path.empty()) return false;
  HKEY key = nullptr;
  if (::RegCreateKeyExW(HKEY_CURRENT_USER, kStartupRunKey, 0, nullptr,
                        REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, nullptr, &key,
                        nullptr) != ERROR_SUCCESS) {
    return false;
  }
  const std::wstring cmd = L"\"" + exe_path + L"\" --minimized";
  const DWORD bytes = static_cast<DWORD>((cmd.size() + 1) * sizeof(wchar_t));
  LONG rc = ::RegSetValueExW(key, kStartupValueName, 0, REG_SZ,
                             reinterpret_cast<const BYTE*>(cmd.c_str()), bytes);
  ::RegCloseKey(key);
  return rc == ERROR_SUCCESS;
}

void RegisterWindowsToastIdentityAndProtocol(const std::wstring& exe_path,
                                             const std::wstring& logo_path) {
  if (exe_path.empty()) return;

  const wchar_t* aumid_key = L"Software\\Classes\\AppUserModelId\\com.tapsend.app";
  WriteRegistryString(HKEY_CURRENT_USER, aumid_key, L"DisplayName", L"Tap Send");
  if (!logo_path.empty() &&
      ::GetFileAttributesW(logo_path.c_str()) != INVALID_FILE_ATTRIBUTES) {
    WriteRegistryString(HKEY_CURRENT_USER, aumid_key, L"IconUri", logo_path);
    WriteRegistryString(HKEY_CURRENT_USER, aumid_key, L"IconBackgroundColor",
                        L"FF0B2B26");
  }
  DeleteRegistryValueIfExists(HKEY_CURRENT_USER, aumid_key, L"CustomActivator");

  const wchar_t* proto_key = L"Software\\Classes\\tapsend";
  WriteRegistryString(HKEY_CURRENT_USER, proto_key, nullptr, L"URL:Tap Send");
  WriteRegistryString(HKEY_CURRENT_USER, proto_key, L"URL Protocol", L"");
  const std::wstring default_icon = L"\"" + exe_path + L"\",0";
  WriteRegistryString(HKEY_CURRENT_USER,
                      L"Software\\Classes\\tapsend\\DefaultIcon", nullptr,
                      default_icon);
  const std::wstring open_cmd = L"\"" + exe_path + L"\" \"%1\"";
  WriteRegistryString(HKEY_CURRENT_USER,
                      L"Software\\Classes\\tapsend\\shell\\open\\command",
                      nullptr, open_cmd);
}

std::wstring BuildFileUri(const std::wstring& path) {
  if (path.empty()) return {};
  std::wstring uri = L"file:///";
  uri.reserve(path.size() + 16);
  for (wchar_t ch : path) {
    if (ch == L'\\') {
      uri.push_back(L'/');
    } else if (ch == L' ') {
      uri += L"%20";
    } else {
      uri.push_back(ch);
    }
  }
  return uri;
}

const std::string* LookupString(const flutter::EncodableMap& map,
                                const char* key) {
  auto it = map.find(flutter::EncodableValue(key));
  if (it == map.end()) return nullptr;
  return std::get_if<std::string>(&it->second);
}

void ShowNativeToastXml(const std::wstring& logo_path,
                        const std::wstring& tag,
                        const std::wstring& title,
                        const std::wstring& body,
                        const std::string& raw_payload,
                        bool is_call,
                        bool silent,
                        std::function<void(const std::string&)> on_activate) {
  const std::wstring launch_uri =
      std::wstring(kProtocolPrefix) + HexEncodeUtf8(raw_payload);
  std::wstring xml = L"<toast launch=\"" + EscapeXml(launch_uri) +
                     L"\" activationType=\"protocol\"";
  if (is_call) {
    xml += L" scenario=\"incomingCall\"";
  }
  xml += L"><visual><binding template=\"ToastGeneric\">";
  if (!logo_path.empty() &&
      ::GetFileAttributesW(logo_path.c_str()) != INVALID_FILE_ATTRIBUTES) {
    xml += L"<image placement=\"appLogoOverride\" hint-crop=\"circle\" src=\"" +
           EscapeXml(BuildFileUri(logo_path)) + L"\"/>";
  }
  xml += L"<text>" + title + L"</text>";
  if (!body.empty()) {
    xml += L"<text>" + body + L"</text>";
  }
  xml += L"</binding></visual>";
  if (silent) {
    xml += L"<audio silent=\"true\"/>";
  } else if (is_call) {
    xml += L"<audio src=\"ms-winsoundevent:Notification.Looping.Call\" loop=\"true\"/>";
  } else {
    xml += L"<audio src=\"ms-winsoundevent:Notification.Default\"/>";
  }
  xml += L"</toast>";

  XmlDocument doc;
  doc.LoadXml(xml);
  ToastNotification toast(doc);
  toast.Tag(tag.substr(0, 64));
  toast.Group(kToastGroup);

  if (on_activate) {
    toast.Activated([cb = std::move(on_activate), raw_payload](
                        ToastNotification const&,
                        winrt::Windows::Foundation::IInspectable const&) {
      cb(raw_payload);
    });
  }

  auto notifier = ToastNotificationManager::CreateToastNotifier(kAppUserModelId);
  notifier.Show(toast);
}

}  // namespace

struct WinDesktopBridge::Impl : public std::enable_shared_from_this<Impl> {
  HWND hwnd = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel;
  std::wstring exe_path;
  std::wstring logo_path;
  std::mutex mutex;
  std::deque<std::string> pending_payloads;
  std::string pending_launch_payload;
  std::atomic<bool> shutting_down{false};
  std::atomic<bool> allow_quit{false};
  bool tray_added = false;
  bool shown_tray_hint = false;
  bool last_visible_notified = true;
  bool last_focused_notified = true;
  UINT taskbar_created_msg = 0;

  void AddOrUpdateTrayIcon() {
    if (!hwnd || shutting_down.load()) return;
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(NOTIFYICONDATAW);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP;
    nid.uCallbackMessage = kWinDesktopTrayWindowMessage;
    nid.hIcon = static_cast<HICON>(
        ::LoadImageW(::GetModuleHandleW(nullptr),
                     MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
                     ::GetSystemMetrics(SM_CXSMICON),
                     ::GetSystemMetrics(SM_CYSMICON), LR_DEFAULTCOLOR));
    if (!nid.hIcon) {
      nid.hIcon = ::LoadIconW(nullptr, IDI_APPLICATION);
    }
    wcscpy_s(nid.szTip, L"Tap Send · Running in background");
    const DWORD action = tray_added ? NIM_MODIFY : NIM_ADD;
    if (::Shell_NotifyIconW(action, &nid)) {
      if (!tray_added) {
        nid.uVersion = NOTIFYICON_VERSION_4;
        ::Shell_NotifyIconW(NIM_SETVERSION, &nid);
      }
      tray_added = true;
    } else if (!tray_added) {
      // Retry without NOTIFYICON_VERSION_4 fallback.
      tray_added = ::Shell_NotifyIconW(NIM_ADD, &nid) != FALSE;
    }
    if (nid.hIcon && nid.hIcon != ::LoadIconW(nullptr, IDI_APPLICATION)) {
      ::DestroyIcon(nid.hIcon);
    }
  }

  void RemoveTrayIcon() {
    if (!tray_added || !hwnd) return;
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(NOTIFYICONDATAW);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconId;
    ::Shell_NotifyIconW(NIM_DELETE, &nid);
    tray_added = false;
  }

  void ShowTrayContextMenu() {
    if (!hwnd) return;
    HMENU menu = ::CreatePopupMenu();
    if (!menu) return;
    ::AppendMenuW(menu, MF_STRING, kCmdTrayOpen, L"Open Tap Send");
    ::SetMenuDefaultItem(menu, static_cast<UINT>(kCmdTrayOpen), FALSE);
    ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    ::AppendMenuW(menu, MF_STRING, kCmdTrayQuit, L"Quit Tap Send");

    POINT pt{};
    ::GetCursorPos(&pt);
    // Required by Win32 so clicking outside dismisses the tray menu cleanly.
    ::SetForegroundWindow(hwnd);
    UINT cmd = ::TrackPopupMenu(
        menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY,
        pt.x, pt.y, 0, hwnd, nullptr);
    ::PostMessageW(hwnd, WM_NULL, 0, 0);
    ::DestroyMenu(menu);

    if (cmd == kCmdTrayOpen) {
      RestoreAndFocusWindow(hwnd);
      last_visible_notified = true;
      if (channel && !shutting_down.load()) {
        channel->InvokeMethod("onWindowVisibilityChanged",
                              std::make_unique<flutter::EncodableValue>(true));
      }
    } else if (cmd == kCmdTrayQuit) {
      allow_quit.store(true);
      ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
    }
  }
};

WinDesktopBridge::WinDesktopBridge(HWND hwnd,
                                   flutter::BinaryMessenger* messenger,
                                   const std::wstring& initial_command_line)
    : impl_(std::make_shared<Impl>()) {
  impl_->hwnd = hwnd;
  impl_->last_visible_notified =
      (hwnd != nullptr && ::IsWindowVisible(hwnd) && !::IsIconic(hwnd));
  impl_->last_focused_notified = IsWindowFocused();
  impl_->taskbar_created_msg = ::RegisterWindowMessageW(L"TaskbarCreated");
  impl_->exe_path = GetCurrentExePath();
  const std::wstring exe_dir = GetDirectoryOf(impl_->exe_path);
  if (!exe_dir.empty()) {
    impl_->logo_path =
        exe_dir + L"\\data\\flutter_assets\\assets\\images\\app_logo.png";
  }

  RegisterWindowsToastIdentityAndProtocol(impl_->exe_path, impl_->logo_path);
  impl_->AddOrUpdateTrayIcon();

  const std::string launch_payload =
      ExtractPayloadFromCommandLine(initial_command_line);
  if (!launch_payload.empty()) {
    impl_->pending_launch_payload = launch_payload;
  }

  impl_->channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "com.tapsend.app/win_desktop",
          &flutter::StandardMethodCodec::GetInstance());

  std::weak_ptr<Impl> weak_impl = impl_;
  impl_->channel->SetMethodCallHandler(
      [this, weak_impl](
          const flutter::MethodCall<flutter::EncodableValue>& call,
          std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
              result) {
        auto impl = weak_impl.lock();
        if (!impl || impl->shutting_down.load()) {
          result->Success(flutter::EncodableValue());
          return;
        }
        const std::string& method = call.method_name();
        if (method == "isWindowFocused") {
          const bool focused = IsWindowFocused();
          // Keep C++ cache aligned with the state just returned to Dart so
          // a subsequent WM_ACTIVATE(true) can never short-circuit.
          impl->last_focused_notified = focused;
          result->Success(flutter::EncodableValue(focused));
          return;
        }
        if (method == "isWindowVisible") {
          const bool vis = impl->hwnd && ::IsWindowVisible(impl->hwnd) &&
                           !::IsIconic(impl->hwnd);
          // Keep C++ cache aligned with the state just returned to Dart so
          // a subsequent ShowWindow/WM_SHOWWINDOW can never short-circuit.
          impl->last_visible_notified = vis;
          result->Success(flutter::EncodableValue(vis));
          return;
        }
        if (method == "isLaunchAtStartupEnabled") {
          result->Success(flutter::EncodableValue(
              IsStartupRunEntryEnabled(impl->exe_path)));
          return;
        }
        if (method == "setLaunchAtStartup") {
          bool enabled = false;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = args->find(flutter::EncodableValue("enabled"));
            if (it != args->end()) {
              if (const auto* b = std::get_if<bool>(&it->second)) {
                enabled = *b;
              }
            }
          }
          const bool ok = SetStartupRunEntry(impl->exe_path, enabled);
          result->Success(flutter::EncodableValue(ok));
          return;
        }
        if (method == "bringToFront") {
          BringToFront();
          result->Success(flutter::EncodableValue(true));
          return;
        }
        if (method == "consumePendingLaunchPayload") {
          std::string out;
          {
            std::lock_guard<std::mutex> lock(impl->mutex);
            out = std::move(impl->pending_launch_payload);
            impl->pending_launch_payload.clear();
          }
          if (out.empty()) {
            result->Success(flutter::EncodableValue());
          } else {
            result->Success(flutter::EncodableValue(out));
          }
          return;
        }
        if (method == "consumeTrayInbox") {
          std::string out;
          PWSTR raw_appdata = nullptr;
          if (SUCCEEDED(::SHGetKnownFolderPath(FOLDERID_RoamingAppData, 0,
                                               nullptr, &raw_appdata)) &&
              raw_appdata != nullptr) {
            const std::wstring dir =
                std::wstring(raw_appdata) + L"\\com.tapsend.app\\Tap Send";
            ::CoTaskMemFree(raw_appdata);
            const std::wstring inbox = dir + L"\\tray_inbox.jsonl";
            const std::wstring proc = dir + L"\\tray_inbox.jsonl.processing";
            if (::MoveFileExW(inbox.c_str(), proc.c_str(),
                              MOVEFILE_REPLACE_EXISTING) ||
                ::GetFileAttributesW(proc.c_str()) != INVALID_FILE_ATTRIBUTES) {
              HANDLE h = ::CreateFileW(proc.c_str(), GENERIC_READ,
                                       FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                                       FILE_ATTRIBUTE_NORMAL, nullptr);
              if (h != INVALID_HANDLE_VALUE) {
                LARGE_INTEGER li{};
                if (::GetFileSizeEx(h, &li) && li.QuadPart > 0 &&
                    li.QuadPart <= 4 * 1024 * 1024) {
                  out.resize(static_cast<size_t>(li.QuadPart));
                  DWORD read = 0;
                  if (!::ReadFile(h, out.data(), static_cast<DWORD>(out.size()),
                                  &read, nullptr)) {
                    out.clear();
                  } else {
                    out.resize(read);
                  }
                }
                ::CloseHandle(h);
              }
              ::DeleteFileW(proc.c_str());
            }
          }
          if (out.empty()) {
            result->Success(flutter::EncodableValue());
          } else {
            result->Success(flutter::EncodableValue(out));
          }
          return;
        }
        if (method == "showToast") {
          const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
          if (!args) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          const std::string* id_s = LookupString(*args, "id");
          const std::string* title_s = LookupString(*args, "title");
          const std::string* body_s = LookupString(*args, "body");
          const std::string* payload_s = LookupString(*args, "payload");
          const std::string* scenario_s = LookupString(*args, "scenario");

          const std::wstring tag =
              Utf8ToWide(id_s && !id_s->empty() ? *id_s : "msg");
          const std::wstring title =
              EscapeXml(Utf8ToWide(title_s ? *title_s : "Tap Send"));
          const std::wstring body =
              EscapeXml(Utf8ToWide(body_s ? *body_s : ""));
          const std::string raw_payload = payload_s ? *payload_s : "";
          const bool is_call = scenario_s && *scenario_s == "incomingCall";

          bool ok = false;
          try {
            ShowNativeToastXml(
                impl->logo_path, tag, title, body, raw_payload, is_call, false,
                [weak_impl](const std::string& activated_payload) {
                  auto inner = weak_impl.lock();
                  if (!inner || inner->shutting_down.load()) return;
                  {
                    std::lock_guard<std::mutex> lock(inner->mutex);
                    inner->pending_payloads.push_back(activated_payload);
                  }
                  if (inner->hwnd) {
                    ::PostMessageW(inner->hwnd, kWinDesktopEventWindowMessage,
                                   0, 0);
                  }
                });
            ok = true;
          } catch (...) {
            ok = false;
          }
          result->Success(flutter::EncodableValue(ok));
          return;
        }
        if (method == "getAvailableStorageBytes") {
          const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
          const std::string* path_s = args ? LookupString(*args, "path") : nullptr;
          std::wstring target = path_s ? Utf8ToWide(*path_s) : L"";
          while (!target.empty()) {
            const DWORD attrs = ::GetFileAttributesW(target.c_str());
            if (attrs != INVALID_FILE_ATTRIBUTES) break;
            const size_t sep = target.find_last_of(L"\\/");
            if (sep == std::wstring::npos || sep == 0) break;
            const std::wstring next = (sep == 2 && target[1] == L':')
                                          ? target.substr(0, 3)
                                          : target.substr(0, sep);
            if (next == target) break;
            target = next;
          }
          ULARGE_INTEGER free_avail{};
          if (!target.empty() &&
              ::GetDiskFreeSpaceExW(target.c_str(), &free_avail, nullptr, nullptr)) {
            result->Success(flutter::EncodableValue(
                static_cast<int64_t>(free_avail.QuadPart)));
          } else {
            result->Success(flutter::EncodableValue());
          }
          return;
        }
        if (method == "cancelToast") {
          const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
          const std::string* id_s = args ? LookupString(*args, "id") : nullptr;
          if (id_s && !id_s->empty()) {
            try {
              const std::wstring tag = Utf8ToWide(*id_s).substr(0, 64);
              ToastNotificationManager::History().Remove(tag, kToastGroup,
                                                         kAppUserModelId);
            } catch (...) {
            }
          }
          result->Success(flutter::EncodableValue(true));
          return;
        }
        result->NotImplemented();
      });
}

WinDesktopBridge::~WinDesktopBridge() { Shutdown(); }

void WinDesktopBridge::Shutdown() {
  if (!impl_) return;
  impl_->shutting_down.store(true);
  impl_->RemoveTrayIcon();
  if (impl_->channel) {
    impl_->channel->SetMethodCallHandler(nullptr);
    impl_->channel.reset();
  }
}

bool WinDesktopBridge::ShouldAllowQuit() const {
  return !impl_ || impl_->allow_quit.load();
}

void WinDesktopBridge::AllowQuit() {
  if (impl_) impl_->allow_quit.store(true);
}

void WinDesktopBridge::NotifyVisibilityChanged(bool visible, bool force) {
  if (!impl_ || impl_->shutting_down.load() || !impl_->channel) return;
  if (!force && impl_->last_visible_notified == visible) return;
  impl_->last_visible_notified = visible;
  impl_->channel->InvokeMethod(
      "onWindowVisibilityChanged",
      std::make_unique<flutter::EncodableValue>(visible));
  if (!visible) {
    NotifyFocusChanged(false);
  }
}

void WinDesktopBridge::NotifyFocusChanged(bool focused, bool force) {
  if (!impl_ || impl_->shutting_down.load() || !impl_->channel) return;
  if (!force && impl_->last_focused_notified == focused) return;
  impl_->last_focused_notified = focused;
  impl_->channel->InvokeMethod(
      "onWindowFocusChanged",
      std::make_unique<flutter::EncodableValue>(focused));
}

bool WinDesktopBridge::IsWindowFocused() const {
  if (!impl_ || !impl_->hwnd) return false;
  if (!::IsWindowVisible(impl_->hwnd)) return false;
  if (::IsIconic(impl_->hwnd)) return false;
  return ::GetForegroundWindow() == impl_->hwnd;
}

void WinDesktopBridge::BringToFront() {
  if (!impl_ || !impl_->hwnd) return;
  RestoreAndFocusWindow(impl_->hwnd);
  NotifyVisibilityChanged(true, true);
}

void WinDesktopBridge::StartHiddenInTray() {
  if (!impl_ || !impl_->hwnd) return;
  impl_->AddOrUpdateTrayIcon();
  ::ShowWindow(impl_->hwnd, SW_HIDE);
  impl_->shown_tray_hint = true;
  NotifyVisibilityChanged(false, true);
}

bool WinDesktopBridge::HandoffToTrayDaemonAndQuit() {
  if (!impl_ || !impl_->hwnd) return false;
  const std::wstring exe_dir = GetDirectoryOf(impl_->exe_path);
  const bool show_hint = !impl_->shown_tray_hint;
  if (!TrayLaunchDaemon(exe_dir, ::GetCurrentProcessId(), show_hint, false)) {
    HideToTray();
    return false;
  }
  impl_->shown_tray_hint = true;
  impl_->allow_quit.store(true);
  impl_->RemoveTrayIcon();
  return true;
}

void WinDesktopBridge::HideToTray() {
  if (!impl_ || !impl_->hwnd) return;
  impl_->AddOrUpdateTrayIcon();
  ::ShowWindow(impl_->hwnd, SW_HIDE);
  NotifyVisibilityChanged(false, true);

  if (!impl_->shown_tray_hint) {
    impl_->shown_tray_hint = true;
    try {
      ShowNativeToastXml(
          impl_->logo_path, L"ts_tray_bg",
          L"Tap Send is running in the background",
          L"Staying online with low power & data. Click the tray icon or any notification to open.",
          "", false, true, nullptr);
    } catch (...) {
    }
  }
}

bool WinDesktopBridge::HandleTrayMessage(WPARAM wparam, LPARAM lparam) {
  if (!impl_) return false;
  // With NOTIFYICON_VERSION_4, low word of lparam holds the event message.
  const UINT evt = LOWORD(lparam);
  if (evt == WM_LBUTTONUP || evt == WM_LBUTTONDBLCLK || evt == NIN_SELECT ||
      evt == NIN_KEYSELECT) {
    BringToFront();
    return true;
  }
  if (evt == WM_RBUTTONUP || evt == WM_CONTEXTMENU) {
    impl_->ShowTrayContextMenu();
    return true;
  }
  return false;
}

bool WinDesktopBridge::HandleTaskbarCreated(UINT message) {
  if (!impl_ || impl_->taskbar_created_msg == 0 ||
      message != impl_->taskbar_created_msg) {
    return false;
  }
  impl_->tray_added = false;
  impl_->AddOrUpdateTrayIcon();
  return true;
}

void WinDesktopBridge::RestoreAndFocusWindow(HWND hwnd) {
  if (!hwnd || !::IsWindow(hwnd)) return;
  if (!::IsWindowVisible(hwnd)) {
    ::ShowWindow(hwnd, SW_SHOW);
  }
  if (::IsIconic(hwnd)) {
    ::ShowWindow(hwnd, SW_RESTORE);
  }

  HWND fg = ::GetForegroundWindow();
  DWORD fg_tid = fg ? ::GetWindowThreadProcessId(fg, nullptr) : 0;
  DWORD my_tid = ::GetCurrentThreadId();
  bool attached = false;
  if (fg_tid != 0 && fg_tid != my_tid) {
    attached = ::AttachThreadInput(fg_tid, my_tid, TRUE) != 0;
  }
  ::SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
  ::SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
  ::BringWindowToTop(hwnd);
  ::SetForegroundWindow(hwnd);
  ::SetActiveWindow(hwnd);
  if (attached) {
    ::AttachThreadInput(fg_tid, my_tid, FALSE);
  }
}

bool WinDesktopBridge::HandleCopyData(const COPYDATASTRUCT* cds) {
  if (!impl_ || !cds || cds->dwData != kTapSendCopyDataMagic) return false;
  BringToFront();
  if (cds->lpData && cds->cbData >= sizeof(wchar_t)) {
    const size_t wchar_count =
        std::min<size_t>(cds->cbData / sizeof(wchar_t), 32768);
    std::wstring raw(reinterpret_cast<const wchar_t*>(cds->lpData), wchar_count);
    while (!raw.empty() && raw.back() == L'\0') raw.pop_back();
    const std::string payload = ExtractPayloadFromCommandLine(raw);
    if (!payload.empty()) {
      std::lock_guard<std::mutex> lock(impl_->mutex);
      impl_->pending_payloads.push_back(payload);
      if (impl_->hwnd) {
        ::PostMessageW(impl_->hwnd, kWinDesktopEventWindowMessage, 0, 0);
      }
    }
  }
  return true;
}

void WinDesktopBridge::ProcessPendingEvents() {
  if (!impl_ || impl_->shutting_down.load()) return;
  std::deque<std::string> batch;
  {
    std::lock_guard<std::mutex> lock(impl_->mutex);
    batch.swap(impl_->pending_payloads);
  }
  if (batch.empty() || !impl_->channel) return;
  BringToFront();
  for (const auto& payload : batch) {
    impl_->channel->InvokeMethod(
        "onNotificationTap",
        std::make_unique<flutter::EncodableValue>(payload));
  }
}

std::string WinDesktopBridge::ExtractPayloadFromCommandLine(
    const std::wstring& cmd_line) {
  if (cmd_line.empty()) return {};
  std::wstring lower = ToLowerWide(cmd_line);
  const size_t start = lower.find(kProtocolPrefix);
  if (start == std::wstring::npos) return {};
  const size_t hex_start = start + wcslen(kProtocolPrefix);
  size_t hex_end = hex_start;
  while (hex_end < cmd_line.size() && HexNibble(cmd_line[hex_end]) >= 0) {
    hex_end++;
  }
  if (hex_end <= hex_start) return {};
  return HexDecodeToUtf8(cmd_line.substr(hex_start, hex_end - hex_start));
}

bool WinDesktopBridge::HasStartMinimizedArg(const std::wstring& cmd_line) {
  if (cmd_line.empty()) return false;
  const std::wstring lower = ToLowerWide(cmd_line);
  const std::wstring needle = L"--minimized";
  size_t pos = lower.find(needle);
  while (pos != std::wstring::npos) {
    const bool left_ok = (pos == 0 || lower[pos - 1] == L' ' ||
                          lower[pos - 1] == L'\t' || lower[pos - 1] == L'"');
    const size_t end = pos + needle.size();
    const bool right_ok = (end == lower.size() || lower[end] == L' ' ||
                           lower[end] == L'\t' || lower[end] == L'"');
    if (left_ok && right_ok) return true;
    pos = lower.find(needle, pos + 1);
  }
  return false;
}
