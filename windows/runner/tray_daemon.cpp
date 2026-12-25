#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif

#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <bcrypt.h>
#include <iphlpapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>

#include <winrt/Windows.Data.Xml.Dom.h>
#include <winrt/Windows.Devices.Bluetooth.Advertisement.h>
#include <winrt/Windows.Devices.Bluetooth.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/Windows.UI.Notifications.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cwctype>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>

#include "resource.h"
#include "tray_ipc.h"

namespace {

using winrt::Windows::Data::Xml::Dom::XmlDocument;
using winrt::Windows::Devices::Bluetooth::Advertisement::
    BluetoothLEAdvertisementReceivedEventArgs;
using winrt::Windows::Devices::Bluetooth::Advertisement::
    BluetoothLEAdvertisementWatcher;
using winrt::Windows::Devices::Bluetooth::Advertisement::
    BluetoothLEManufacturerData;
using winrt::Windows::Devices::Bluetooth::Advertisement::
    BluetoothLEScanningMode;
using winrt::Windows::Storage::Streams::DataReader;
using winrt::Windows::Storage::Streams::DataWriter;
using winrt::Windows::UI::Notifications::ToastNotification;
using winrt::Windows::UI::Notifications::ToastNotificationManager;

constexpr wchar_t kAppUserModelId[] = L"com.tapsend.app";
constexpr wchar_t kToastGroup[] = L"tapsend";
constexpr wchar_t kProtocolPrefix[] = L"tapsend://notify?p=";
constexpr char kAppVersion[] = "1.0.48";

constexpr UINT kTrayIconId = 1;
constexpr UINT kTrayMsg = WM_APP + 144;
constexpr UINT_PTR kCmdTrayOpen = 41001;
constexpr UINT_PTR kCmdTrayQuit = 41002;

constexpr uint16_t kWakeManufacturerId = 0x5453;  // "TS"
constexpr uint8_t kWakeMagicT = 0x54;             // 'T'
constexpr uint8_t kWakeMagicW = 0x57;             // 'W'

constexpr size_t kMaxHeaderBytes = 8192;
constexpr size_t kMaxJsonBodyBytes = 65536;
constexpr size_t kMaxInboxBytes = 2 * 1024 * 1024;
constexpr size_t kMaxToastPayloadBytes = 8192;

struct DaemonSettings {
  std::string device_id;
  std::string device_name = "Windows PC";
  std::string os_device_name;
  std::string transport_mode = "hybrid";
  std::string save_directory;
  int http_port = 45456;
  int beacon_port = 45455;
  bool auto_accept_files = false;
  bool auto_answer_calls = false;
  uint8_t self_hash8[8]{};
  bool has_hash8 = false;
};

struct DaemonState {
  HWND hwnd = nullptr;
  HANDLE h_stop = nullptr;
  HANDLE h_mutex = nullptr;
  std::wstring exe_dir;
  std::wstring logo_path;
  std::wstring app_data_dir;
  std::wstring prefs_path;
  std::wstring inbox_path;
  std::wstring hint_flag_path;
  UINT taskbar_created_msg = 0;
  bool tray_added = false;
  std::atomic<bool> exiting{false};
  std::atomic<bool> handoff_started{false};

  std::mutex cfg_mutex;
  DaemonSettings cfg;
  FILETIME prefs_mtime{};
  std::thread net_thread;
  std::mutex ble_mutex;
  BluetoothLEAdvertisementWatcher ble_watcher{nullptr};
  winrt::event_token ble_token{};
  bool has_ble_token = false;
};

DaemonState* g_state = nullptr;

// ---------- String / Encoding / XML Helpers ----------

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int len = ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) return {};
  std::wstring out(static_cast<size_t>(len), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        out.data(), len);
  return out;
}

std::string WideToUtf8(const std::wstring& w) {
  if (w.empty()) return {};
  const int len = ::WideCharToMultiByte(
      CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr,
      nullptr);
  if (len <= 0) return {};
  std::string out(static_cast<size_t>(len), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()),
                        out.data(), len, nullptr, nullptr);
  return out;
}

std::string ToLowerAscii(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) {
    return static_cast<char>(std::tolower(c));
  });
  return s;
}

std::wstring ToLowerWide(std::wstring s) {
  std::transform(s.begin(), s.end(), s.begin(), [](wchar_t c) {
    return static_cast<wchar_t>(::towlower(c));
  });
  return s;
}

std::wstring EscapeXml(const std::wstring& input) {
  std::wstring out;
  out.reserve(input.size() + 16);
  for (wchar_t ch : input) {
    switch (ch) {
      case L'&': out += L"&amp;"; break;
      case L'<': out += L"&lt;"; break;
      case L'>': out += L"&gt;"; break;
      case L'"': out += L"&quot;"; break;
      case L'\'': out += L"&apos;"; break;
      default:
        if (ch == 0x9 || ch == 0xA || ch == 0xD || ch >= 0x20) {
          out.push_back(ch);
        }
        break;
    }
  }
  return out;
}

std::string JsonEscape(const std::string& input) {
  std::string out;
  out.reserve(input.size() + 8);
  for (unsigned char c : input) {
    switch (c) {
      case '\"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\b': out += "\\b"; break;
      case '\f': out += "\\f"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x", c);
          out += buf;
        } else {
          out.push_back(static_cast<char>(c));
        }
        break;
    }
  }
  return out;
}

std::wstring HexEncodeUtf8(const std::string& raw) {
  static constexpr wchar_t kHex[] = L"0123456789abcdef";
  const size_t n = std::min(raw.size(), kMaxToastPayloadBytes);
  std::wstring out;
  out.reserve(n * 2);
  for (size_t i = 0; i < n; ++i) {
    const unsigned char b = static_cast<unsigned char>(raw[i]);
    out.push_back(kHex[(b >> 4) & 0x0F]);
    out.push_back(kHex[b & 0x0F]);
  }
  return out;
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

std::string SanitizeFileName(const std::string& raw) {
  std::string out;
  out.reserve(raw.size());
  for (unsigned char c : raw) {
    if (c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' ||
        c == '"' || c == '<' || c == '>' || c == '|' || c < 0x20) {
      out.push_back('_');
    } else {
      out.push_back(static_cast<char>(c));
    }
  }
  while (out.find("..") != std::string::npos) {
    out.replace(out.find(".."), 2, "_");
  }
  while (!out.empty() && (out.back() == ' ' || out.back() == '.')) {
    out.pop_back();
  }
  if (out.empty()) out = "file";
  if (out.size() > 180) out.resize(180);
  return out;
}

bool ComputeSha256Prefix8(const std::string& input, uint8_t out[8]) {
  if (input.empty()) return false;
  BCRYPT_ALG_HANDLE alg = nullptr;
  BCRYPT_HASH_HANDLE hash = nullptr;
  bool ok = false;
  if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr, 0) == 0) {
    DWORD hash_len = 0;
    DWORD data_len = 0;
    if (BCryptGetProperty(alg, BCRYPT_HASH_LENGTH,
                          reinterpret_cast<PUCHAR>(&hash_len),
                          sizeof(hash_len), &data_len, 0) == 0 &&
        hash_len >= 8) {
      std::vector<uint8_t> digest(hash_len, 0);
      if (BCryptCreateHash(alg, &hash, nullptr, 0, nullptr, 0, 0) == 0) {
        auto* raw = reinterpret_cast<PUCHAR>(const_cast<char*>(input.data()));
        if (BCryptHashData(hash, raw, static_cast<ULONG>(input.size()), 0) == 0 &&
            BCryptFinishHash(hash, digest.data(), hash_len, 0) == 0) {
          std::copy_n(digest.begin(), 8, out);
          ok = true;
        }
        BCryptDestroyHash(hash);
      }
    }
    BCryptCloseAlgorithmProvider(alg, 0);
  }
  return ok;
}

// ---------- Minimal Strict JSON Flat-Object Parser ----------

void AppendUtf8Codepoint(std::string& out, uint32_t cp) {
  if (cp <= 0x7F) {
    out.push_back(static_cast<char>(cp));
  } else if (cp <= 0x7FF) {
    out.push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
    out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  } else if (cp <= 0xFFFF) {
    out.push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
    out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  } else if (cp <= 0x10FFFF) {
    out.push_back(static_cast<char>(0xF0 | ((cp >> 18) & 0x07)));
    out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
    out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
    out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
  }
}

