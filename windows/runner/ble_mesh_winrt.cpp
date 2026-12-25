#include "ble_mesh_winrt.h"

#include <bcrypt.h>

#include <flutter/event_stream_handler_functions.h>
#include <flutter/standard_method_codec.h>

#include <winrt/Windows.Devices.Bluetooth.Advertisement.h>
#include <winrt/Windows.Devices.Bluetooth.GenericAttributeProfile.h>
#include <winrt/Windows.Devices.Bluetooth.h>
#include <winrt/Windows.Devices.Radios.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Storage.Streams.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <deque>
#include <map>
#include <mutex>
#include <set>
#include <sstream>
#include <thread>

namespace {

using namespace winrt;
using namespace winrt::Windows::Devices::Bluetooth;
using namespace winrt::Windows::Devices::Bluetooth::Advertisement;
using namespace winrt::Windows::Devices::Bluetooth::GenericAttributeProfile;
using namespace winrt::Windows::Devices::Radios;
using namespace winrt::Windows::Foundation;
using namespace winrt::Windows::Storage::Streams;

// Matches Android BleMeshManager.kt and iOS BleMeshManager.swift exactly.
constexpr guid kServiceUuid{
    0xD52C7A10, 0x4E31, 0x4B8F, {0x9A, 0x4D, 0x7F, 0x1E, 0x2B, 0x3C, 0x4D, 0x5E}};
constexpr guid kCharacteristicUuid{
    0xD52C7A11, 0x4E31, 0x4B8F, {0x9A, 0x4D, 0x7F, 0x1E, 0x2B, 0x3C, 0x4D, 0x5E}};

constexpr uint16_t kWakeManufacturerId = 0x5453;  // "TS"
constexpr uint8_t kWakeMagicT = 0x54;             // 'T'
constexpr uint8_t kWakeMagicW = 0x57;             // 'W'

constexpr size_t kMaxFrameBytes = 65536;
constexpr size_t kMaxConnections = 8;

bool ComputeSha256Prefix8(const std::string& input, uint8_t out[8]) {
  BCRYPT_ALG_HANDLE alg = nullptr;
  BCRYPT_HASH_HANDLE hash = nullptr;
  bool ok = false;
  if (BCryptOpenAlgorithmProvider(&alg, BCRYPT_SHA256_ALGORITHM, nullptr, 0) == 0) {
    DWORD hash_len = 0;
    DWORD data_len = 0;
    if (BCryptGetProperty(alg, BCRYPT_HASH_LENGTH, reinterpret_cast<PUCHAR>(&hash_len),
                          sizeof(hash_len), &data_len, 0) == 0 &&
        hash_len >= 8) {
      std::vector<uint8_t> digest(hash_len, 0);
      if (BCryptCreateHash(alg, &hash, nullptr, 0, nullptr, 0, 0) == 0) {
        auto* raw = reinterpret_cast<PUCHAR>(const_cast<char*>(input.data()));
        const ULONG size = static_cast<ULONG>(input.size());
        if (BCryptHashData(hash, raw, size, 0) == 0 &&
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

void ParseIpv4Bytes(const std::string& ip, uint8_t out[4]) {
  out[0] = out[1] = out[2] = out[3] = 0;
  int octet_idx = 0;
  unsigned int val = 0;
  bool has_digit = false;
  for (size_t i = 0; i <= ip.size(); ++i) {
    const char ch = (i < ip.size()) ? ip[i] : '.';
    if (ch >= '0' && ch <= '9') {
      val = val * 10u + static_cast<unsigned int>(ch - '0');
      if (val > 255u) {
        out[0] = out[1] = out[2] = out[3] = 0;
        return;
      }
      has_digit = true;
    } else if (ch == '.') {
      if (!has_digit || octet_idx >= 4) {
        out[0] = out[1] = out[2] = out[3] = 0;
        return;
      }
      out[octet_idx++] = static_cast<uint8_t>(val);
      val = 0;
      has_digit = false;
    } else {
      out[0] = out[1] = out[2] = out[3] = 0;
      return;
    }
  }
  if (octet_idx != 4) {
    out[0] = out[1] = out[2] = out[3] = 0;
  }
}

std::string TrimAscii(const std::string& s) {
  size_t start = 0;
  while (start < s.size() && (s[start] == ' ' || s[start] == '\t' || s[start] == '\r' || s[start] == '\n')) {
    ++start;
  }
  size_t end = s.size();
  while (end > start && (s[end - 1] == ' ' || s[end - 1] == '\t' || s[end - 1] == '\r' || s[end - 1] == '\n')) {
    --end;
  }
  return s.substr(start, end - start);
}

std::string FormatBtAddress(uint64_t addr) {
  char buf[32];
  std::snprintf(buf, sizeof(buf), "%02llX:%02llX:%02llX:%02llX:%02llX:%02llX",
                static_cast<unsigned long long>((addr >> 40) & 0xFF),
                static_cast<unsigned long long>((addr >> 32) & 0xFF),
                static_cast<unsigned long long>((addr >> 24) & 0xFF),
                static_cast<unsigned long long>((addr >> 16) & 0xFF),
                static_cast<unsigned long long>((addr >> 8) & 0xFF),
                static_cast<unsigned long long>(addr & 0xFF));
  return std::string(buf);
}

std::string WideToUtf8(winrt::hstring const& h) {
  if (h.empty()) return {};
  int len = WideCharToMultiByte(CP_UTF8, 0, h.c_str(), -1, nullptr, 0, nullptr, nullptr);
  if (len <= 1) return {};
  std::string out(static_cast<size_t>(len - 1), '\0');
  WideCharToMultiByte(CP_UTF8, 0, h.c_str(), -1, out.data(), len, nullptr, nullptr);
  return out;
}

std::vector<uint8_t> BufferToBytes(IBuffer const& buffer) {
  std::vector<uint8_t> bytes;
  if (!buffer) return bytes;
  uint32_t len = buffer.Length();
  if (len == 0) return bytes;
  bytes.resize(len);
  DataReader reader = DataReader::FromBuffer(buffer);
  reader.ReadBytes(bytes);
  return bytes;
}

IBuffer BytesToBuffer(const std::vector<uint8_t>& bytes) {
  DataWriter writer;
  writer.WriteBytes(bytes);
  return writer.DetachBuffer();
}

}  // namespace

struct BleMeshWinrt::Impl : public std::enable_shared_from_this<BleMeshWinrt::Impl> {
  HWND hwnd = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> method_channel;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> event_channel;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> event_sink;

  std::mutex ui_mutex;
  std::deque<std::function<void()>> ui_queue;

  std::mutex state_mutex;
  std::atomic<bool> disposed{false};
  std::atomic<bool> mesh_active{false};
  std::atomic<bool> call_quiet{false};
  std::string power_mode = "auto";
  std::vector<uint8_t> my_peer_id_bytes;

  BluetoothAdapter adapter{nullptr};
  Radio bt_radio{nullptr};
  event_token radio_state_token{};
  bool has_radio_token = false;

  BluetoothLEAdvertisementWatcher watcher{nullptr};
  event_token watcher_received_token{};
  event_token watcher_stopped_token{};
  bool has_watcher_tokens = false;

  GattServiceProvider service_provider{nullptr};
  GattLocalCharacteristic local_char{nullptr};
  event_token write_req_token{};
  event_token subscribed_token{};
  event_token adv_status_token{};
  bool has_local_char_tokens = false;
  bool has_adv_token = false;
  std::atomic<bool> advertising_active{false};

  std::mutex wake_mutex;
  BluetoothLEAdvertisementPublisher wake_publisher{nullptr};
  uint64_t wake_gen = 0;
  std::atomic<uint32_t> wake_nonce{1};

  struct CentralLink {
    BluetoothLEDevice device{nullptr};
    GattDeviceService service{nullptr};
    GattCharacteristic characteristic{nullptr};
    GattSession session{nullptr};
    event_token value_changed_token{};
    event_token conn_status_token{};
    event_token pdu_changed_token{};
    bool has_value_token = false;
    bool has_conn_token = false;
    bool has_pdu_token = false;
    int mtu = 23;
    int rssi = -60;
    bool ready = false;
    std::mutex tx_mutex;
    std::deque<std::vector<uint8_t>> tx_queue;
    bool tx_busy = false;
  };

  struct PeripheralClient {
    GattSubscribedClient client{nullptr};
    GattSession session{nullptr};
    event_token pdu_changed_token{};
    bool has_pdu_token = false;
    int mtu = 23;
    std::mutex tx_mutex;
    std::deque<std::vector<uint8_t>> tx_queue;
    bool tx_busy = false;
  };

  std::map<std::string, std::shared_ptr<CentralLink>> central_links;
  std::set<std::string> connecting_addrs;
  std::map<std::string, std::shared_ptr<PeripheralClient>> peripheral_clients;
  std::map<std::string, std::string> device_id_to_key;

  void PostToUi(std::function<void()> fn) {
    if (disposed.load()) return;
    {
      std::lock_guard<std::mutex> lock(ui_mutex);
      ui_queue.push_back(std::move(fn));
    }
    if (hwnd != nullptr) {
      PostMessageW(hwnd, kBleMeshEventWindowMessage, 0, 0);
    }
  }

  void EmitEvent(flutter::EncodableMap map) {
    auto self = weak_from_this();
    PostToUi([self, m = std::move(map)]() {
      auto s = self.lock();
      if (!s || s->disposed.load() || !s->event_sink) return;
      s->event_sink->Success(flutter::EncodableValue(m));
    });
  }

  void EmitState(const std::string& state) {
    flutter::EncodableMap m;
    m[flutter::EncodableValue("event")] = flutter::EncodableValue("stateChanged");
    m[flutter::EncodableValue("state")] = flutter::EncodableValue(state);
    EmitEvent(std::move(m));
  }

  void EmitPeerConnected(const std::string& addr, int rssi, int mtu) {
    flutter::EncodableMap m;
    m[flutter::EncodableValue("event")] = flutter::EncodableValue("peerConnected");
    m[flutter::EncodableValue("peerAddress")] = flutter::EncodableValue(addr);
    m[flutter::EncodableValue("rssi")] = flutter::EncodableValue(rssi);
    m[flutter::EncodableValue("mtu")] = flutter::EncodableValue((std::max)(23, mtu));
    EmitEvent(std::move(m));
  }

  void EmitMtuChanged(const std::string& addr, int mtu) {
    flutter::EncodableMap m;
    m[flutter::EncodableValue("event")] = flutter::EncodableValue("mtuChanged");
    m[flutter::EncodableValue("peerAddress")] = flutter::EncodableValue(addr);
    m[flutter::EncodableValue("mtu")] = flutter::EncodableValue((std::max)(23, mtu));
    EmitEvent(std::move(m));
  }

  void EmitPeerDisconnected(const std::string& addr) {
    flutter::EncodableMap m;
    m[flutter::EncodableValue("event")] = flutter::EncodableValue("peerDisconnected");
    m[flutter::EncodableValue("peerAddress")] = flutter::EncodableValue(addr);
    EmitEvent(std::move(m));
  }

  void EmitPacketReceived(const std::string& addr, const std::vector<uint8_t>& bytes) {
    flutter::EncodableMap m;
    m[flutter::EncodableValue("event")] = flutter::EncodableValue("packetReceived");
    m[flutter::EncodableValue("peerAddress")] = flutter::EncodableValue(addr);
    m[flutter::EncodableValue("data")] = flutter::EncodableValue(bytes);
    EmitEvent(std::move(m));
  }

  static std::vector<uint8_t> DecodeHex8(const std::string& hex) {
    if (hex.size() < 16) return {};
    std::vector<uint8_t> out;
    out.reserve(8);
    for (size_t i = 0; i < 8; ++i) {
      unsigned int byte = 0;
      std::istringstream iss(hex.substr(i * 2, 2));
      if (!(iss >> std::hex >> byte)) return {};
      out.push_back(static_cast<uint8_t>(byte & 0xFF));
    }
    return out;
  }

  std::string QueryAdapterStatusSync() {
    try {
      auto default_adapter = BluetoothAdapter::GetDefaultAsync().get();
      if (!default_adapter || !default_adapter.IsLowEnergySupported()) {
        return "unsupported";
      }
      Radio radio = default_adapter.GetRadioAsync().get();
      {
        std::lock_guard<std::mutex> lock(state_mutex);
        adapter = default_adapter;
        if (radio && !has_radio_token) {
          bt_radio = radio;
          auto weak = weak_from_this();
          radio_state_token = bt_radio.StateChanged([weak](Radio const& sender, IInspectable const&) {
            auto self = weak.lock();
            if (!self || self->disposed.load()) return;
            RadioState st = sender.State();
            if (st == RadioState::On) {
              self->EmitState("poweredOn");
              if (self->mesh_active.load()) {
                self->StartRolesAsync();
              }
            } else {
              self->StopRoles();
              self->EmitState("poweredOff");
            }
          });
          has_radio_token = true;
        }
      }
      if (!radio) return "poweredOn";
      return radio.State() == RadioState::On ? "poweredOn" : "poweredOff";
    } catch (...) {
      return "unsupported";
    }
  }

  void StartRolesAsync() {
    auto weak = weak_from_this();
    std::thread([weak]() {
      try {
        init_apartment(apartment_type::multi_threaded);
      } catch (...) {}
      auto self = weak.lock();
      if (!self || self->disposed.load() || !self->mesh_active.load()) return;

      const std::string status = self->QueryAdapterStatusSync();
      if (status != "poweredOn") {
        self->EmitState(status);
        return;
      }

      self->SetupGattServerAndAdvertise();
      if (!self->call_quiet.load()) {
        self->StartScanner();
      }
      self->EmitState("poweredOn");
    }).detach();
  }

  void SetupGattServerAndAdvertise() {
    try {
      std::lock_guard<std::mutex> lock(state_mutex);
      if (service_provider && advertising_active.load()) return;

      if (!service_provider) {
        auto result = GattServiceProvider::CreateAsync(kServiceUuid).get();
        if (result.Error() != BluetoothError::Success) {
          return;
        }
        service_provider = result.ServiceProvider();
        GattLocalCharacteristicParameters params;
        params.CharacteristicProperties(
            GattCharacteristicProperties::Read |
            GattCharacteristicProperties::Write |
            GattCharacteristicProperties::WriteWithoutResponse |
            GattCharacteristicProperties::Notify);
        params.ReadProtectionLevel(GattProtectionLevel::Plain);
        params.WriteProtectionLevel(GattProtectionLevel::Plain);

        auto char_res = service_provider.Service()
                            .CreateCharacteristicAsync(kCharacteristicUuid, params)
                            .get();
        if (char_res.Error() != BluetoothError::Success) {
          service_provider = nullptr;
          return;
        }
        local_char = char_res.Characteristic();

        auto weak = weak_from_this();
        write_req_token = local_char.WriteRequested(
            [weak](GattLocalCharacteristic const&, GattWriteRequestedEventArgs const& args) {
              auto deferral = args.GetDeferral();
              auto self = weak.lock();
              if (!self || self->disposed.load()) {
                deferral.Complete();
                return;
              }
              auto session = args.Session();
              std::string dev_id = WideToUtf8(session.DeviceId().Id());
              args.GetRequestAsync().Completed(
                  [self, dev_id, deferral](IAsyncOperation<GattWriteRequest> const& op, AsyncStatus st) {
                    try {
                      if (st == AsyncStatus::Completed) {
                        auto req = op.GetResults();
                        auto bytes = BufferToBytes(req.Value());
                        if (!bytes.empty() && bytes.size() <= kMaxFrameBytes) {
                          std::string peer_key = "p:" + dev_id;
                          {
                            std::lock_guard<std::mutex> lk(self->state_mutex);
                            auto it = self->device_id_to_key.find(dev_id);
                            if (it != self->device_id_to_key.end()) peer_key = it->second;
                          }
                          self->EmitPacketReceived(peer_key, bytes);
                        }
                        if (req.Option() == GattWriteOption::WriteWithResponse) {
                          req.Respond();
                        }
                      }
                    } catch (...) {}
                    deferral.Complete();
                  });
            });

        subscribed_token = local_char.SubscribedClientsChanged(
            [weak](GattLocalCharacteristic const& ch, IInspectable const&) {
              auto self = weak.lock();
              if (!self || self->disposed.load()) return;
              self->SyncSubscribedClients(ch);
            });
        has_local_char_tokens = true;

        adv_status_token = service_provider.AdvertisementStatusChanged(
            [weak](GattServiceProvider const&,
                   GattServiceProviderAdvertisementStatusChangedEventArgs const& args) {
              auto self = weak.lock();
              if (!self || self->disposed.load()) return;
              const auto st = args.Status();
              self->advertising_active.store(
                  st == GattServiceProviderAdvertisementStatus::Started ||
                  st == GattServiceProviderAdvertisementStatus::StartedWithoutAllAdvertisementData);
            });
        has_adv_token = true;
      }

      if (!advertising_active.load() && service_provider) {
        GattServiceProviderAdvertisingParameters adv_params;
        adv_params.IsDiscoverable(true);
        adv_params.IsConnectable(true);
        service_provider.StartAdvertising(adv_params);
        const auto st = service_provider.AdvertisementStatus();
        advertising_active.store(
            st == GattServiceProviderAdvertisementStatus::Started ||
            st == GattServiceProviderAdvertisementStatus::StartedWithoutAllAdvertisementData);
      }
    } catch (...) {
      // Some adapters may not support peripheral mode; central mode still operates.
    }
  }

  void SyncSubscribedClients(GattLocalCharacteristic const& ch) {
    try {
      std::set<std::string> current_ids;
      auto clients = ch.SubscribedClients();
      for (auto const& c : clients) {
        std::string dev_id = WideToUtf8(c.Session().DeviceId().Id());
        if (dev_id.empty()) continue;
        std::string peer_key = "p:" + dev_id;
        current_ids.insert(dev_id);

        bool is_new = false;
        int mtu = 23;
        {
          std::lock_guard<std::mutex> lock(state_mutex);
          auto it = peripheral_clients.find(dev_id);
          if (it == peripheral_clients.end()) {
            auto entry = std::make_shared<PeripheralClient>();
            entry->client = c;
            entry->session = c.Session();
            mtu = static_cast<int>(c.Session().MaxPduSize());
            entry->mtu = (std::max)(23, mtu);
            device_id_to_key[dev_id] = peer_key;
            auto weak = weak_from_this();
            entry->pdu_changed_token = c.Session().MaxPduSizeChanged(
                [weak, dev_id, peer_key](GattSession const& s, IInspectable const&) {
                  auto self = weak.lock();
                  if (!self || self->disposed.load()) return;
                  int next_mtu = (std::max)(23, static_cast<int>(s.MaxPduSize()));
                  {
                    std::lock_guard<std::mutex> lk(self->state_mutex);
                    auto p = self->peripheral_clients.find(dev_id);
                    if (p != self->peripheral_clients.end()) p->second->mtu = next_mtu;
                  }
                  self->EmitMtuChanged(peer_key, next_mtu);
                });
            entry->has_pdu_token = true;
            peripheral_clients[dev_id] = std::move(entry);
            is_new = true;
          }
        }
        if (is_new) {
          EmitPeerConnected(peer_key, -55, mtu);
        }
      }

      std::vector<std::string> removed_keys;
      {
        std::lock_guard<std::mutex> lock(state_mutex);
        for (auto it = peripheral_clients.begin(); it != peripheral_clients.end();) {
          if (current_ids.find(it->first) == current_ids.end()) {
            if (it->second->has_pdu_token && it->second->session) {
              try {
                it->second->session.MaxPduSizeChanged(it->second->pdu_changed_token);
              } catch (...) {}
            }
            removed_keys.push_back("p:" + it->first);
            device_id_to_key.erase(it->first);
            it = peripheral_clients.erase(it);
          } else {
            ++it;
          }
        }
      }
      for (auto const& key : removed_keys) {
        EmitPeerDisconnected(key);
      }
    } catch (...) {}
  }

  void StartScanner() {
    try {
      std::lock_guard<std::mutex> lock(state_mutex);
      if (disposed.load() || !mesh_active.load() || call_quiet.load()) return;
      if (!watcher) {
        watcher = BluetoothLEAdvertisementWatcher();
        BluetoothLEAdvertisementFilter filter;
        filter.Advertisement().ServiceUuids().Append(kServiceUuid);
        watcher.AdvertisementFilter(filter);
        watcher.ScanningMode(BluetoothLEScanningMode::Active);

        auto weak = weak_from_this();
        watcher_received_token = watcher.Received(
            [weak](BluetoothLEAdvertisementWatcher const&,
                   BluetoothLEAdvertisementReceivedEventArgs const& args) {
              auto self = weak.lock();
              if (!self || self->disposed.load() || !self->mesh_active.load()) return;
              if (self->call_quiet.load()) return;
              const uint64_t bt_addr = args.BluetoothAddress();
              const int rssi = static_cast<int>(args.RawSignalStrengthInDBm());
              self->HandleDiscoveredPeer(bt_addr, rssi);
            });
        watcher_stopped_token = watcher.Stopped(
            [weak](BluetoothLEAdvertisementWatcher const&,
                   BluetoothLEAdvertisementWatcherStoppedEventArgs const&) {});
        has_watcher_tokens = true;
      }
      auto st = watcher.Status();
      if (st != BluetoothLEAdvertisementWatcherStatus::Started &&
          st != BluetoothLEAdvertisementWatcherStatus::Aborted) {
        watcher.Start();
      } else if (st == BluetoothLEAdvertisementWatcherStatus::Aborted) {
        watcher.Start();
      }
    } catch (...) {}
  }

  void StopScannerOnly() {
    std::lock_guard<std::mutex> lock(state_mutex);
    if (watcher) {
      try {
        watcher.Stop();
      } catch (...) {}
    }
  }

  void HandleDiscoveredPeer(uint64_t bt_addr, int rssi) {
    const std::string addr = FormatBtAddress(bt_addr);
    {
      std::lock_guard<std::mutex> lock(state_mutex);
      auto it = central_links.find(addr);
      if (it != central_links.end()) {
        it->second->rssi = rssi;
        return;
      }
      if (connecting_addrs.count(addr) > 0) return;
      if (central_links.size() + connecting_addrs.size() >= kMaxConnections) return;
      connecting_addrs.insert(addr);
    }

    auto weak = weak_from_this();
    std::thread([weak, bt_addr, addr, rssi]() {
      try {
        init_apartment(apartment_type::multi_threaded);
      } catch (...) {}
      auto self = weak.lock();
      if (!self || self->disposed.load() || !self->mesh_active.load()) return;

      auto cleanup_connecting = [&]() {
        std::lock_guard<std::mutex> lock(self->state_mutex);
        self->connecting_addrs.erase(addr);
      };

      try {
        auto dev = BluetoothLEDevice::FromBluetoothAddressAsync(bt_addr).get();
        if (!dev || self->disposed.load() || !self->mesh_active.load()) {
          cleanup_connecting();
          return;
        }
        auto svc_res = dev.GetGattServicesForUuidAsync(kServiceUuid, BluetoothCacheMode::Uncached).get();
        if (svc_res.Status() != GattCommunicationStatus::Success || svc_res.Services().Size() == 0) {
          dev.Close();
          cleanup_connecting();
          return;
        }
        auto svc = svc_res.Services().GetAt(0);
        auto ch_res = svc.GetCharacteristicsForUuidAsync(kCharacteristicUuid, BluetoothCacheMode::Uncached).get();
        if (ch_res.Status() != GattCommunicationStatus::Success || ch_res.Characteristics().Size() == 0) {
          svc.Close();
          dev.Close();
          cleanup_connecting();
          return;
        }
        auto ch = ch_res.Characteristics().GetAt(0);

        auto link = std::make_shared<CentralLink>();
        link->device = dev;
        link->service = svc;
        link->characteristic = ch;
        link->rssi = rssi;

        try {
          auto sess = GattSession::FromDeviceIdAsync(dev.BluetoothDeviceId()).get();
          if (sess) {
            // Keep the BLE ACL link alive while idle so Windows doesn't drop
            // Android peers after ~12s without continuous writes.
            try {
              sess.MaintainConnection(true);
            } catch (...) {}
            link->session = sess;
            link->mtu = (std::max)(23, static_cast<int>(sess.MaxPduSize()));
            link->pdu_changed_token = sess.MaxPduSizeChanged(
                [weak, addr](GattSession const& s, IInspectable const&) {
                  auto s_self = weak.lock();
                  if (!s_self || s_self->disposed.load()) return;
                  int next_mtu = (std::max)(23, static_cast<int>(s.MaxPduSize()));
                  {
                    std::lock_guard<std::mutex> lk(s_self->state_mutex);
                    auto it = s_self->central_links.find(addr);
                    if (it != s_self->central_links.end()) it->second->mtu = next_mtu;
                  }
                  s_self->EmitMtuChanged(addr, next_mtu);
                });
            link->has_pdu_token = true;
          }
        } catch (...) {}

        link->value_changed_token = ch.ValueChanged(
            [weak, addr](GattCharacteristic const&, GattValueChangedEventArgs const& args) {
              auto s_self = weak.lock();
              if (!s_self || s_self->disposed.load()) return;
              auto bytes = BufferToBytes(args.CharacteristicValue());
              if (!bytes.empty() && bytes.size() <= kMaxFrameBytes) {
                s_self->EmitPacketReceived(addr, bytes);
              }
            });
        link->has_value_token = true;

        link->conn_status_token = dev.ConnectionStatusChanged(
            [weak, addr](BluetoothLEDevice const& d, IInspectable const&) {
              if (d.ConnectionStatus() == BluetoothConnectionStatus::Disconnected) {
                auto s_self = weak.lock();
                if (!s_self) return;
                s_self->RemoveCentralLink(addr);
              }
            });
        link->has_conn_token = true;

        auto cccd_status = ch.WriteClientCharacteristicConfigurationDescriptorAsync(
                                 GattClientCharacteristicConfigurationDescriptorValue::Notify)
                               .get();
        if (cccd_status != GattCommunicationStatus::Success) {
          self->CleanupCentralLinkObject(link);
          cleanup_connecting();
          return;
        }
        link->ready = true;
        int negotiated_mtu = link->mtu;
        {
          std::lock_guard<std::mutex> lock(self->state_mutex);
          self->connecting_addrs.erase(addr);
          self->central_links[addr] = link;
        }
        self->EmitPeerConnected(addr, rssi, negotiated_mtu);
      } catch (...) {
        cleanup_connecting();
      }
    }).detach();
  }

  void CleanupCentralLinkObject(const std::shared_ptr<CentralLink>& link) {
    if (!link) return;
    try {
      if (link->has_value_token && link->characteristic) {
        link->characteristic.ValueChanged(link->value_changed_token);
      }
    } catch (...) {}
    try {
      if (link->has_conn_token && link->device) {
        link->device.ConnectionStatusChanged(link->conn_status_token);
      }
    } catch (...) {}
    try {
      if (link->has_pdu_token && link->session) {
        link->session.MaxPduSizeChanged(link->pdu_changed_token);
      }
      if (link->session) {
        try {
          link->session.MaintainConnection(false);
        } catch (...) {}
        link->session.Close();
      }
    } catch (...) {}
    try {
      if (link->service) link->service.Close();
    } catch (...) {}
    try {
      if (link->device) link->device.Close();
    } catch (...) {}
  }

  void RemoveCentralLink(const std::string& addr) {
    std::shared_ptr<CentralLink> removed;
    {
      std::lock_guard<std::mutex> lock(state_mutex);
      auto it = central_links.find(addr);
      if (it == central_links.end()) return;
      removed = std::move(it->second);
      central_links.erase(it);
    }
    CleanupCentralLinkObject(removed);
    EmitPeerDisconnected(addr);
  }

  bool SendBytesToPeer(const std::string& target_addr, const std::vector<uint8_t>& bytes) {
    if (bytes.empty() || bytes.size() > kMaxFrameBytes) return false;
    std::shared_ptr<CentralLink> c_link;
    std::shared_ptr<PeripheralClient> p_client;
    GattLocalCharacteristic l_char{nullptr};
    {
      std::lock_guard<std::mutex> lock(state_mutex);
      auto cit = central_links.find(target_addr);
      if (cit != central_links.end() && cit->second->ready) {
        c_link = cit->second;
      }
      if (!c_link && target_addr.rfind("p:", 0) == 0) {
        std::string dev_id = target_addr.substr(2);
        auto pit = peripheral_clients.find(dev_id);
        if (pit != peripheral_clients.end()) {
          p_client = pit->second;
          l_char = local_char;
        }
      }
    }

    if (c_link && c_link->characteristic) {
      bool should_spawn = false;
      {
        std::lock_guard<std::mutex> tx_lk(c_link->tx_mutex);
        if (c_link->tx_queue.size() >= 2048) {
          c_link->tx_queue.pop_front();
        }
        c_link->tx_queue.push_back(bytes);
        if (!c_link->tx_busy) {
          c_link->tx_busy = true;
          should_spawn = true;
        }
      }
      if (should_spawn) {
        auto weak = weak_from_this();
        std::thread([weak, c_link, target_addr]() {
          try {
            init_apartment(apartment_type::multi_threaded);
          } catch (...) {}
          bool fatal = false;
          while (true) {
            std::vector<uint8_t> pkt;
            {
              std::lock_guard<std::mutex> tx_lk(c_link->tx_mutex);
              auto s = weak.lock();
              if (!s || s->disposed.load() || !s->mesh_active.load() ||
                  c_link->tx_queue.empty()) {
                c_link->tx_busy = false;
                break;
              }
              pkt = std::move(c_link->tx_queue.front());
              c_link->tx_queue.pop_front();
            }
            bool sent_ok = false;
            for (int attempt = 0; attempt < 2 && !sent_ok; ++attempt) {
              try {
                auto buf = BytesToBuffer(pkt);
                const auto props = c_link->characteristic.CharacteristicProperties();
                auto opt = (props & GattCharacteristicProperties::Write) !=
                                   GattCharacteristicProperties::None
                               ? GattWriteOption::WriteWithResponse
                               : GattWriteOption::WriteWithoutResponse;
                auto status = c_link->characteristic.WriteValueAsync(buf, opt).get();
                if (status == GattCommunicationStatus::Success) {
                  sent_ok = true;
                } else {
                  ::Sleep(35);
                }
              } catch (...) {
                ::Sleep(35);
              }
            }
            if (!sent_ok) {
              std::lock_guard<std::mutex> tx_lk(c_link->tx_mutex);
              c_link->tx_queue.clear();
              c_link->tx_busy = false;
              fatal = true;
              break;
            }
          }
          if (fatal) {
            auto self = weak.lock();
            if (self && !self->disposed.load()) {
              self->RemoveCentralLink(target_addr);
            }
          }
        }).detach();
      }
      return true;
    }

    if (p_client && p_client->client && l_char) {
      bool should_spawn = false;
      {
        std::lock_guard<std::mutex> tx_lk(p_client->tx_mutex);
        if (p_client->tx_queue.size() >= 2048) {
          p_client->tx_queue.pop_front();
        }
        p_client->tx_queue.push_back(bytes);
        if (!p_client->tx_busy) {
          p_client->tx_busy = true;
          should_spawn = true;
        }
      }
      if (should_spawn) {
        auto weak = weak_from_this();
        std::thread([weak, p_client, l_char]() {
          try {
            init_apartment(apartment_type::multi_threaded);
          } catch (...) {}
          while (true) {
            std::vector<uint8_t> pkt;
            {
              std::lock_guard<std::mutex> tx_lk(p_client->tx_mutex);
              auto s = weak.lock();
              if (!s || s->disposed.load() || !s->mesh_active.load() ||
                  p_client->tx_queue.empty()) {
                p_client->tx_busy = false;
                break;
              }
              pkt = std::move(p_client->tx_queue.front());
              p_client->tx_queue.pop_front();
            }
            try {
              auto buf = BytesToBuffer(pkt);
              l_char.NotifyValueAsync(buf, p_client->client).get();
            } catch (...) {
              std::lock_guard<std::mutex> tx_lk(p_client->tx_mutex);
              p_client->tx_queue.clear();
              p_client->tx_busy = false;
              break;
            }
          }
        }).detach();
      }
      return true;
    }

    return false;
  }

  bool BroadcastBytes(const std::vector<uint8_t>& bytes, const std::string& exclude) {
    if (bytes.empty() || bytes.size() > kMaxFrameBytes) return false;
    std::vector<std::string> targets;
    {
      std::lock_guard<std::mutex> lock(state_mutex);
      for (auto const& kv : central_links) {
        if (kv.second->ready && kv.first != exclude) targets.push_back(kv.first);
      }
      for (auto const& kv : peripheral_clients) {
        std::string key = "p:" + kv.first;
        if (key != exclude) targets.push_back(key);
      }
    }
    bool any = false;
    for (auto const& t : targets) {
      if (SendBytesToPeer(t, bytes)) any = true;
    }
    return any;
  }

  void StopWakePulse() {
    std::lock_guard<std::mutex> lock(wake_mutex);
    ++wake_gen;
    if (wake_publisher) {
      try {
        wake_publisher.Stop();
      } catch (...) {}
      wake_publisher = nullptr;
    }
  }

  bool SendWakePulse(const std::string& target_peer_id,
                     int kind,
                     const std::string& sender_ip,
                     int sender_port,
                     int duration_ms) {
    const std::string clean_id = TrimAscii(target_peer_id);
    if (clean_id.empty() || disposed.load()) return false;
    uint8_t target_hash[8]{};
    if (!ComputeSha256Prefix8(clean_id, target_hash)) return false;

    uint8_t ip_bytes[4]{};
    ParseIpv4Bytes(TrimAscii(sender_ip), ip_bytes);
    const uint16_t port = static_cast<uint16_t>(std::clamp(sender_port, 0, 65535));
    const uint16_t nonce = static_cast<uint16_t>(wake_nonce.fetch_add(1) & 0xFFFF);
    const uint8_t kind_byte = static_cast<uint8_t>(std::clamp(kind, 1, 255));
    const int clamped_ms = std::clamp(duration_ms, 600, 4000);

    // Exact 19-byte layout matching Android BleWakeManager.kt (manufacturer ID 0x5453 "TS").
    std::vector<uint8_t> payload(19, 0);
    payload[0] = kWakeMagicT;
    payload[1] = kWakeMagicW;
    payload[2] = kind_byte;
    std::copy_n(target_hash, 8, payload.begin() + 3);
    std::copy_n(ip_bytes, 4, payload.begin() + 11);
    payload[15] = static_cast<uint8_t>((port >> 8) & 0xFF);
    payload[16] = static_cast<uint8_t>(port & 0xFF);
    payload[17] = static_cast<uint8_t>((nonce >> 8) & 0xFF);
    payload[18] = static_cast<uint8_t>(nonce & 0xFF);

    try {
      auto default_adapter = BluetoothAdapter::GetDefaultAsync().get();
      if (!default_adapter || !default_adapter.IsLowEnergySupported()) {
        return false;
      }
      Radio radio = default_adapter.GetRadioAsync().get();
      if (radio && radio.State() != RadioState::On) {
        return false;
      }

      BluetoothLEAdvertisement adv;
      BluetoothLEManufacturerData mfg(kWakeManufacturerId, BytesToBuffer(payload));
      adv.ManufacturerData().Append(mfg);
      BluetoothLEAdvertisementPublisher pub(adv);

      uint64_t my_gen = 0;
      {
        std::lock_guard<std::mutex> lock(wake_mutex);
        if (disposed.load()) return false;
        if (wake_publisher) {
          try {
            wake_publisher.Stop();
          } catch (...) {}
          wake_publisher = nullptr;
        }
        pub.Start();
        wake_publisher = pub;
        my_gen = ++wake_gen;
      }

      auto weak = weak_from_this();
      std::thread([weak, my_gen, clamped_ms]() {
        try {
          init_apartment(apartment_type::multi_threaded);
        } catch (...) {}
        ::Sleep(static_cast<DWORD>(clamped_ms));
        auto self = weak.lock();
        if (!self) return;
        std::lock_guard<std::mutex> lock(self->wake_mutex);
        if (self->wake_gen == my_gen && self->wake_publisher) {
          try {
            self->wake_publisher.Stop();
          } catch (...) {}
          self->wake_publisher = nullptr;
        }
      }).detach();
      return true;
    } catch (...) {
      return false;
    }
  }

  void StopRoles() {
    StopWakePulse();
    std::vector<std::shared_ptr<CentralLink>> to_close;
    {
      std::lock_guard<std::mutex> lock(state_mutex);
      if (watcher) {
        try {
          watcher.Stop();
        } catch (...) {}
        if (has_watcher_tokens) {
          try {
            watcher.Received(watcher_received_token);
            watcher.Stopped(watcher_stopped_token);
          } catch (...) {}
          has_watcher_tokens = false;
        }
        watcher = nullptr;
      }
      if (service_provider && advertising_active.load()) {
        try {
          service_provider.StopAdvertising();
        } catch (...) {}
        advertising_active.store(false);
      }
      if (service_provider && has_adv_token) {
        try {
          service_provider.AdvertisementStatusChanged(adv_status_token);
        } catch (...) {}
        has_adv_token = false;
      }
      if (local_char && has_local_char_tokens) {
        try {
          local_char.WriteRequested(write_req_token);
          local_char.SubscribedClientsChanged(subscribed_token);
        } catch (...) {}
        has_local_char_tokens = false;
      }
      local_char = nullptr;
      service_provider = nullptr;

      for (auto& kv : central_links) {
        to_close.push_back(std::move(kv.second));
      }
      central_links.clear();
      connecting_addrs.clear();

      for (auto& kv : peripheral_clients) {
        if (kv.second->has_pdu_token && kv.second->session) {
          try {
            kv.second->session.MaxPduSizeChanged(kv.second->pdu_changed_token);
          } catch (...) {}
        }
      }
      peripheral_clients.clear();
      device_id_to_key.clear();
    }
    for (auto const& l : to_close) {
      CleanupCentralLinkObject(l);
    }
  }
};

BleMeshWinrt::BleMeshWinrt(HWND hwnd, flutter::BinaryMessenger* messenger)
    : impl_(std::make_shared<Impl>()) {
  impl_->hwnd = hwnd;

  impl_->method_channel = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "com.tapsend.app/ble_mesh", &flutter::StandardMethodCodec::GetInstance());
  impl_->event_channel = std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
      messenger, "com.tapsend.app/ble_mesh_events", &flutter::StandardMethodCodec::GetInstance());

  auto weak = impl_->weak_from_this();
  impl_->event_channel->SetStreamHandler(
      std::make_unique<flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
          [weak](const flutter::EncodableValue*,
                 std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&& events)
              -> std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>> {
            if (auto self = weak.lock()) {
              self->event_sink = std::move(events);
            }
            return nullptr;
          },
          [weak](const flutter::EncodableValue*)
              -> std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>> {
            if (auto self = weak.lock()) {
              self->event_sink = nullptr;
            }
            return nullptr;
          }));

  impl_->method_channel->SetMethodCallHandler(
      [weak](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        auto self = weak.lock();
        if (!self || self->disposed.load()) {
          result->Error("DISPOSED", "BLE mesh manager disposed");
          return;
        }
        const auto& method = call.method_name();
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

        if (method == "startMesh") {
          self->mesh_active.store(true);
          auto shared_res = std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(
              std::move(result));
          std::thread([self, shared_res]() {
            try {
              init_apartment(apartment_type::multi_threaded);
            } catch (...) {}
            const std::string status = self->QueryAdapterStatusSync();
            if (status == "poweredOn") {
              self->SetupGattServerAndAdvertise();
              if (!self->call_quiet.load()) {
                self->StartScanner();
              }
            }
            self->EmitState(status);
            self->PostToUi([shared_res, status]() {
              if (status == "unsupported") {
                shared_res->Error("UNSUPPORTED", "BLE hardware not supported");
              } else {
                shared_res->Success(flutter::EncodableValue(status));
              }
            });
          }).detach();
        } else if (method == "stopMesh") {
          self->mesh_active.store(false);
          std::thread([self]() {
            try {
              init_apartment(apartment_type::multi_threaded);
            } catch (...) {}
            self->StopRoles();
          }).detach();
          result->Success();
        } else if (method == "configureBle") {
          if (args) {
            if (auto it = args->find(flutter::EncodableValue("peerIdHex")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) {
                auto parsed = Impl::DecodeHex8(*s);
                if (parsed.size() == 8) {
                  std::lock_guard<std::mutex> lock(self->state_mutex);
                  self->my_peer_id_bytes = std::move(parsed);
                }
              }
            }
            if (auto it = args->find(flutter::EncodableValue("powerMode")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) {
                // Keep GATT server alive in background_standby while stopping
                // active BLE scanning churn when Wi-Fi is connected & window is hidden.
                const bool quiet = (*s == "call_quiet" || *s == "background_standby");
                const bool was_quiet = self->call_quiet.exchange(quiet);
                {
                  std::lock_guard<std::mutex> lock(self->state_mutex);
                  self->power_mode = *s;
                }
                if (quiet && !was_quiet) {
                  self->StopScannerOnly();
                } else if (!quiet && was_quiet && self->mesh_active.load()) {
                  self->StartScanner();
                }
              }
            }
          }
          result->Success();
        } else if (method == "broadcastPacket") {
          std::vector<uint8_t> bytes;
          std::string exclude;
          if (args) {
            if (auto it = args->find(flutter::EncodableValue("data")); it != args->end()) {
              if (auto* b = std::get_if<std::vector<uint8_t>>(&it->second)) {
                bytes = *b;
              }
            }
            if (auto it = args->find(flutter::EncodableValue("excludeAddress"));
                it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) {
                exclude = *s;
              }
            }
          }
          if (bytes.empty() || bytes.size() > kMaxFrameBytes) {
            result->Error("INVALID_PACKET", "Packet bytes missing or out of bounds");
            return;
          }
          bool ok = self->BroadcastBytes(bytes, exclude);
          result->Success(flutter::EncodableValue(ok));
        } else if (method == "sendPacketToPeer") {
          std::string addr;
          std::vector<uint8_t> bytes;
          if (args) {
            if (auto it = args->find(flutter::EncodableValue("address")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) addr = *s;
            }
            if (auto it = args->find(flutter::EncodableValue("data")); it != args->end()) {
              if (auto* b = std::get_if<std::vector<uint8_t>>(&it->second)) bytes = *b;
            }
          }
          bool ok = !addr.empty() && self->SendBytesToPeer(addr, bytes);
          result->Success(flutter::EncodableValue(ok));
        } else if (method == "sendBleWakePulse") {
          std::string target_peer_id;
          std::string sender_ip;
          int kind = 1;
          int sender_port = 45455;
          int duration_ms = 2200;
          if (args) {
            if (auto it = args->find(flutter::EncodableValue("targetPeerId")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) target_peer_id = *s;
            }
            if (auto it = args->find(flutter::EncodableValue("senderIp")); it != args->end()) {
              if (auto* s = std::get_if<std::string>(&it->second)) sender_ip = *s;
            }
            if (auto it = args->find(flutter::EncodableValue("kind")); it != args->end()) {
              if (auto* v = std::get_if<int32_t>(&it->second)) kind = *v;
              else if (auto* v64 = std::get_if<int64_t>(&it->second)) kind = static_cast<int>(*v64);
            }
            if (auto it = args->find(flutter::EncodableValue("senderPort")); it != args->end()) {
              if (auto* v = std::get_if<int32_t>(&it->second)) sender_port = *v;
              else if (auto* v64 = std::get_if<int64_t>(&it->second)) sender_port = static_cast<int>(*v64);
            }
            if (auto it = args->find(flutter::EncodableValue("durationMs")); it != args->end()) {
              if (auto* v = std::get_if<int32_t>(&it->second)) duration_ms = *v;
              else if (auto* v64 = std::get_if<int64_t>(&it->second)) duration_ms = static_cast<int>(*v64);
            }
          }
          auto shared_res = std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(
              std::move(result));
          std::thread([self, shared_res, target_peer_id, kind, sender_ip, sender_port, duration_ms]() {
            try {
              init_apartment(apartment_type::multi_threaded);
            } catch (...) {}
            const bool ok = self->SendWakePulse(target_peer_id, kind, sender_ip, sender_port, duration_ms);
            self->PostToUi([shared_res, ok]() {
              shared_res->Success(flutter::EncodableValue(ok));
            });
          }).detach();
        } else if (method == "getAdapterStatus") {
          auto shared_res = std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>(
              std::move(result));
          std::thread([self, shared_res]() {
            try {
              init_apartment(apartment_type::multi_threaded);
            } catch (...) {}
            const std::string status = self->QueryAdapterStatusSync();
            self->PostToUi([shared_res, status]() {
              shared_res->Success(flutter::EncodableValue(status));
            });
          }).detach();
        } else {
          result->NotImplemented();
        }
      });
}

BleMeshWinrt::~BleMeshWinrt() {
  Shutdown();
}

void BleMeshWinrt::ProcessPendingEvents() {
  if (!impl_) return;
  std::deque<std::function<void()>> batch;
  {
    std::lock_guard<std::mutex> lock(impl_->ui_mutex);
    batch.swap(impl_->ui_queue);
  }
  for (auto& fn : batch) {
    if (fn) fn();
  }
}

void BleMeshWinrt::Shutdown() {
  if (!impl_ || impl_->disposed.exchange(true)) return;
  impl_->mesh_active.store(false);
  impl_->StopRoles();
  if (impl_->has_radio_token && impl_->bt_radio) {
    try {
      impl_->bt_radio.StateChanged(impl_->radio_state_token);
    } catch (...) {}
    impl_->has_radio_token = false;
  }
  impl_->event_sink = nullptr;
  if (impl_->method_channel) {
    impl_->method_channel->SetMethodCallHandler(nullptr);
    impl_->method_channel.reset();
  }
  impl_->event_channel.reset();
}
