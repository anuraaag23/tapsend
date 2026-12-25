#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <mmsystem.h>

#include "win_audio_stream.h"

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr int kNumCaptureBuffers = 6;
constexpr int kNumPlayBuffers = 8;

uint8_t SampleRateToCode(int rate) {
  if (rate == 48000) return 3;
  if (rate == 24000) return 2;
  return 1;
}

int CodeToSampleRate(uint8_t code) {
  if (code == 3) return 48000;
  if (code == 2) return 24000;
  return 16000;
}

int ChunkBytesForRate(int rate) {
  // 10ms PCM16 mono @ 48kHz = 960B; 20ms @ 24kHz = 960B; 20ms @ 16kHz = 640B
  if (rate == 48000) return 960;
  if (rate == 24000) return 960;
  return 640;
}

WAVEFORMATEX MakeMonoPcm16Format(int rate) {
  WAVEFORMATEX wf{};
  wf.wFormatTag = WAVE_FORMAT_PCM;
  wf.nChannels = 1;
  wf.nSamplesPerSec = static_cast<DWORD>(rate);
  wf.wBitsPerSample = 16;
  wf.nBlockAlign = static_cast<WORD>((wf.nChannels * wf.wBitsPerSample) / 8);
  wf.nAvgBytesPerSec = wf.nSamplesPerSec * wf.nBlockAlign;
  wf.cbSize = 0;
  return wf;
}

}  // namespace

struct WinAudioStream::Impl {
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel;
  std::mutex lock;
  std::atomic<bool> streaming{false};
  std::atomic<bool> muted{false};
  std::atomic<bool> disposed{false};

  SOCKET sock = INVALID_SOCKET;
  bool wsa_initialized = false;
  sockaddr_in target_addr{};

  std::thread tx_thread;
  std::thread rx_thread;

  void StartStream(const std::string& target_ip, int port) {
    StopStream();
    if (disposed.load() || target_ip.empty() || port <= 0 || port > 65535) {
      return;
    }

    WSADATA wsa{};
    const bool wsa_ok = (WSAStartup(MAKEWORD(2, 2), &wsa) == 0);
    if (!wsa_ok) return;

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<u_short>(port));
    if (inet_pton(AF_INET, target_ip.c_str(), &addr.sin_addr) != 1) {
      WSACleanup();
      return;
    }

    SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) {
      WSACleanup();
      return;
    }

    int reuse = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR,
               reinterpret_cast<const char*>(&reuse), sizeof(reuse));
    int buf_sz = 65536;
    setsockopt(s, SOL_SOCKET, SO_RCVBUF,
               reinterpret_cast<const char*>(&buf_sz), sizeof(buf_sz));
    setsockopt(s, SOL_SOCKET, SO_SNDBUF,
               reinterpret_cast<const char*>(&buf_sz), sizeof(buf_sz));
    DWORD rx_timeout_ms = 200;
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO,
               reinterpret_cast<const char*>(&rx_timeout_ms),
               sizeof(rx_timeout_ms));

    sockaddr_in bind_addr{};
    bind_addr.sin_family = AF_INET;
    bind_addr.sin_addr.s_addr = INADDR_ANY;
    bind_addr.sin_port = htons(static_cast<u_short>(port));
    if (bind(s, reinterpret_cast<sockaddr*>(&bind_addr), sizeof(bind_addr)) ==
        SOCKET_ERROR) {
      // Fallback to ephemeral port if another local listener holds port.
      bind_addr.sin_port = 0;
      bind(s, reinterpret_cast<sockaddr*>(&bind_addr), sizeof(bind_addr));
    }

    {
      std::lock_guard<std::mutex> guard(lock);
      wsa_initialized = true;
      sock = s;
      target_addr = addr;
      muted.store(false);
      streaming.store(true);

      tx_thread = std::thread([this]() { RunCaptureLoop(); });
      rx_thread = std::thread([this]() { RunPlaybackLoop(); });
    }
  }

  void StopStream() {
    streaming.store(false);
    SOCKET to_close = INVALID_SOCKET;
    std::thread tx_join;
    std::thread rx_join;
    bool cleanup_wsa = false;

    {
      std::lock_guard<std::mutex> guard(lock);
      to_close = sock;
      sock = INVALID_SOCKET;
      if (tx_thread.joinable()) tx_join = std::move(tx_thread);
      if (rx_thread.joinable()) rx_join = std::move(rx_thread);
      cleanup_wsa = wsa_initialized;
      wsa_initialized = false;
    }

    if (to_close != INVALID_SOCKET) {
      closesocket(to_close);
    }
    if (tx_join.joinable()) tx_join.join();
    if (rx_join.joinable()) rx_join.join();
    if (cleanup_wsa) {
      WSACleanup();
    }
  }

  void RunCaptureLoop() {
    const int candidates[3] = {48000, 24000, 16000};
    HWAVEIN hwi = nullptr;
    int chosen_rate = 16000;
    HANDLE evt = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!evt) return;

    for (int rate : candidates) {
      WAVEFORMATEX wf = MakeMonoPcm16Format(rate);
      if (waveInOpen(&hwi, WAVE_MAPPER, &wf, reinterpret_cast<DWORD_PTR>(evt),
                     0, CALLBACK_EVENT) == MMSYSERR_NOERROR &&
          hwi != nullptr) {
        chosen_rate = rate;
        break;
      }
      hwi = nullptr;
    }
    if (!hwi) {
      CloseHandle(evt);
      return;
    }

    const int chunk_bytes = ChunkBytesForRate(chosen_rate);
    const uint8_t sr_code = SampleRateToCode(chosen_rate);
    std::vector<std::vector<char>> pcm_bufs(kNumCaptureBuffers);
    std::vector<WAVEHDR> hdrs(kNumCaptureBuffers);
    for (int i = 0; i < kNumCaptureBuffers; ++i) {
      pcm_bufs[i].assign(static_cast<size_t>(chunk_bytes), 0);
      std::memset(&hdrs[i], 0, sizeof(WAVEHDR));
      hdrs[i].lpData = pcm_bufs[i].data();
      hdrs[i].dwBufferLength = static_cast<DWORD>(chunk_bytes);
      waveInPrepareHeader(hwi, &hdrs[i], sizeof(WAVEHDR));
      waveInAddBuffer(hwi, &hdrs[i], sizeof(WAVEHDR));
    }

    waveInStart(hwi);
    std::vector<char> packet(static_cast<size_t>(4 + chunk_bytes));
    packet[0] = 0x54;  // 'T'
    packet[1] = 0x41;  // 'A'
    packet[2] = static_cast<char>(sr_code);
    packet[3] = 0;

    while (streaming.load() && !disposed.load()) {
      WaitForSingleObject(evt, 100);
      if (!streaming.load() || disposed.load()) break;

      for (int i = 0; i < kNumCaptureBuffers; ++i) {
        if ((hdrs[i].dwFlags & WHDR_DONE) == 0) continue;
        const DWORD recorded = hdrs[i].dwBytesRecorded;
        if (recorded > 0 && !muted.load()) {
          SOCKET s = INVALID_SOCKET;
          sockaddr_in dst{};
          {
            std::lock_guard<std::mutex> guard(lock);
            s = sock;
            dst = target_addr;
          }
          if (s != INVALID_SOCKET) {
            const DWORD send_len =
                std::min<DWORD>(recorded, static_cast<DWORD>(chunk_bytes));
            std::memcpy(packet.data() + 4, pcm_bufs[i].data(), send_len);
            sendto(s, packet.data(), static_cast<int>(4 + send_len), 0,
                   reinterpret_cast<const sockaddr*>(&dst), sizeof(dst));
          }
        }
        hdrs[i].dwBytesRecorded = 0;
        if (streaming.load() && !disposed.load()) {
          waveInAddBuffer(hwi, &hdrs[i], sizeof(WAVEHDR));
        }
      }
    }

    waveInReset(hwi);
    for (int i = 0; i < kNumCaptureBuffers; ++i) {
      waveInUnprepareHeader(hwi, &hdrs[i], sizeof(WAVEHDR));
    }
    waveInClose(hwi);
    CloseHandle(evt);
  }

  static HWAVEOUT OpenPlayDevice(int rate, HANDLE evt) {
    HWAVEOUT hwo = nullptr;
    WAVEFORMATEX wf = MakeMonoPcm16Format(rate);
    if (waveOutOpen(&hwo, WAVE_MAPPER, &wf, reinterpret_cast<DWORD_PTR>(evt),
                    0, CALLBACK_EVENT) == MMSYSERR_NOERROR) {
      return hwo;
    }
    return nullptr;
  }

  void RunPlaybackLoop() {
    HANDLE evt = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!evt) return;

    int active_rate = 48000;
    HWAVEOUT hwo = OpenPlayDevice(active_rate, evt);
    if (!hwo) {
      active_rate = 16000;
      hwo = OpenPlayDevice(active_rate, evt);
    }
    if (!hwo) {
      CloseHandle(evt);
      return;
    }

    std::vector<std::vector<char>> play_bufs(kNumPlayBuffers);
    std::vector<WAVEHDR> hdrs(kNumPlayBuffers);
    auto init_buffers = [&]() {
      for (int i = 0; i < kNumPlayBuffers; ++i) {
        play_bufs[i].assign(2048, 0);
        std::memset(&hdrs[i], 0, sizeof(WAVEHDR));
        hdrs[i].lpData = play_bufs[i].data();
        hdrs[i].dwBufferLength = 0;
        hdrs[i].dwFlags = WHDR_DONE;
      }
    };
    init_buffers();

    auto close_play = [&]() {
      if (!hwo) return;
      waveOutReset(hwo);
      for (int i = 0; i < kNumPlayBuffers; ++i) {
        if ((hdrs[i].dwFlags & WHDR_PREPARED) != 0) {
          waveOutUnprepareHeader(hwo, &hdrs[i], sizeof(WAVEHDR));
        }
      }
      waveOutClose(hwo);
      hwo = nullptr;
    };

    int next_idx = 0;
    std::vector<char> recv_buf(2048);

    while (streaming.load() && !disposed.load()) {
      SOCKET s = INVALID_SOCKET;
      ULONG expected_ip = 0;
      {
        std::lock_guard<std::mutex> guard(lock);
        s = sock;
        expected_ip = target_addr.sin_addr.s_addr;
      }
      if (s == INVALID_SOCKET) break;

      sockaddr_in from{};
      int from_len = sizeof(from);
      const int n = recvfrom(s, recv_buf.data(),
                             static_cast<int>(recv_buf.size()), 0,
                             reinterpret_cast<sockaddr*>(&from), &from_len);
      if (n <= 0) continue;
      if (from.sin_addr.s_addr != expected_ip) continue;

      int off = 0;
      int len = n;
      int pkt_rate = 16000;
      if (len >= 4 && static_cast<uint8_t>(recv_buf[0]) == 0x54 &&
          static_cast<uint8_t>(recv_buf[1]) == 0x41) {
        pkt_rate = CodeToSampleRate(static_cast<uint8_t>(recv_buf[2]));
        off = 4;
        len -= 4;
      }
      if (len <= 0 || len > static_cast<int>(play_bufs[0].size())) continue;

      if (pkt_rate != active_rate) {
        close_play();
        hwo = OpenPlayDevice(pkt_rate, evt);
        if (!hwo) break;
        active_rate = pkt_rate;
        init_buffers();
        next_idx = 0;
      }

      WAVEHDR& h = hdrs[next_idx];
      if ((h.dwFlags & WHDR_DONE) == 0 && (h.dwFlags & WHDR_PREPARED) != 0) {
        // Wait briefly for ring slot to finish; drop if stalled to keep low latency.
        WaitForSingleObject(evt, 12);
        if ((h.dwFlags & WHDR_DONE) == 0) continue;
      }
      if ((h.dwFlags & WHDR_PREPARED) != 0) {
        waveOutUnprepareHeader(hwo, &h, sizeof(WAVEHDR));
      }
      std::memcpy(play_bufs[next_idx].data(), recv_buf.data() + off,
                  static_cast<size_t>(len));
      h.lpData = play_bufs[next_idx].data();
      h.dwBufferLength = static_cast<DWORD>(len);
      h.dwFlags = 0;
      if (waveOutPrepareHeader(hwo, &h, sizeof(WAVEHDR)) == MMSYSERR_NOERROR) {
        waveOutWrite(hwo, &h, sizeof(WAVEHDR));
      }
      next_idx = (next_idx + 1) % kNumPlayBuffers;
    }

    close_play();
    CloseHandle(evt);
  }
};