void SkipWs(const std::string& s, size_t& i) {
  while (i < s.size() &&
         (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) {
    ++i;
  }
}

bool ParseHex4(const std::string& s, size_t pos, uint32_t& out) {
  if (pos + 4 > s.size()) return false;
  uint32_t v = 0;
  for (int k = 0; k < 4; ++k) {
    const char c = s[pos + k];
    v <<= 4;
    if (c >= '0' && c <= '9') v |= static_cast<uint32_t>(c - '0');
    else if (c >= 'a' && c <= 'f') v |= static_cast<uint32_t>(10 + c - 'a');
    else if (c >= 'A' && c <= 'F') v |= static_cast<uint32_t>(10 + c - 'A');
    else return false;
  }
  out = v;
  return true;
}

bool ParseJsonString(const std::string& s, size_t& i, std::string& out) {
  SkipWs(s, i);
  if (i >= s.size() || s[i] != '"') return false;
  ++i;
  out.clear();
  while (i < s.size()) {
    const char c = s[i++];
    if (c == '"') return true;
    if (c == '\\') {
      if (i >= s.size()) return false;
      const char e = s[i++];
      switch (e) {
        case '"': out.push_back('"'); break;
        case '\\': out.push_back('\\'); break;
        case '/': out.push_back('/'); break;
        case 'b': out.push_back('\b'); break;
        case 'f': out.push_back('\f'); break;
        case 'n': out.push_back('\n'); break;
        case 'r': out.push_back('\r'); break;
        case 't': out.push_back('\t'); break;
        case 'u': {
          uint32_t cp = 0;
          if (!ParseHex4(s, i, cp)) return false;
          i += 4;
          if (cp >= 0xD800 && cp <= 0xDBFF && i + 6 <= s.size() &&
              s[i] == '\\' && s[i + 1] == 'u') {
            uint32_t lo = 0;
            if (ParseHex4(s, i + 2, lo) && lo >= 0xDC00 && lo <= 0xDFFF) {
              i += 6;
              cp = 0x10000 + (((cp - 0xD800) << 10) | (lo - 0xDC00));
            }
          }
          AppendUtf8Codepoint(out, cp);
          break;
        }
        default: return false;
      }
    } else {
      out.push_back(c);
    }
  }
  return false;
}

bool SkipJsonValue(const std::string& s, size_t& i, int depth = 0) {
  if (depth > 24) return false;
  SkipWs(s, i);
  if (i >= s.size()) return false;
  const char c = s[i];
  if (c == '"') {
    std::string dummy;
    return ParseJsonString(s, i, dummy);
  }
  if (c == '{' || c == '[') {
    const char close = (c == '{') ? '}' : ']';
    ++i;
    SkipWs(s, i);
    if (i < s.size() && s[i] == close) {
      ++i;
      return true;
    }
    while (i < s.size()) {
      if (c == '{') {
        std::string k;
        if (!ParseJsonString(s, i, k)) return false;
        SkipWs(s, i);
        if (i >= s.size() || s[i] != ':') return false;
        ++i;
      }
      if (!SkipJsonValue(s, i, depth + 1)) return false;
      SkipWs(s, i);
      if (i >= s.size()) return false;
      if (s[i] == close) {
        ++i;
        return true;
      }
      if (s[i] != ',') return false;
      ++i;
    }
    return false;
  }
  while (i < s.size() && s[i] != ',' && s[i] != '}' && s[i] != ']' &&
         s[i] != ' ' && s[i] != '\t' && s[i] != '\r' && s[i] != '\n') {
    ++i;
  }
  return true;
}

// Parses top-level JSON object into raw token strings (strings are unescaped).
std::map<std::string, std::string> ParseFlatJsonObject(const std::string& s) {
  std::map<std::string, std::string> out;
  size_t i = 0;
  SkipWs(s, i);
  if (i >= s.size() || s[i] != '{') return out;
  ++i;
  SkipWs(s, i);
  if (i < s.size() && s[i] == '}') return out;
  while (i < s.size()) {
    std::string key;
    if (!ParseJsonString(s, i, key)) break;
    SkipWs(s, i);
    if (i >= s.size() || s[i] != ':') break;
    ++i;
    SkipWs(s, i);
    if (i >= s.size()) break;
    if (s[i] == '"') {
      std::string val;
      if (!ParseJsonString(s, i, val)) break;
      out[key] = std::move(val);
    } else if (s[i] == '{' || s[i] == '[') {
      const size_t start = i;
      if (!SkipJsonValue(s, i)) break;
      out[key] = s.substr(start, i - start);
    } else {
      const size_t start = i;
      while (i < s.size() && s[i] != ',' && s[i] != '}' &&
             s[i] != ' ' && s[i] != '\t' && s[i] != '\r' && s[i] != '\n') {
        ++i;
      }
      out[key] = s.substr(start, i - start);
    }
    SkipWs(s, i);
    if (i >= s.size()) break;
    if (s[i] == '}') break;
    if (s[i] != ',') break;
    ++i;
  }
  return out;
}

std::string LookupMap(const std::map<std::string, std::string>& m,
                      const char* key, const std::string& fallback = "") {
  auto it = m.find(key);
  return it != m.end() ? it->second : fallback;
}

std::string ReadWholeFileUtf8(const std::wstring& path, size_t max_bytes) {
  HANDLE h = ::CreateFileW(path.c_str(), GENERIC_READ,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (h == INVALID_HANDLE_VALUE) return {};
  LARGE_INTEGER li{};
  std::string data;
  if (::GetFileSizeEx(h, &li) && li.QuadPart > 0 &&
      static_cast<uint64_t>(li.QuadPart) <= max_bytes) {
    data.resize(static_cast<size_t>(li.QuadPart));
    DWORD read = 0;
    if (!::ReadFile(h, data.data(), static_cast<DWORD>(data.size()), &read,
                    nullptr)) {
      data.clear();
    } else {
      data.resize(read);
    }
  }
  ::CloseHandle(h);
  return data;
}

void AppendInboxJsonLine(const DaemonState& st, const std::string& json_line) {
  if (st.inbox_path.empty() || json_line.empty()) return;
  ::CreateDirectoryW(st.app_data_dir.c_str(), nullptr);
  HANDLE h = ::CreateFileW(st.inbox_path.c_str(), FILE_APPEND_DATA,
                           FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
                           OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (h == INVALID_HANDLE_VALUE) return;
  LARGE_INTEGER li{};
  if (::GetFileSizeEx(h, &li) &&
      static_cast<uint64_t>(li.QuadPart) + json_line.size() + 2 <= kMaxInboxBytes) {
    std::string line = json_line + "\n";
    DWORD written = 0;
    ::WriteFile(h, line.data(), static_cast<DWORD>(line.size()), &written,
                nullptr);
  }
  ::CloseHandle(h);
}

void LoadSettingsIfChanged(DaemonState& st, bool force = false) {
  WIN32_FILE_ATTRIBUTE_DATA fad{};
  if (!::GetFileAttributesExW(st.prefs_path.c_str(), GetFileExInfoStandard, &fad)) {
    return;
  }
  if (!force &&
      fad.ftLastWriteTime.dwLowDateTime == st.prefs_mtime.dwLowDateTime &&
      fad.ftLastWriteTime.dwHighDateTime == st.prefs_mtime.dwHighDateTime) {
    return;
  }
  const std::string outer_raw = ReadWholeFileUtf8(st.prefs_path, 2 * 1024 * 1024);
  if (outer_raw.empty()) return;
  const auto outer = ParseFlatJsonObject(outer_raw);
  const std::string settings_str = LookupMap(outer, "flutter.tapsend_settings");
  if (settings_str.empty()) return;
  const auto s = ParseFlatJsonObject(settings_str);

  DaemonSettings next;
  next.device_id = LookupMap(s, "deviceId");
  next.device_name = LookupMap(s, "deviceName", "Windows PC");
  next.os_device_name = LookupMap(s, "osDeviceName");
  next.transport_mode = LookupMap(s, "transportMode", "hybrid");
  next.save_directory = LookupMap(s, "saveDirectory");
  const int hp = std::atoi(LookupMap(s, "httpPort", "45456").c_str());
  const int bp = std::atoi(LookupMap(s, "beaconPort", "45455").c_str());
  next.http_port = (hp >= 1024 && hp <= 65535) ? hp : 45456;
  next.beacon_port = (bp >= 1024 && bp <= 65535) ? bp : 45455;
  next.auto_accept_files = LookupMap(s, "autoAcceptFiles") == "true";
  next.auto_answer_calls = LookupMap(s, "autoAnswerCalls") == "true";
  next.has_hash8 = ComputeSha256Prefix8(next.device_id, next.self_hash8);

  {
    std::lock_guard<std::mutex> lock(st.cfg_mutex);
    st.cfg = std::move(next);
    st.prefs_mtime = fad.ftLastWriteTime;
  }
}

void ShowTrayToast(const DaemonState& st, const std::wstring& tag,
                   const std::string& title_utf8, const std::string& body_utf8,
                   const std::string& raw_payload, bool is_call, bool silent) {
  try {
    const std::wstring launch_uri =
        std::wstring(kProtocolPrefix) + HexEncodeUtf8(raw_payload);
    std::wstring xml = L"<toast launch=\"" + EscapeXml(launch_uri) +
                       L"\" activationType=\"protocol\"";
    if (is_call) {
      xml += L" scenario=\"incomingCall\"";
    }
    xml += L"><visual><binding template=\"ToastGeneric\">";
    if (!st.logo_path.empty() &&
        ::GetFileAttributesW(st.logo_path.c_str()) != INVALID_FILE_ATTRIBUTES) {
      xml += L"<image placement=\"appLogoOverride\" hint-crop=\"circle\" src=\"" +
             EscapeXml(BuildFileUri(st.logo_path)) + L"\"/>";
    }
    xml += L"<text>" + EscapeXml(Utf8ToWide(title_utf8)) + L"</text>";
    if (!body_utf8.empty()) {
      xml += L"<text>" + EscapeXml(Utf8ToWide(body_utf8)) + L"</text>";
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
    ToastNotificationManager::CreateToastNotifier(kAppUserModelId).Show(toast);
  } catch (...) {
  }
}

void RemoveTrayIcon(DaemonState& st) {
  if (!st.tray_added || !st.hwnd) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = st.hwnd;
  nid.uID = kTrayIconId;
  ::Shell_NotifyIconW(NIM_DELETE, &nid);
  st.tray_added = false;
}

void AddTrayIcon(DaemonState& st) {
  if (!st.hwnd || st.exiting.load()) return;
  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(nid);
  nid.hWnd = st.hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP;
  nid.uCallbackMessage = kTrayMsg;
  nid.hIcon = static_cast<HICON>(::LoadImageW(
      ::GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
      ::GetSystemMetrics(SM_CXSMICON), ::GetSystemMetrics(SM_CYSMICON),
      LR_DEFAULTCOLOR));
  if (!nid.hIcon) {
    nid.hIcon = ::LoadIconW(nullptr, IDI_APPLICATION);
  }
  wcscpy_s(nid.szTip, L"Tap Send · Low-power standby");
  const DWORD action = st.tray_added ? NIM_MODIFY : NIM_ADD;
  if (::Shell_NotifyIconW(action, &nid)) {
    if (!st.tray_added) {
      nid.uVersion = NOTIFYICON_VERSION_4;
      ::Shell_NotifyIconW(NIM_SETVERSION, &nid);
    }
    st.tray_added = true;
  } else if (!st.tray_added) {
    st.tray_added = ::Shell_NotifyIconW(NIM_ADD, &nid) != FALSE;
  }
  if (nid.hIcon && nid.hIcon != ::LoadIconW(nullptr, IDI_APPLICATION)) {
    ::DestroyIcon(nid.hIcon);
  }
}

bool LaunchGuiExe(const DaemonState& st, bool handoff_arg) {
  const std::wstring gui_path = st.exe_dir + L"\\" + kTapSendGuiExe;
  if (::GetFileAttributesW(gui_path.c_str()) == INVALID_FILE_ATTRIBUTES) {
    return false;
  }
  std::wstring cmd = L"\"" + gui_path + L"\"";
  if (handoff_arg) {
    cmd += L" ";
    cmd += kTapSendTrayHandoffArg;
  }
  STARTUPINFOW si{};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi{};
  if (::CreateProcessW(gui_path.c_str(), cmd.data(), nullptr, nullptr, FALSE,
                       DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP, nullptr,
                       st.exe_dir.c_str(), &si, &pi)) {
    ::AllowSetForegroundWindow(pi.dwProcessId);
    ::CloseHandle(pi.hThread);
    ::CloseHandle(pi.hProcess);
    return true;
  }
  return false;
}

void RequestQuit(DaemonState& st) {
  st.exiting.store(true);
  if (st.h_stop) ::SetEvent(st.h_stop);
  if (st.hwnd) ::PostMessageW(st.hwnd, WM_CLOSE, 0, 0);
}

void StopBleWatcher(DaemonState& st) {
  std::lock_guard<std::mutex> lock(st.ble_mutex);
  if (st.ble_watcher) {
    try {
      if (st.has_ble_token) {
        st.ble_watcher.Received(st.ble_token);
        st.has_ble_token = false;
      }
      st.ble_watcher.Stop();
    } catch (...) {
    }
    st.ble_watcher = nullptr;
  }
}

void StartBleWakeWatcher(DaemonState& st) {
  DaemonSettings snap;
  {
    std::lock_guard<std::mutex> lock(st.cfg_mutex);
    snap = st.cfg;
  }
  if (snap.transport_mode == "wifi" || !snap.has_hash8) {
    return;
  }
  try {
    BluetoothLEAdvertisementWatcher watcher;
    watcher.ScanningMode(BluetoothLEScanningMode::Passive);
    try {
      // Push manufacturer ID + magic prefix filtering down to the Windows BT stack
      // so unrelated nearby earbuds/watches/phones do not wake our callback.
      DataWriter writer;
      writer.WriteByte(kWakeMagicT);
      writer.WriteByte(kWakeMagicW);
      BluetoothLEManufacturerData mfg_filter;
      mfg_filter.CompanyId(kWakeManufacturerId);
      mfg_filter.Data(writer.DetachBuffer());
      watcher.AdvertisementFilter().Advertisement().ManufacturerData().Append(mfg_filter);
    } catch (...) {
    }
    const uint8_t target[8] = {snap.self_hash8[0], snap.self_hash8[1],
                               snap.self_hash8[2], snap.self_hash8[3],
                               snap.self_hash8[4], snap.self_hash8[5],
                               snap.self_hash8[6], snap.self_hash8[7]};
    const auto token = watcher.Received(
        [&st, target](BluetoothLEAdvertisementWatcher const&,
                      BluetoothLEAdvertisementReceivedEventArgs const& args) {
          if (st.exiting.load() || st.handoff_started.load()) return;
          try {
            auto list = args.Advertisement().ManufacturerData();
            for (uint32_t i = 0; i < list.Size(); ++i) {
              auto mfg = list.GetAt(i);
              if (mfg.CompanyId() != kWakeManufacturerId) continue;
              auto buf = mfg.Data();
              if (!buf || buf.Length() < 11) continue;
              std::vector<uint8_t> bytes(buf.Length());
              DataReader::FromBuffer(buf).ReadBytes(bytes);
              if (bytes[0] != kWakeMagicT || bytes[1] != kWakeMagicW) continue;
              if (std::memcmp(bytes.data() + 3, target, 8) == 0) {
                bool expected = false;
                if (st.handoff_started.compare_exchange_strong(expected, true)) {
                  LaunchGuiExe(st, false);
                  RequestQuit(st);
                }
                return;
              }
            }
          } catch (...) {
          }
        });
    watcher.Start();
    {
      std::lock_guard<std::mutex> lock(st.ble_mutex);
      st.ble_watcher = watcher;
      st.ble_token = token;
      st.has_ble_token = true;
    }
  } catch (...) {
  }
}

// ---------- Networking Helpers ----------

void RefreshNetworkAddresses(std::set<std::string>& out_ips,
                             std::vector<uint32_t>& out_bcast) {
  out_ips.clear();
  out_ips.insert("127.0.0.1");
  out_bcast.clear();
  out_bcast.push_back(INADDR_BROADCAST);

  ULONG buf_len = 16384;
  std::vector<uint8_t> buf(buf_len);
  auto* addrs = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buf.data());
  ULONG rc = ::GetAdaptersAddresses(AF_INET, GAA_FLAG_INCLUDE_PREFIX, nullptr,
                                    addrs, &buf_len);
  if (rc == ERROR_BUFFER_OVERFLOW) {
    buf.resize(buf_len);
    addrs = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buf.data());
    rc = ::GetAdaptersAddresses(AF_INET, GAA_FLAG_INCLUDE_PREFIX, nullptr,
                                addrs, &buf_len);
  }
  if (rc != NO_ERROR) {
    return;
  }
  for (auto* a = addrs; a != nullptr; a = a->Next) {
    if (a->OperStatus != IfOperStatusUp) continue;
    const bool is_loopback = (a->IfType == IF_TYPE_SOFTWARE_LOOPBACK);
    for (auto* u = a->FirstUnicastAddress; u != nullptr; u = u->Next) {
      if (!u->Address.lpSockaddr ||
          u->Address.lpSockaddr->sa_family != AF_INET) {
        continue;
      }
      auto* sin = reinterpret_cast<sockaddr_in*>(u->Address.lpSockaddr);
      char ip[INET_ADDRSTRLEN]{};
      if (::inet_ntop(AF_INET, &sin->sin_addr, ip, sizeof(ip))) {
        out_ips.insert(ip);
      }
      if (!is_loopback && u->OnLinkPrefixLength >= 8 &&
          u->OnLinkPrefixLength <= 30) {
        const uint32_t ip_h = ntohl(sin->sin_addr.s_addr);
        const uint32_t mask = (0xFFFFFFFFu << (32 - u->OnLinkPrefixLength));
        const uint32_t bcast = htonl(ip_h | (~mask));
        if (std::find(out_bcast.begin(), out_bcast.end(), bcast) ==
            out_bcast.end()) {
          out_bcast.push_back(bcast);
        }
      }
    }
  }
}

std::string BuildBeaconJson(const DaemonSettings& cfg, bool is_reply) {
  std::string out = "{\"type\":\"tapsend_beacon\",\"id\":\"" +
                    JsonEscape(cfg.device_id) + "\",\"name\":\"" +
                    JsonEscape(cfg.device_name) + "\"";
  if (!cfg.os_device_name.empty()) {
    out += ",\"osName\":\"" + JsonEscape(cfg.os_device_name) + "\"";
  }
  out += ",\"port\":" + std::to_string(cfg.http_port) +
         ",\"platform\":\"windows\"";
  if (is_reply) out += ",\"reply\":true";
  out += "}";
  return out;
}

void SendAll(SOCKET s, const char* data, size_t len) {
  size_t sent_total = 0;
  while (sent_total < len) {
    const int n = ::send(s, data + sent_total,
                         static_cast<int>(std::min<size_t>(len - sent_total, 65536)),
                         0);
    if (n <= 0) break;
    sent_total += static_cast<size_t>(n);
  }
}

void SendHttpJson(SOCKET s, int code, const char* reason,
                  const std::string& json_body) {
  char hdr[256];
  const int n = std::snprintf(
      hdr, sizeof(hdr),
      "HTTP/1.1 %d %s\r\nContent-Type: application/json; charset=utf-8\r\n"
      "Content-Length: %zu\r\nConnection: close\r\n\r\n",
      code, reason, json_body.size());
  if (n > 0) SendAll(s, hdr, static_cast<size_t>(n));
  if (!json_body.empty()) SendAll(s, json_body.data(), json_body.size());
}

void DeleteMatchingCacheFiles(const DaemonSettings& cfg,
                              const std::string& message_id,
                              const std::string& file_name) {
  if (cfg.save_directory.empty()) return;
  const std::wstring cache_dir =
      Utf8ToWide(cfg.save_directory) + L"\\.tapsend_cache";
  if (::GetFileAttributesW(cache_dir.c_str()) == INVALID_FILE_ATTRIBUTES) {
    return;
  }
  const std::string safe_id = SanitizeFileName(message_id);
  const std::string safe_name = file_name.empty() ? "" : SanitizeFileName(file_name);
  WIN32_FIND_DATAW fd{};
  const std::wstring pattern = cache_dir + L"\\*";
  HANDLE hf = ::FindFirstFileW(pattern.c_str(), &fd);
  if (hf == INVALID_HANDLE_VALUE) return;
  do {
    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
    const std::string entry = WideToUtf8(fd.cFileName);
    const bool is_cache_file =
        (entry.size() > 5 &&
         (entry.compare(entry.size() - 5, 5, ".part") == 0 ||
          entry.compare(entry.size() - 5, 5, ".meta") == 0));
    if (!is_cache_file) continue;
    const bool id_match = safe_id.size() >= 8 &&
                          entry.find(safe_id) != std::string::npos;
    const bool name_match =
        safe_name.size() >= 4 &&
        (entry.find(safe_name + ".part") != std::string::npos ||
         entry.find(safe_name + ".meta") != std::string::npos);
    if (id_match || name_match) {
      const std::wstring full = cache_dir + L"\\" + fd.cFileName;
      ::DeleteFileW(full.c_str());
    }
  } while (::FindNextFileW(hf, &fd));
  ::FindClose(hf);
}

bool HasPartialCacheFile(const DaemonSettings& cfg,
                         const std::string& message_id,
                         const std::string& file_name) {
  if (cfg.save_directory.empty()) return false;
  const std::wstring cache_dir =
      Utf8ToWide(cfg.save_directory) + L"\\.tapsend_cache";
  WIN32_FIND_DATAW fd{};
  HANDLE hf = ::FindFirstFileW((cache_dir + L"\\*").c_str(), &fd);
  if (hf == INVALID_HANDLE_VALUE) return false;
  const std::string safe_id = SanitizeFileName(message_id);
  const std::string safe_name = file_name.empty() ? "" : SanitizeFileName(file_name);
  bool found = false;
  do {
    if (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
    const std::string entry = WideToUtf8(fd.cFileName);
    const bool is_cache_file =
        (entry.size() > 5 &&
         (entry.compare(entry.size() - 5, 5, ".part") == 0 ||
          entry.compare(entry.size() - 5, 5, ".meta") == 0));
    if (!is_cache_file) continue;
    if ((safe_id.size() >= 8 && entry.find(safe_id) != std::string::npos) ||
        (safe_name.size() >= 4 &&
         (entry.find(safe_name + ".part") != std::string::npos ||
          entry.find(safe_name + ".meta") != std::string::npos))) {
      found = true;
      break;
    }
  } while (::FindNextFileW(hf, &fd));
  ::FindClose(hf);
  return found;
}

bool RelayRequestToGuiLoopback(int port, const std::string& raw_request,
                               SOCKET client_sock) {
  const ULONGLONG deadline = ::GetTickCount64() + 9000;
  SOCKET up = INVALID_SOCKET;
  while (::GetTickCount64() < deadline) {
    up = ::socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (up == INVALID_SOCKET) return false;
    DWORD to = 5000;
    ::setsockopt(up, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&to),
                 sizeof(to));
    ::setsockopt(up, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&to),
                 sizeof(to));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<u_short>(port));
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (::connect(up, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == 0) {
      break;
    }
    ::closesocket(up);
    up = INVALID_SOCKET;
    ::Sleep(80);
  }
  if (up == INVALID_SOCKET) return false;

  // Give approval-wait requests enough time (up to 65s).
  DWORD rto = 65000;
  ::setsockopt(up, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&rto),
               sizeof(rto));
  SendAll(up, raw_request.data(), raw_request.size());

  char buf[8192];
  for (;;) {
    const int n = ::recv(up, buf, sizeof(buf), 0);
    if (n <= 0) break;
    SendAll(client_sock, buf, static_cast<size_t>(n));
  }
  ::closesocket(up);
  return true;
}

struct ParsedHttpRequest {
  std::string method;
  std::string path;
  std::string query;
  std::string raw_headers;
  std::string body;
  bool too_large = false;
};

bool ReadHttpRequest(SOCKET s, ParsedHttpRequest& req) {
  DWORD to = 5000;
  ::setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&to),
               sizeof(to));
  ::setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&to),
               sizeof(to));

  std::string buf;
  buf.reserve(4096);
  char chunk[4096];
  size_t hdr_end = std::string::npos;
  while (hdr_end == std::string::npos) {
    const int n = ::recv(s, chunk, sizeof(chunk), 0);
    if (n <= 0) return false;
    buf.append(chunk, static_cast<size_t>(n));
    hdr_end = buf.find("\r\n\r\n");
    if (hdr_end == std::string::npos && buf.size() > kMaxHeaderBytes) {
      req.too_large = true;
      return true;
    }
  }
  req.raw_headers = buf.substr(0, hdr_end + 4);
  const size_t body_start = hdr_end + 4;

  // Parse request line
  const size_t line_end = req.raw_headers.find("\r\n");
  if (line_end == std::string::npos) return false;
  const std::string line = req.raw_headers.substr(0, line_end);
  const size_t sp1 = line.find(' ');
  const size_t sp2 = (sp1 != std::string::npos) ? line.find(' ', sp1 + 1) : std::string::npos;
  if (sp1 == std::string::npos || sp2 == std::string::npos) return false;
  req.method = line.substr(0, sp1);
  const std::string target = line.substr(sp1 + 1, sp2 - sp1 - 1);
  const size_t qm = target.find('?');
  if (qm != std::string::npos) {
    req.path = target.substr(0, qm);
    req.query = target.substr(qm + 1);
  } else {
    req.path = target;
  }

  // Parse Content-Length
  size_t content_length = 0;
  const std::string lower_hdr = ToLowerAscii(req.raw_headers);
  const size_t cl_pos = lower_hdr.find("\r\ncontent-length:");
  if (cl_pos != std::string::npos) {
    size_t v = cl_pos + 17;
    while (v < lower_hdr.size() && (lower_hdr[v] == ' ' || lower_hdr[v] == '\t')) ++v;
    content_length = static_cast<size_t>(std::strtoull(lower_hdr.c_str() + v, nullptr, 10));
  }

  // Only buffer JSON control bodies up to 64 KB; oversized or upload requests hand off.
  if (content_length > kMaxJsonBodyBytes) {
    req.too_large = true;
    req.body = buf.substr(body_start);
    return true;
  }

  req.body = buf.substr(body_start);
  while (req.body.size() < content_length) {
    const size_t need = content_length - req.body.size();
    const int n = ::recv(s, chunk, static_cast<int>(std::min<size_t>(need, sizeof(chunk))), 0);
    if (n <= 0) break;
    req.body.append(chunk, static_cast<size_t>(n));
  }
  if (req.body.size() > content_length) {
    req.body.resize(content_length);
  }
  return true;
}