WinAudioStream::WinAudioStream(flutter::BinaryMessenger* messenger)
    : impl_(std::make_shared<Impl>()) {
  impl_->channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "com.tapsend.app/win_audio",
          &flutter::StandardMethodCodec::GetInstance());

  std::weak_ptr<Impl> weak_impl = impl_;
  impl_->channel->SetMethodCallHandler(
      [weak_impl](
          const flutter::MethodCall<flutter::EncodableValue>& call,
          std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
              result) {
        auto impl = weak_impl.lock();
        if (!impl || impl->disposed.load()) {
          result->Success(flutter::EncodableValue(false));
          return;
        }
        const std::string& method = call.method_name();
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

        if (method == "startVoiceStream") {
          std::string target_ip;
          int port = 45457;
          if (args) {
            auto ip_it = args->find(flutter::EncodableValue("targetIp"));
            if (ip_it != args->end()) {
              if (const auto* s = std::get_if<std::string>(&ip_it->second)) {
                target_ip = *s;
              }
            }
            auto p_it = args->find(flutter::EncodableValue("port"));
            if (p_it != args->end()) {
              if (const auto* i32 = std::get_if<int32_t>(&p_it->second)) {
                port = *i32;
              } else if (const auto* i64 = std::get_if<int64_t>(&p_it->second)) {
                port = static_cast<int>(*i64);
              }
            }
          }
          impl->StartStream(target_ip, port);
          result->Success(flutter::EncodableValue(true));
          return;
        }
        if (method == "stopVoiceStream") {
          impl->StopStream();
          result->Success(flutter::EncodableValue(true));
          return;
        }
        if (method == "setVoiceMute") {
          bool muted = false;
          if (args) {
            auto m_it = args->find(flutter::EncodableValue("muted"));
            if (m_it != args->end()) {
              if (const auto* b = std::get_if<bool>(&m_it->second)) {
                muted = *b;
              }
            }
          }
          impl->muted.store(muted);
          result->Success(flutter::EncodableValue(true));
          return;
        }
        result->NotImplemented();
      });
}

WinAudioStream::~WinAudioStream() { Shutdown(); }

void WinAudioStream::Shutdown() {
  if (!impl_ || impl_->disposed.exchange(true)) return;
  impl_->StopStream();
  if (impl_->channel) {
    impl_->channel->SetMethodCallHandler(nullptr);
    impl_->channel.reset();
  }
}