std::string ExtractQueryParam(const std::string& query, const char* key) {
  const std::string prefix = std::string(key) + "=";
  size_t pos = 0;
  while (pos < query.size()) {
    const size_t amp = query.find('&', pos);
    const std::string part = query.substr(
        pos, amp == std::string::npos ? std::string::npos : amp - pos);
    if (part.compare(0, prefix.size(), prefix) == 0) {
      return part.substr(prefix.size());
    }
    if (amp == std::string::npos) break;
    pos = amp + 1;
  }
  return {};
}

// Rebuilds a minimal Connection: close HTTP request to forward cleanly to 127.0.0.1.
std::string BuildLoopbackForwardRequest(const ParsedHttpRequest& req) {
  const std::string target = req.query.empty() ? req.path : (req.path + "?" + req.query);
  if (req.method == "GET" || req.method == "HEAD") {
    return req.method + " " + target +
           " HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
  }
  return req.method + " " + target + " HTTP/1.1\r\nHost: 127.0.0.1\r\n"
         "Content-Type: application/json; charset=utf-8\r\n"
         "Content-Length: " + std::to_string(req.body.size()) +
         "\r\nConnection: close\r\n\r\n" + req.body;
}

void RunNetworkLoop(DaemonState& st) {
  try {
    winrt::init_apartment(winrt::apartment_type::multi_threaded);
  } catch (...) {
  }
  WSADATA wsa{};
  if (::WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
    return;
  }

  LoadSettingsIfChanged(st, true);
  DaemonSettings cfg;
  {
    std::lock_guard<std::mutex> lock(st.cfg_mutex);
    cfg = st.cfg;
  }

  SOCKET tcp_listen = ::socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if (tcp_listen != INVALID_SOCKET) {
    BOOL excl = TRUE;
    ::setsockopt(tcp_listen, SOL_SOCKET, SO_EXCLUSIVEADDRUSE,
                 reinterpret_cast<const char*>(&excl), sizeof(excl));
    sockaddr_in sin{};
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = INADDR_ANY;
    sin.sin_port = htons(static_cast<u_short>(cfg.http_port));
    if (::bind(tcp_listen, reinterpret_cast<sockaddr*>(&sin), sizeof(sin)) != 0 ||
        ::listen(tcp_listen, 16) != 0) {
      ::closesocket(tcp_listen);
      tcp_listen = INVALID_SOCKET;
    }
  }

  SOCKET udp_listen = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if (udp_listen != INVALID_SOCKET) {
    BOOL reuse = TRUE;
    ::setsockopt(udp_listen, SOL_SOCKET, SO_REUSEADDR,
                 reinterpret_cast<const char*>(&reuse), sizeof(reuse));
    sockaddr_in sin{};
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = INADDR_ANY;
    sin.sin_port = htons(static_cast<u_short>(cfg.beacon_port));
    if (::bind(udp_listen, reinterpret_cast<sockaddr*>(&sin), sizeof(sin)) != 0) {
      ::closesocket(udp_listen);
      udp_listen = INVALID_SOCKET;
    }
  }

  SOCKET udp_tx = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if (udp_tx != INVALID_SOCKET) {
    BOOL bcast = TRUE;
    ::setsockopt(udp_tx, SOL_SOCKET, SO_BROADCAST,
                 reinterpret_cast<const char*>(&bcast), sizeof(bcast));
  }

  StartBleWakeWatcher(st);

  auto close_listening = [&]() {
    if (tcp_listen != INVALID_SOCKET) {
      ::closesocket(tcp_listen);
      tcp_listen = INVALID_SOCKET;
    }
    if (udp_listen != INVALID_SOCKET) {
      ::closesocket(udp_listen);
      udp_listen = INVALID_SOCKET;
    }
    if (udp_tx != INVALID_SOCKET) {
      ::closesocket(udp_tx);
      udp_tx = INVALID_SOCKET;
    }
  };

  auto handoff_and_relay = [&](SOCKET client, const ParsedHttpRequest& req) {
    bool expected = false;
    if (!st.handoff_started.compare_exchange_strong(expected, true)) {
      SendHttpJson(client, 503, "Service Unavailable",
                   "{\"error\":\"Waking Tap Send\"}");
      ::closesocket(client);
      return;
    }
    StopBleWatcher(st);
    close_listening();
    RemoveTrayIcon(st);
    LaunchGuiExe(st, true);
    const std::string forward = BuildLoopbackForwardRequest(req);
    if (!RelayRequestToGuiLoopback(cfg.http_port, forward, client)) {
      SendHttpJson(client, 503, "Service Unavailable",
                   "{\"error\":\"Tap Send starting\"}");
    }
    ::closesocket(client);
    RequestQuit(st);
  };

  std::map<std::string, ULONGLONG> last_reply_ms;
  ULONGLONG last_beacon_ms = 0;
  ULONGLONG last_cfg_check_ms = ::GetTickCount64();
  ULONGLONG last_rebind_ms = last_cfg_check_ms;
  std::set<std::string> local_ips;
  std::vector<uint32_t> bcast_targets;
  RefreshNetworkAddresses(local_ips, bcast_targets);

  WSAEVENT tcp_event = WSA_INVALID_EVENT;
  WSAEVENT udp_event = WSA_INVALID_EVENT;
  auto attach_events = [&]() {
    if (tcp_listen != INVALID_SOCKET && tcp_event == WSA_INVALID_EVENT) {
      tcp_event = ::WSACreateEvent();
      if (tcp_event != WSA_INVALID_EVENT) {
        ::WSAEventSelect(tcp_listen, tcp_event, FD_ACCEPT);
      }
    }
    if (udp_listen != INVALID_SOCKET && udp_event == WSA_INVALID_EVENT) {
      udp_event = ::WSACreateEvent();
      if (udp_event != WSA_INVALID_EVENT) {
        ::WSAEventSelect(udp_listen, udp_event, FD_READ);
      }
    }
  };
  auto close_events = [&]() {
    if (tcp_event != WSA_INVALID_EVENT) {
      ::WSACloseEvent(tcp_event);
      tcp_event = WSA_INVALID_EVENT;
    }
    if (udp_event != WSA_INVALID_EVENT) {
      ::WSACloseEvent(udp_event);
      udp_event = WSA_INVALID_EVENT;
    }
  };
  attach_events();

  auto send_beacon = [&](const sockaddr_in* target, bool is_reply) {
    if (udp_tx == INVALID_SOCKET || cfg.device_id.empty()) return;
    const std::string payload = BuildBeaconJson(cfg, is_reply);
    if (target) {
      sockaddr_in dst = *target;
      dst.sin_port = htons(static_cast<u_short>(cfg.beacon_port));
      ::sendto(udp_tx, payload.data(), static_cast<int>(payload.size()), 0,
               reinterpret_cast<const sockaddr*>(&dst), sizeof(dst));
    } else {
      for (uint32_t ip_n : bcast_targets) {
        sockaddr_in dst{};
        dst.sin_family = AF_INET;
        dst.sin_port = htons(static_cast<u_short>(cfg.beacon_port));
        dst.sin_addr.s_addr = ip_n;
        ::sendto(udp_tx, payload.data(), static_cast<int>(payload.size()), 0,
                 reinterpret_cast<const sockaddr*>(&dst), sizeof(dst));
      }
    }
  };

  while (!st.exiting.load()) {
    const ULONGLONG now = ::GetTickCount64();
    if (now - last_cfg_check_ms >= 5000) {
      last_cfg_check_ms = now;
      LoadSettingsIfChanged(st, false);
      {
        std::lock_guard<std::mutex> lock(st.cfg_mutex);
        cfg = st.cfg;
      }
      RefreshNetworkAddresses(local_ips, bcast_targets);
    }

    if ((tcp_listen == INVALID_SOCKET || udp_listen == INVALID_SOCKET) &&
        (now - last_rebind_ms >= 5000)) {
      last_rebind_ms = now;
      if (tcp_listen == INVALID_SOCKET) {
        tcp_listen = ::socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (tcp_listen != INVALID_SOCKET) {
          BOOL excl = TRUE;
          ::setsockopt(tcp_listen, SOL_SOCKET, SO_EXCLUSIVEADDRUSE,
                       reinterpret_cast<const char*>(&excl), sizeof(excl));
          sockaddr_in sin{};
          sin.sin_family = AF_INET;
          sin.sin_addr.s_addr = INADDR_ANY;
          sin.sin_port = htons(static_cast<u_short>(cfg.http_port));
          if (::bind(tcp_listen, reinterpret_cast<sockaddr*>(&sin), sizeof(sin)) != 0 ||
              ::listen(tcp_listen, 16) != 0) {
            ::closesocket(tcp_listen);
            tcp_listen = INVALID_SOCKET;
          }
        }
      }
      if (udp_listen == INVALID_SOCKET) {
        udp_listen = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (udp_listen != INVALID_SOCKET) {
          BOOL reuse = TRUE;
          ::setsockopt(udp_listen, SOL_SOCKET, SO_REUSEADDR,
                       reinterpret_cast<const char*>(&reuse), sizeof(reuse));
          sockaddr_in sin{};
          sin.sin_family = AF_INET;
          sin.sin_addr.s_addr = INADDR_ANY;
          sin.sin_port = htons(static_cast<u_short>(cfg.beacon_port));
          if (::bind(udp_listen, reinterpret_cast<sockaddr*>(&sin), sizeof(sin)) != 0) {
            ::closesocket(udp_listen);
            udp_listen = INVALID_SOCKET;
          }
        }
      }
      attach_events();
    }

    if (now - last_beacon_ms >= 5000) {
      last_beacon_ms = now;
      send_beacon(nullptr, false);
    }

    HANDLE wait_handles[3]{};
    DWORD handle_count = 0;
    const DWORD stop_idx = st.h_stop ? handle_count : MAXDWORD;
    if (st.h_stop) wait_handles[handle_count++] = st.h_stop;
    const DWORD tcp_idx = tcp_event != WSA_INVALID_EVENT ? handle_count : MAXDWORD;
    if (tcp_event != WSA_INVALID_EVENT) wait_handles[handle_count++] = tcp_event;
    const DWORD udp_idx = udp_event != WSA_INVALID_EVENT ? handle_count : MAXDWORD;
    if (udp_event != WSA_INVALID_EVENT) wait_handles[handle_count++] = udp_event;

    const ULONGLONG next_beacon_wait =
        (now - last_beacon_ms >= 5000) ? 0 : (5000 - (now - last_beacon_ms));
    const ULONGLONG next_cfg_wait =
        (now - last_cfg_check_ms >= 5000) ? 0 : (5000 - (now - last_cfg_check_ms));
    DWORD wait_ms = static_cast<DWORD>(std::min<ULONGLONG>(next_beacon_wait, next_cfg_wait));
    if (wait_ms < 50) wait_ms = 50;

    if (handle_count == 0) {
      ::Sleep(wait_ms);
      continue;
    }

    const DWORD wrc = ::WSAWaitForMultipleEvents(
        handle_count, wait_handles, FALSE, wait_ms, FALSE);
    if (st.exiting.load() || wrc == WSA_WAIT_FAILED) break;
    if (wrc == WSA_WAIT_TIMEOUT) continue;
    const DWORD signaled = wrc - WSA_WAIT_EVENT_0;
    if (signaled == stop_idx) break;

    bool udp_ready = false;
    bool tcp_ready = false;
    if (udp_idx != MAXDWORD &&
        ::WaitForSingleObject(udp_event, 0) == WAIT_OBJECT_0) {
      ::WSAResetEvent(udp_event);
      udp_ready = true;
    }
    if (tcp_idx != MAXDWORD &&
        ::WaitForSingleObject(tcp_event, 0) == WAIT_OBJECT_0) {
      ::WSAResetEvent(tcp_event);
      tcp_ready = true;
    }

    if (udp_ready && udp_listen != INVALID_SOCKET) {
      char buf[2048];
      sockaddr_in from{};
      int from_len = sizeof(from);
      const int n = ::recvfrom(udp_listen, buf, sizeof(buf) - 1, 0,
                               reinterpret_cast<sockaddr*>(&from), &from_len);
      if (n > 0) {
        buf[n] = '\0';
        char ip[INET_ADDRSTRLEN]{};
        if (::inet_ntop(AF_INET, &from.sin_addr, ip, sizeof(ip)) &&
            local_ips.find(ip) == local_ips.end()) {
          const auto m = ParseFlatJsonObject(std::string(buf, static_cast<size_t>(n)));
          const std::string type = LookupMap(m, "type");
          const std::string id = LookupMap(m, "id");
          const bool is_beacon =
              (type == "tapsend_beacon" || type == "taptosend_beacon" ||
               type == "aarutalks_beacon" || type == "landrop_beacon");
          if (is_beacon && !id.empty() && id != cfg.device_id &&
              LookupMap(m, "reply") != "true") {
            const ULONGLONG prev = last_reply_ms[ip];
            if (now - prev >= 5000) {
              last_reply_ms[ip] = now;
              if (last_reply_ms.size() > 256) last_reply_ms.clear();
              send_beacon(&from, true);
            }
          }
        }
      }
    }

    if (tcp_ready && tcp_listen != INVALID_SOCKET) {
      sockaddr_in from{};
      int from_len = sizeof(from);
      SOCKET client = ::accept(tcp_listen, reinterpret_cast<sockaddr*>(&from),
                               &from_len);
      if (client == INVALID_SOCKET) continue;
      ::WSAEventSelect(client, nullptr, 0);
      u_long blocking = 0;
      ::ioctlsocket(client, FIONBIO, &blocking);

      ParsedHttpRequest req;
      if (!ReadHttpRequest(client, req)) {
        ::closesocket(client);
        continue;
      }

      // Reject cross-origin browser requests to prevent LAN CSRF against tray control endpoints.
      {
        const std::string lower_hdr = ToLowerAscii(req.raw_headers);
        const size_t op = lower_hdr.find("\r\norigin:");
        if (op != std::string::npos) {
          size_t v = op + 9;
          while (v < lower_hdr.size() && (lower_hdr[v] == ' ' || lower_hdr[v] == '\t')) ++v;
          if (v < lower_hdr.size() && lower_hdr[v] != '\r' && lower_hdr[v] != '\n') {
            SendHttpJson(client, 403, "Forbidden", "{\"error\":\"Cross-origin blocked\"}");
            ::closesocket(client);
            continue;
          }
        }
      }

      if (req.path == "/api/info" && req.method == "GET") {
        const std::string body =
            "{\"id\":\"" + JsonEscape(cfg.device_id) + "\",\"name\":\"" +
            JsonEscape(cfg.device_name) +
            "\",\"platform\":\"windows\",\"autoAcceptFiles\":" +
            (cfg.auto_accept_files ? "true" : "false") +
            ",\"autoAnswerCalls\":" +
            (cfg.auto_answer_calls ? "true" : "false") +
            ",\"version\":\"" + kAppVersion + "\"}";
        SendHttpJson(client, 200, "OK", body);
        ::closesocket(client);
        continue;
      }

      if (req.path == "/api/resume_check" && req.method == "GET") {
        const std::string mid = ExtractQueryParam(req.query, "messageId");
        const std::string fname = ExtractQueryParam(req.query, "fileName");
        if (HasPartialCacheFile(cfg, mid, fname)) {
          handoff_and_relay(client, req);
          break;
        }
        SendHttpJson(client, 200, "OK", "{\"offset\":0}");
        ::closesocket(client);
        continue;
      }

      if (req.too_large) {
        if (req.path == "/api/upload") {
          SendHttpJson(client, 503, "Service Unavailable",
                       "{\"error\":\"Waking Tap Send\"}");
          ::closesocket(client);
          bool expected = false;
          if (st.handoff_started.compare_exchange_strong(expected, true)) {
            StopBleWatcher(st);
            close_listening();
            RemoveTrayIcon(st);
            LaunchGuiExe(st, false);
            RequestQuit(st);
            break;
          }
        } else {
          SendHttpJson(client, 413, "Payload Too Large",
                       "{\"error\":\"Payload too large\"}");
          ::closesocket(client);
        }
        continue;
      }

      if (req.path == "/api/message" && req.method == "POST") {
        const auto m = ParseFlatJsonObject(req.body);
        const std::string sid = LookupMap(m, "senderId");
        if (sid.empty() || sid == cfg.device_id) {
          SendHttpJson(client, 400, "Bad Request",
                       "{\"error\":\"Invalid senderId\"}");
          ::closesocket(client);
          continue;
        }
        const std::string id = LookupMap(m, "id");
        const std::string sname = LookupMap(m, "senderName", "Peer");
        const std::string content = LookupMap(m, "content");
        const uint64_t ts = static_cast<uint64_t>(
            std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::system_clock::now().time_since_epoch())
                .count());
        const std::string rec =
            "{\"kind\":\"message\",\"id\":\"" + JsonEscape(id) +
            "\",\"senderId\":\"" + JsonEscape(sid) + "\",\"senderName\":\"" +
            JsonEscape(sname) + "\",\"content\":\"" + JsonEscape(content) +
            "\",\"tsMs\":" + std::to_string(ts) + "}";
        AppendInboxJsonLine(st, rec);
        const std::string payload = "{\"peerId\":\"" + JsonEscape(sid) + "\"}";
        const std::wstring tag = L"ts_msg_" + Utf8ToWide(sid).substr(0, 48);
        ShowTrayToast(st, tag, sname, content.empty() ? "New message" : content,
                      payload, false, false);
        SendHttpJson(client, 200, "OK",
                     "{\"status\":\"delivered\",\"id\":\"" + JsonEscape(id) +
                         "\"}");
        ::closesocket(client);
        continue;
      }

      if (req.path == "/api/receipt" && req.method == "POST") {
        const auto m = ParseFlatJsonObject(req.body);
        const std::string rid = LookupMap(m, "readerId");
        std::string ids_raw = LookupMap(m, "messageIds", "[]");
        ids_raw.erase(std::remove_if(ids_raw.begin(), ids_raw.end(),
                                     [](unsigned char c) { return c == '\r' || c == '\n'; }),
                      ids_raw.end());
        size_t check_pos = 0;
        if (!rid.empty() && !ids_raw.empty() && ids_raw[0] == '[' &&
            SkipJsonValue(ids_raw, check_pos) && check_pos == ids_raw.size()) {
          AppendInboxJsonLine(st, "{\"kind\":\"receipt\",\"readerId\":\"" +
                                      JsonEscape(rid) + "\",\"messageIds\":" +
                                      ids_raw + "}");
        }
        SendHttpJson(client, 200, "OK", "{\"status\":\"ok\"}");
        ::closesocket(client);
        continue;
      }

      if (req.path == "/api/delete_message" && req.method == "POST") {
        const auto m = ParseFlatJsonObject(req.body);
        const std::string mid = LookupMap(m, "messageId");
        const std::string sid = LookupMap(m, "senderId");
        if (!mid.empty() && !sid.empty()) {
          AppendInboxJsonLine(st, "{\"kind\":\"delete\",\"messageId\":\"" +
                                      JsonEscape(mid) + "\",\"senderId\":\"" +
                                      JsonEscape(sid) + "\"}");
        }
        SendHttpJson(client, 200, "OK", "{\"status\":\"ok\"}");
        ::closesocket(client);
        continue;
      }

      if (req.path == "/api/cancel_transfer" && req.method == "POST") {
        const auto m = ParseFlatJsonObject(req.body);
        const std::string mid = LookupMap(m, "messageId");
        const std::string sid = LookupMap(m, "senderId");
        const std::string fname = LookupMap(m, "fileName");
        const bool discard = LookupMap(m, "discardCache") == "true";
        if (discard && !mid.empty()) {
          DeleteMatchingCacheFiles(cfg, mid, fname);
        }
        if (!mid.empty()) {
          AppendInboxJsonLine(st, "{\"kind\":\"cancel\",\"messageId\":\"" +
                                      JsonEscape(mid) + "\",\"senderId\":\"" +
                                      JsonEscape(sid) + "\",\"fileName\":\"" +
                                      JsonEscape(fname) + "\",\"discardCache\":" +
                                      (discard ? "true" : "false") + "}");
        }
        SendHttpJson(client, 200, "OK",
                     discard ? "{\"status\":\"cancelled\",\"cacheDiscarded\":true}"
                             : "{\"status\":\"cancelled\"}");
        ::closesocket(client);
        continue;
      }

      if (req.path == "/api/typing" && req.method == "POST") {
        SendHttpJson(client, 200, "OK", "{\"status\":\"ok\"}");
        ::closesocket(client);
        continue;
      }

      if (req.path == "/api/call" && req.method == "POST") {
        const auto m = ParseFlatJsonObject(req.body);
        const std::string action = LookupMap(m, "action");
        if (action == "offer") {
          const std::string caller = LookupMap(m, "callerName", "Tap Send Peer");
          const std::string cid = LookupMap(m, "callerId");
          const bool is_video = LookupMap(m, "isVideo") == "true";
          const std::string payload = "{\"peerId\":\"" + JsonEscape(cid) + "\"}";
          ShowTrayToast(st, L"ts_call_incoming",
                        is_video ? "Incoming Video Call" : "Incoming Voice Call",
                        caller + " is calling you on Tap Send", payload, true,
                        false);
          handoff_and_relay(client, req);
          break;
        }
        SendHttpJson(client, 200, "OK",
                     "{\"status\":\"received\",\"autoAnswered\":false}");
        ::closesocket(client);
        continue;
      }

      if (req.path == "/api/file_request" && req.method == "POST") {
        const auto m = ParseFlatJsonObject(req.body);
        const std::string sname = LookupMap(m, "senderName", "Peer");
        const std::string sid = LookupMap(m, "senderId");
        const std::string fname = SanitizeFileName(LookupMap(m, "fileName", "file"));
        const std::string payload = "{\"peerId\":\"" + JsonEscape(sid) + "\"}";
        ShowTrayToast(st, L"ts_file_incoming", "Incoming File",
                      sname + " wants to send " + fname, payload, false, false);
        handoff_and_relay(client, req);
        break;
      }

      SendHttpJson(client, 404, "Not Found", "{\"error\":\"Not Found\"}");
      ::closesocket(client);
    }
  }

  StopBleWatcher(st);
  close_events();
  close_listening();
  ::WSACleanup();
}

void ShowContextMenu(DaemonState& st) {
  HMENU menu = ::CreatePopupMenu();
  if (!menu) return;
  ::AppendMenuW(menu, MF_STRING, kCmdTrayOpen, L"Open Tap Send");
  ::SetMenuDefaultItem(menu, static_cast<UINT>(kCmdTrayOpen), FALSE);
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kCmdTrayQuit, L"Quit Tap Send");

  POINT pt{};
  ::GetCursorPos(&pt);
  ::SetForegroundWindow(st.hwnd);
  const UINT cmd = ::TrackPopupMenu(
      menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY, pt.x, pt.y, 0,
      st.hwnd, nullptr);
  ::PostMessageW(st.hwnd, WM_NULL, 0, 0);
  ::DestroyMenu(menu);

  if (cmd == kCmdTrayOpen) {
    if (LaunchGuiExe(st, false)) {
      RemoveTrayIcon(st);
    }
  } else if (cmd == kCmdTrayQuit) {
    RequestQuit(st);
  }
}

LRESULT CALLBACK TrayWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  DaemonState* st = g_state;
  if (st && st->taskbar_created_msg != 0 && msg == st->taskbar_created_msg) {
    st->tray_added = false;
    AddTrayIcon(*st);
    return 0;
  }
  switch (msg) {
    case kTrayMsg: {
      const UINT evt = LOWORD(lp);
      if (evt == WM_LBUTTONUP || evt == WM_LBUTTONDBLCLK || evt == NIN_SELECT ||
          evt == NIN_KEYSELECT) {
        if (st && LaunchGuiExe(*st, false)) {
          RemoveTrayIcon(*st);
        }
        return 0;
      }
      if (evt == WM_RBUTTONUP || evt == WM_CONTEXTMENU) {
        if (st) ShowContextMenu(*st);
        return 0;
      }
      break;
    }
    case WM_CLOSE:
      if (st) {
        st->exiting.store(true);
        if (st->h_stop) ::SetEvent(st->h_stop);
        RemoveTrayIcon(*st);
      }
      ::DestroyWindow(hwnd);
      return 0;
    case WM_DESTROY:
      ::PostQuitMessage(0);
      return 0;
  }
  return ::DefWindowProcW(hwnd, msg, wp, lp);
}

DWORD ParseWaitPid(const std::wstring& cmd_line) {
  const std::wstring lower = ToLowerWide(cmd_line);
  const std::wstring flag = L"--wait-pid ";
  const size_t pos = lower.find(flag);
  if (pos == std::wstring::npos) return 0;
  return static_cast<DWORD>(
      std::wcstoul(cmd_line.c_str() + pos + flag.size(), nullptr, 10));
}

std::wstring GetAppDataFolder() {
  PWSTR raw = nullptr;
  std::wstring out;
  if (SUCCEEDED(::SHGetKnownFolderPath(FOLDERID_RoamingAppData, 0, nullptr, &raw)) &&
      raw != nullptr) {
    out = std::wstring(raw) + L"\\com.tapsend.app\\Tap Send";
    ::CoTaskMemFree(raw);
  }
  return out;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE,
                      _In_ wchar_t* command_line, _In_ int) {
  ::SetCurrentProcessExplicitAppUserModelID(kAppUserModelId);
  const std::wstring raw_cmd = command_line ? std::wstring(command_line) : L"";
  const std::wstring lower_cmd = ToLowerWide(raw_cmd);
  const bool show_hint = lower_cmd.find(L"--show-hint") != std::wstring::npos;
  const DWORD wait_pid = ParseWaitPid(raw_cmd);

  // If the full GUI is exiting right now, wait cleanly until its ports close.
  if (wait_pid != 0) {
    HANDLE hProc = ::OpenProcess(SYNCHRONIZE, FALSE, wait_pid);
    if (hProc != nullptr) {
      ::WaitForSingleObject(hProc, 5000);
      ::CloseHandle(hProc);
    }
  }

  HANDLE hMutex = ::CreateMutexW(nullptr, TRUE, kTapSendTrayMutex);
  if (hMutex == nullptr || ::GetLastError() == ERROR_ALREADY_EXISTS) {
    if (hMutex) ::CloseHandle(hMutex);
    return EXIT_SUCCESS;
  }

  // If the full GUI is already open, do not stay resident alongside it.
  HANDLE hGui = ::OpenMutexW(SYNCHRONIZE, FALSE, kTapSendGuiMutex);
  if (hGui != nullptr) {
    ::CloseHandle(hGui);
    ::ReleaseMutex(hMutex);
    ::CloseHandle(hMutex);
    return EXIT_SUCCESS;
  }

  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  DaemonState st;
  g_state = &st;
  st.h_mutex = hMutex;
  st.h_stop = ::CreateEventW(nullptr, TRUE, FALSE, kTapSendTrayStopEvent);
  if (st.h_stop) ::ResetEvent(st.h_stop);
  st.exe_dir = TrayGetCurrentExeDir();
  st.logo_path = st.exe_dir + L"\\data\\flutter_assets\\assets\\images\\app_logo.png";
  st.app_data_dir = GetAppDataFolder();
  st.prefs_path = st.app_data_dir + L"\\shared_preferences.json";
  st.inbox_path = st.app_data_dir + L"\\tray_inbox.jsonl";
  st.hint_flag_path = st.app_data_dir + L"\\.tray_hint_shown";
  st.taskbar_created_msg = ::RegisterWindowMessageW(L"TaskbarCreated");

  WNDCLASSW wc{};
  wc.lpfnWndProc = TrayWndProc;
  wc.hInstance = instance;
  wc.lpszClassName = kTapSendTrayWindowClass;
  ::RegisterClassW(&wc);

  st.hwnd = ::CreateWindowExW(0, kTapSendTrayWindowClass, L"Tap Send Tray", 0,
                              0, 0, 0, 0, nullptr, nullptr, instance, nullptr);
  if (!st.hwnd) {
    if (st.h_stop) ::CloseHandle(st.h_stop);
    ::CoUninitialize();
    ::ReleaseMutex(hMutex);
    ::CloseHandle(hMutex);
    return EXIT_FAILURE;
  }

  AddTrayIcon(st);
  if (show_hint &&
      ::GetFileAttributesW(st.hint_flag_path.c_str()) == INVALID_FILE_ATTRIBUTES) {
    ::CreateDirectoryW(st.app_data_dir.c_str(), nullptr);
    HANDLE hf = ::CreateFileW(st.hint_flag_path.c_str(), GENERIC_WRITE, 0,
                              nullptr, CREATE_NEW, FILE_ATTRIBUTE_HIDDEN, nullptr);
    if (hf != INVALID_HANDLE_VALUE) ::CloseHandle(hf);
    ShowTrayToast(
        st, L"ts_tray_bg", "Tap Send is running in the background",
        "Using ultra-low RAM & 0 MB GPU. Click the tray icon or any notification to open.",
        "", false, true);
  }

  st.net_thread = std::thread([&st]() { RunNetworkLoop(st); });

  // Pump Win32 tray messages AND stop event cleanly without busy polling.
  while (!st.exiting.load()) {
    const DWORD wait_rc = ::MsgWaitForMultipleObjects(
        st.h_stop ? 1 : 0, st.h_stop ? &st.h_stop : nullptr, FALSE, INFINITE,
        QS_ALLINPUT);
    if (wait_rc == WAIT_OBJECT_0 && st.h_stop) {
      st.exiting.store(true);
      break;
    }
    MSG msg{};
    while (::PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
      if (msg.message == WM_QUIT) {
        st.exiting.store(true);
        break;
      }
      ::TranslateMessage(&msg);
      ::DispatchMessageW(&msg);
    }
  }

  RemoveTrayIcon(st);
  if (st.net_thread.joinable()) {
    st.net_thread.join();
  }
  if (st.hwnd && ::IsWindow(st.hwnd)) {
    ::DestroyWindow(st.hwnd);
    st.hwnd = nullptr;
  }
  if (st.h_stop) ::CloseHandle(st.h_stop);
  g_state = nullptr;
  ::CoUninitialize();
  ::ReleaseMutex(hMutex);
  ::CloseHandle(hMutex);
  return EXIT_SUCCESS;
}
