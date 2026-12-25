#include "win_camera_stream.h"

#include <flutter/event_stream_handler_functions.h>
#include <flutter/standard_method_codec.h>

#include <dshow.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <objbase.h>
#include <wincodec.h>
#include <wrl/client.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <thread>
#include <vector>

namespace {

using Microsoft::WRL::ComPtr;

constexpr size_t kMaxEncodedJpegBytes = 2097000;
constexpr DWORD kFirstVideoStream =
    static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM);

bool IsSupportedVideoSubtype(const GUID& subtype) {
  return subtype == MFVideoFormat_MJPG || subtype == MFVideoFormat_NV12 ||
         subtype == MFVideoFormat_YUY2 || subtype == MFVideoFormat_RGB32 ||
         subtype == MFVideoFormat_RGB24 || subtype == MFVideoFormat_IYUV ||
         subtype == MFVideoFormat_I420 || subtype == MFVideoFormat_YV12 ||
         subtype == MFVideoFormat_UYVY;
}

double ExtractFrameRate(IMFMediaType* mt) {
  UINT32 num = 0;
  UINT32 den = 0;
  if (SUCCEEDED(MFGetAttributeRatio(mt, MF_MT_FRAME_RATE, &num, &den)) &&
      den > 0) {
    return static_cast<double>(num) / static_cast<double>(den);
  }
  return 30.0;
}

bool EncodeNv12PlanarToJpeg(IWICImagingFactory* wic,
                           const uint8_t* y_plane,
                           const uint8_t* uv_plane,
                           UINT32 width,
                           UINT32 height,
                           float quality,
                           std::vector<uint8_t>& out_jpeg) {
  if (!wic || !y_plane || !uv_plane || width < 4 || height < 4 ||
      (width & 1u) != 0 || (height & 1u) != 0) {
    return false;
  }

  ComPtr<IStream> stream;
  if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &stream)) || !stream) {
    return false;
  }
  ComPtr<IWICBitmapEncoder> encoder;
  if (FAILED(wic->CreateEncoder(GUID_ContainerFormatJpeg, nullptr, &encoder)) ||
      !encoder) {
    return false;
  }
  if (FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache))) {
    return false;
  }

  ComPtr<IWICBitmapFrameEncode> frame;
  ComPtr<IPropertyBag2> props;
  if (FAILED(encoder->CreateNewFrame(&frame, &props)) || !frame) {
    return false;
  }
  if (props) {
    PROPBAG2 opts[2]{};
    VARIANT vals[2]{};
    opts[0].pstrName = const_cast<LPOLESTR>(L"ImageQuality");
    VariantInit(&vals[0]);
    vals[0].vt = VT_R4;
    vals[0].fltVal = std::clamp(quality, 0.45f, 0.95f);
    // Native 4:2:0 matches NV12 camera output directly (zero YUV->RGB->YUV loss).
    opts[1].pstrName = const_cast<LPOLESTR>(L"JpegYCrCbSubsampling");
    VariantInit(&vals[1]);
    vals[1].vt = VT_UI1;
    vals[1].bVal = WICJpegYCrCbSubsampling420;
    props->Write(2, opts, vals);
  }
  if (FAILED(frame->Initialize(props.Get())) ||
      FAILED(frame->SetSize(width, height))) {
    return false;
  }

  ComPtr<IWICPlanarBitmapFrameEncode> planar;
  if (FAILED(frame.As(&planar)) || !planar) {
    return false;
  }

  ComPtr<IWICBitmap> bm_y;
  ComPtr<IWICBitmap> bm_uv;
  if (FAILED(wic->CreateBitmapFromMemory(
          width, height, GUID_WICPixelFormat8bppY, width, width * height,
          const_cast<BYTE*>(y_plane), &bm_y)) ||
      !bm_y) {
    return false;
  }
  if (FAILED(wic->CreateBitmapFromMemory(
          width / 2u, height / 2u, GUID_WICPixelFormat16bppCbCr, width,
          width * (height / 2u), const_cast<BYTE*>(uv_plane), &bm_uv)) ||
      !bm_uv) {
    return false;
  }

  IWICBitmapSource* sources[2] = {bm_y.Get(), bm_uv.Get()};
  if (FAILED(planar->WriteSource(sources, 2, nullptr)) ||
      FAILED(frame->Commit()) || FAILED(encoder->Commit())) {
    return false;
  }

  HGLOBAL hmem = nullptr;
  if (FAILED(GetHGlobalFromStream(stream.Get(), &hmem)) || !hmem) {
    return false;
  }
  const SIZE_T mem_size = GlobalSize(hmem);
  if (mem_size < 4) return false;
  void* ptr = GlobalLock(hmem);
  if (!ptr) return false;
  out_jpeg.resize(static_cast<size_t>(mem_size));
  std::copy_n(static_cast<const uint8_t*>(ptr), static_cast<size_t>(mem_size),
              out_jpeg.data());
  GlobalUnlock(hmem);
  return true;
}

// Motion-adaptive temporal EMA + bilateral-clamped 5-tap spatial denoiser for NV12.
// Complexity: O(width * height) integer ops, zero per-frame allocations.
void DenoiseNv12Frame(const uint8_t* src_y,
                      const uint8_t* src_uv,
                      UINT32 width,
                      UINT32 height,
                      UINT32 stride,
                      uint8_t* prev_y,
                      uint8_t* prev_uv,
                      bool has_prev,
                      uint8_t* out_y,
                      uint8_t* out_uv) {
  const UINT32 ch = height / 2u;
  if (!has_prev) {
    for (UINT32 y = 0; y < height; ++y) {
      std::copy_n(src_y + static_cast<size_t>(y) * stride, width,
                  prev_y + static_cast<size_t>(y) * width);
    }
    for (UINT32 y = 0; y < ch; ++y) {
      std::copy_n(src_uv + static_cast<size_t>(y) * stride, width,
                  prev_uv + static_cast<size_t>(y) * width);
    }
  } else {
    for (UINT32 y = 0; y < height; ++y) {
      const uint8_t* s = src_y + static_cast<size_t>(y) * stride;
      uint8_t* p = prev_y + static_cast<size_t>(y) * width;
      for (UINT32 x = 0; x < width; ++x) {
        const int cur = s[x];
        const int prv = p[x];
        const int d = cur - prv;
        const int ad = d < 0 ? -d : d;
        if (ad <= 6) {
          p[x] = static_cast<uint8_t>((prv * 5 + cur * 3 + 4) >> 3);
        } else if (ad <= 12) {
          p[x] = static_cast<uint8_t>((prv + cur + 1) >> 1);
        } else if (ad <= 18) {
          p[x] = static_cast<uint8_t>((prv + cur * 3 + 2) >> 2);
        } else {
          p[x] = static_cast<uint8_t>(cur);
        }
      }
    }
    for (UINT32 y = 0; y < ch; ++y) {
      const uint8_t* s = src_uv + static_cast<size_t>(y) * stride;
      uint8_t* p = prev_uv + static_cast<size_t>(y) * width;
      for (UINT32 x = 0; x < width; ++x) {
        const int cur = s[x];
        const int prv = p[x];
        const int d = cur - prv;
        const int ad = d < 0 ? -d : d;
        if (ad <= 10) {
          p[x] = static_cast<uint8_t>((prv * 5 + cur * 3 + 4) >> 3);
        } else if (ad <= 20) {
          p[x] = static_cast<uint8_t>((prv + cur + 1) >> 1);
        } else {
          p[x] = static_cast<uint8_t>(cur);
        }
      }
    }
  }

  // Bilateral-clamped 5-tap Y spatial smooth (preserves edges while clearing flat speckle).
  std::copy_n(prev_y, width, out_y);
  std::copy_n(prev_y + static_cast<size_t>(height - 1u) * width, width,
              out_y + static_cast<size_t>(height - 1u) * width);
  constexpr int kLumaThr = 12;
  for (UINT32 y = 1; y < height - 1u; ++y) {
    const uint8_t* r0 = prev_y + static_cast<size_t>(y - 1u) * width;
    const uint8_t* r1 = prev_y + static_cast<size_t>(y) * width;
    const uint8_t* r2 = prev_y + static_cast<size_t>(y + 1u) * width;
    uint8_t* o = out_y + static_cast<size_t>(y) * width;
    o[0] = r1[0];
    o[width - 1u] = r1[width - 1u];
    for (UINT32 x = 1; x < width - 1u; ++x) {
      const int c = r1[x];
      int l = r1[x - 1u];
      int r = r1[x + 1u];
      int u = r0[x];
      int d = r2[x];
      const int dl = l - c;
      const int dr = r - c;
      const int du = u - c;
      const int dd = d - c;
      l = ((dl < 0 ? -dl : dl) <= kLumaThr) ? l : c;
      r = ((dr < 0 ? -dr : dr) <= kLumaThr) ? r : c;
      u = ((du < 0 ? -du : du) <= kLumaThr) ? u : c;
      d = ((dd < 0 ? -dd : dd) <= kLumaThr) ? d : c;
      o[x] = static_cast<uint8_t>((c * 4 + l + r + u + d + 4) >> 3);
    }
  }

  // Bilateral-clamped 5-tap interleaved CbCr smooth (step=2 keeps Cb/Cr separate).
  std::copy_n(prev_uv, width, out_uv);
  std::copy_n(prev_uv + static_cast<size_t>(ch - 1u) * width, width,
              out_uv + static_cast<size_t>(ch - 1u) * width);
  constexpr int kChromaThr = 14;
  for (UINT32 y = 1; y < ch - 1u; ++y) {
    const uint8_t* r0 = prev_uv + static_cast<size_t>(y - 1u) * width;
    const uint8_t* r1 = prev_uv + static_cast<size_t>(y) * width;
    const uint8_t* r2 = prev_uv + static_cast<size_t>(y + 1u) * width;
    uint8_t* o = out_uv + static_cast<size_t>(y) * width;
    o[0] = r1[0];
    o[1] = r1[1];
    o[width - 2u] = r1[width - 2u];
    o[width - 1u] = r1[width - 1u];
    for (UINT32 x = 2; x < width - 2u; ++x) {
      const int c = r1[x];
      int l = r1[x - 2u];
      int r = r1[x + 2u];
      int u = r0[x];
      int d = r2[x];
      const int dl = l - c;
      const int dr = r - c;
      const int du = u - c;
      const int dd = d - c;
      l = ((dl < 0 ? -dl : dl) <= kChromaThr) ? l : c;
      r = ((dr < 0 ? -dr : dr) <= kChromaThr) ? r : c;
      u = ((du < 0 ? -du : du) <= kChromaThr) ? u : c;
      d = ((dd < 0 ? -dd : dd) <= kChromaThr) ? d : c;
      o[x] = static_cast<uint8_t>((c * 4 + l + r + u + d + 4) >> 3);
    }
  }
}

bool EncodeRgb32ToJpeg(IWICImagingFactory* wic,
                       const uint8_t* src_bytes,
                       UINT32 width,
                       UINT32 height,
                       INT32 stride,
                       float quality,
                       std::vector<uint8_t>& out_jpeg) {
  if (!wic || !src_bytes || width == 0 || height == 0) return false;

  const UINT32 row_bytes = width * 4u;
  const UINT32 abs_stride =
      static_cast<UINT32>(stride < 0 ? -stride : stride);
  if (abs_stride < row_bytes) return false;

  // Normalize negative (bottom-up) stride to top-down RGB32 before feeding WIC.
  std::vector<uint8_t> flipped;
  const uint8_t* pixels = src_bytes;
  UINT32 use_stride = abs_stride;
  if (stride < 0) {
    flipped.resize(static_cast<size_t>(row_bytes) * static_cast<size_t>(height));
    for (UINT32 y = 0; y < height; ++y) {
      const uint8_t* src_row =
          src_bytes + static_cast<size_t>(height - 1u - y) * abs_stride;
      uint8_t* dst_row = flipped.data() + static_cast<size_t>(y) * row_bytes;
      std::copy_n(src_row, row_bytes, dst_row);
    }
    pixels = flipped.data();
    use_stride = row_bytes;
  }

  ComPtr<IStream> stream;
  if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, &stream)) || !stream) {
    return false;
  }

  ComPtr<IWICBitmapEncoder> encoder;
  if (FAILED(wic->CreateEncoder(GUID_ContainerFormatJpeg, nullptr, &encoder)) ||
      !encoder) {
    return false;
  }
  if (FAILED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache))) {
    return false;
  }

  ComPtr<IWICBitmapFrameEncode> frame;
  ComPtr<IPropertyBag2> props;
  if (FAILED(encoder->CreateNewFrame(&frame, &props)) || !frame) {
    return false;
  }
  if (props) {
    PROPBAG2 opts[2]{};
    VARIANT vals[2]{};
    opts[0].pstrName = const_cast<LPOLESTR>(L"ImageQuality");
    VariantInit(&vals[0]);
    vals[0].vt = VT_R4;
    vals[0].fltVal = std::clamp(quality, 0.45f, 0.95f);
    // 4:2:2 chroma subsampling keeps skin tones and edges noticeably cleaner than 4:2:0.
    opts[1].pstrName = const_cast<LPOLESTR>(L"JpegYCrCbSubsampling");
    VariantInit(&vals[1]);
    vals[1].vt = VT_UI1;
    vals[1].bVal = WICJpegYCrCbSubsampling422;
    props->Write(2, opts, vals);
  }
  if (FAILED(frame->Initialize(props.Get()))) {
    return false;
  }
  if (FAILED(frame->SetSize(width, height))) {
    return false;
  }
  WICPixelFormatGUID pf = GUID_WICPixelFormat24bppBGR;
  if (FAILED(frame->SetPixelFormat(&pf))) {
    return false;
  }

  ComPtr<IWICBitmap> bitmap;
  if (FAILED(wic->CreateBitmapFromMemory(
          width, height, GUID_WICPixelFormat32bppBGR, use_stride,
          use_stride * height, const_cast<BYTE*>(pixels), &bitmap)) ||
      !bitmap) {
    return false;
  }

  if (FAILED(frame->WriteSource(bitmap.Get(), nullptr))) {
    return false;
  }
  if (FAILED(frame->Commit()) || FAILED(encoder->Commit())) {
    return false;
  }

  HGLOBAL hmem = nullptr;
  if (FAILED(GetHGlobalFromStream(stream.Get(), &hmem)) || !hmem) {
    return false;
  }
  const SIZE_T mem_size = GlobalSize(hmem);
  if (mem_size < 4) return false;
  void* ptr = GlobalLock(hmem);
  if (!ptr) return false;
  out_jpeg.resize(static_cast<size_t>(mem_size));
  std::copy_n(static_cast<const uint8_t*>(ptr), static_cast<size_t>(mem_size),
              out_jpeg.data());
  GlobalUnlock(hmem);
  return true;
}

}  // namespace

struct WinCameraStream::Impl
    : public std::enable_shared_from_this<WinCameraStream::Impl> {
  HWND hwnd = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      method_channel;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> event_channel;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> event_sink;

  std::mutex ui_mutex;
  std::deque<std::function<void()>> ui_queue;
  std::atomic<int> pending_frames{0};

  std::mutex thread_mutex;
  std::thread worker;
  std::atomic<bool> stop_requested{false};
  std::atomic<bool> disposed{false};
  std::atomic<bool> send_enabled{true};
  std::atomic<int> active_width{0};
  std::atomic<int> active_height{0};
  std::atomic<int> active_fps{0};

  void PostToUi(std::function<void()> fn) {
    if (disposed.load()) return;
    {
      std::lock_guard<std::mutex> lock(ui_mutex);
      ui_queue.push_back(std::move(fn));
    }
    if (hwnd != nullptr) {
      PostMessageW(hwnd, kWinCameraEventWindowMessage, 0, 0);
    }
  }

  void PostFrame(std::vector<uint8_t> jpeg, int w, int h, int fps) {
    if (disposed.load() || stop_requested.load()) return;
    // Keep at most 2 frames in flight so UI preview and WebSocket latency stay crisp.
    if (pending_frames.load() >= 2) return;
    pending_frames.fetch_add(1);
    auto weak = weak_from_this();
    PostToUi([weak, bytes = std::move(jpeg), w, h, fps]() mutable {
      auto self = weak.lock();
      if (!self) return;
      self->pending_frames.fetch_sub(1);
      if (self->disposed.load() || !self->event_sink) return;
      flutter::EncodableMap m;
      m[flutter::EncodableValue("bytes")] =
          flutter::EncodableValue(std::move(bytes));
      m[flutter::EncodableValue("width")] = flutter::EncodableValue(w);
      m[flutter::EncodableValue("height")] = flutter::EncodableValue(h);
      m[flutter::EncodableValue("fps")] = flutter::EncodableValue(fps);
      self->event_sink->Success(flutter::EncodableValue(std::move(m)));
    });
  }

  void StopWorker() {
    stop_requested.store(true);
    std::thread to_join;
    {
      std::lock_guard<std::mutex> lock(thread_mutex);
      if (worker.joinable()) {
        to_join = std::move(worker);
      }
    }
    if (to_join.joinable()) {
      to_join.join();
    }
    active_width.store(0);
    active_height.store(0);
    active_fps.store(0);
  }

  bool ConfigureReader(IMFSourceReader* reader,
                       UINT32 target_w,
                       UINT32 target_h,
                       int target_fps,
                       bool& out_is_mjpg,
                       bool& out_is_nv12,
                       UINT32& out_w,
                       UINT32& out_h,
                       int& out_fps,
                       INT32& out_stride) {
    out_is_mjpg = false;
    out_is_nv12 = false;
    out_w = target_w;
    out_h = target_h;
    out_fps = target_fps;
    out_stride = static_cast<INT32>(target_w * 4u);

    const double target_pixels =
        static_cast<double>(target_w) * static_cast<double>(target_h);
    double best_score = 1e18;
    ComPtr<IMFMediaType> best_type;
    GUID best_subtype = GUID_NULL;
    UINT32 best_w = 0;
    UINT32 best_h = 0;
    UINT32 best_fps_num = static_cast<UINT32>(target_fps);
    UINT32 best_fps_den = 1u;
    double best_fps = static_cast<double>(target_fps);

    for (DWORD idx = 0;; ++idx) {
      ComPtr<IMFMediaType> mt;
      HRESULT hr = reader->GetNativeMediaType(
          kFirstVideoStream, idx, &mt);
      if (hr == MF_E_NO_MORE_TYPES || FAILED(hr) || !mt) break;

      GUID subtype = GUID_NULL;
      if (FAILED(mt->GetGUID(MF_MT_SUBTYPE, &subtype)) ||
          !IsSupportedVideoSubtype(subtype)) {
        continue;
      }

      UINT32 w = 0;
      UINT32 h = 0;
      if (FAILED(MFGetAttributeSize(mt.Get(), MF_MT_FRAME_SIZE, &w, &h)) ||
          w < 160 || h < 120) {
        continue;
      }

      UINT32 num = 0;
      UINT32 den = 0;
      double fps = 30.0;
      if (SUCCEEDED(MFGetAttributeRatio(mt.Get(), MF_MT_FRAME_RATE, &num, &den)) &&
          den > 0) {
        fps = static_cast<double>(num) / static_cast<double>(den);
      } else {
        num = 30u;
        den = 1u;
      }

      const double pixels = static_cast<double>(w) * static_cast<double>(h);
      const double pixel_diff = std::abs(pixels - target_pixels) / target_pixels;
      // Resolution is primary so selecting 1080p never silently drops to 720p/480p.
      const double res_penalty =
          pixel_diff * 260.0 + (pixels > target_pixels * 1.15 ? 80.0 : 0.0);

      double fps_penalty = 0.0;
      if (fps + 0.5 < static_cast<double>(target_fps)) {
        fps_penalty = (static_cast<double>(target_fps) - fps) * 2.0;
      } else {
        fps_penalty = (fps - static_cast<double>(target_fps)) * 0.4;
      }

      // Prefer native uncompressed NV12 for <=30 FPS so we skip MF RGB32 conversion
      // and run direct temporal+spatial denoising + planar 4:2:0 WIC JPEG encoding.
      // Favor hardware MJPG for 60 FPS where USB bandwidth usually requires MJPG.
      double codec_bonus = 0.0;
      if (target_fps >= 60) {
        codec_bonus = (subtype == MFVideoFormat_MJPG)
                          ? -10.0
                          : ((subtype == MFVideoFormat_NV12) ? -6.0 : 0.0);
      } else {
        if (subtype == MFVideoFormat_NV12) {
          codec_bonus = -12.0;
        } else {
          const bool is_uncompressed =
              (subtype == MFVideoFormat_YUY2 || subtype == MFVideoFormat_RGB32 ||
               subtype == MFVideoFormat_RGB24 || subtype == MFVideoFormat_I420 ||
               subtype == MFVideoFormat_IYUV);
          codec_bonus = is_uncompressed ? -8.0 : 0.0;
        }
      }
      const double score = res_penalty + fps_penalty + codec_bonus;

      if (score < best_score) {
        best_score = score;
        best_type = mt;
        best_subtype = subtype;
        best_w = w;
        best_h = h;
        best_fps_num = num;
        best_fps_den = den;
        best_fps = fps;
      }
    }

    if (best_type && best_subtype == MFVideoFormat_MJPG) {
      if (SUCCEEDED(reader->SetCurrentMediaType(
              kFirstVideoStream, nullptr, best_type.Get()))) {
        out_is_mjpg = true;
        out_is_nv12 = false;
        out_w = best_w;
        out_h = best_h;
        out_fps = (std::max)(1, static_cast<int>(std::lround(best_fps)));
        out_stride = static_cast<INT32>(best_w * 4u);
        return true;
      }
    }

    if (best_type && best_subtype == MFVideoFormat_NV12 &&
        best_w >= 4 && best_h >= 4 && (best_w & 1u) == 0 && (best_h & 1u) == 0) {
      if (SUCCEEDED(reader->SetCurrentMediaType(
              kFirstVideoStream, nullptr, best_type.Get()))) {
        ComPtr<IMFMediaType> current;
        UINT32 cw = best_w;
        UINT32 ch = best_h;
        INT32 cstride = static_cast<INT32>(best_w);
        int cfps = (std::max)(1, static_cast<int>(std::lround(best_fps)));
        if (SUCCEEDED(reader->GetCurrentMediaType(
                kFirstVideoStream, &current)) &&
            current) {
          UINT32 rw = 0;
          UINT32 rh = 0;
          if (SUCCEEDED(MFGetAttributeSize(current.Get(), MF_MT_FRAME_SIZE, &rw, &rh)) &&
              rw >= 4 && rh >= 4) {
            cw = rw;
            ch = rh;
          }
          cfps = (std::max)(1, static_cast<int>(std::lround(ExtractFrameRate(current.Get()))));
          UINT32 stride_u32 = 0;
          if (SUCCEEDED(current->GetUINT32(MF_MT_DEFAULT_STRIDE, &stride_u32))) {
            cstride = static_cast<INT32>(stride_u32);
          } else {
            cstride = static_cast<INT32>(cw);
          }
        }
        if ((cw & 1u) == 0 && (ch & 1u) == 0 &&
            cstride >= static_cast<INT32>(cw)) {
          out_is_mjpg = false;
          out_is_nv12 = true;
          out_w = cw;
          out_h = ch;
          out_fps = cfps;
          out_stride = cstride;
          return true;
        }
      }
    }

    // Fallback: ask Media Foundation to convert the best native stream to RGB32 in memory.
    ComPtr<IMFMediaType> rgb_type;
    if (FAILED(MFCreateMediaType(&rgb_type)) || !rgb_type) return false;
    if (FAILED(rgb_type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video)) ||
        FAILED(rgb_type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32))) {
      return false;
    }
    const UINT32 use_w = best_w > 0 ? best_w : target_w;
    const UINT32 use_h = best_h > 0 ? best_h : target_h;
    MFSetAttributeSize(rgb_type.Get(), MF_MT_FRAME_SIZE, use_w, use_h);
    MFSetAttributeRatio(rgb_type.Get(), MF_MT_FRAME_RATE, best_fps_num,
                        best_fps_den);
    if (FAILED(reader->SetCurrentMediaType(
            kFirstVideoStream, nullptr, rgb_type.Get()))) {
      // Retry without explicit size/rate if the driver only supports default output negotiation.
      ComPtr<IMFMediaType> basic_rgb;
      if (FAILED(MFCreateMediaType(&basic_rgb)) || !basic_rgb) return false;
      basic_rgb->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
      basic_rgb->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32);
      if (FAILED(reader->SetCurrentMediaType(
              kFirstVideoStream, nullptr, basic_rgb.Get()))) {
        return false;
      }
    }

    ComPtr<IMFMediaType> current;
    if (SUCCEEDED(reader->GetCurrentMediaType(
            kFirstVideoStream, &current)) &&
        current) {
      UINT32 cw = 0;
      UINT32 ch = 0;
      if (SUCCEEDED(MFGetAttributeSize(current.Get(), MF_MT_FRAME_SIZE, &cw, &ch)) &&
          cw > 0 && ch > 0) {
        out_w = cw;
        out_h = ch;
      }
      out_fps = (std::max)(1, static_cast<int>(std::lround(ExtractFrameRate(current.Get()))));
      UINT32 stride_u32 = 0;
      if (SUCCEEDED(current->GetUINT32(MF_MT_DEFAULT_STRIDE, &stride_u32))) {
        out_stride = static_cast<INT32>(stride_u32);
      } else {
        out_stride = static_cast<INT32>(out_w * 4u);
      }
    } else {
      out_w = use_w;
      out_h = use_h;
      out_fps = (std::max)(1, static_cast<int>(std::lround(best_fps)));
      out_stride = static_cast<INT32>(out_w * 4u);
    }
    return true;
  }

  void StartCamera(
      int target_w,
      int target_h,
      int target_fps,
      int quality_pct,
      int camera_index,
      std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
    StopWorker();
    stop_requested.store(false);
    send_enabled.store(true);

    const UINT32 req_w = static_cast<UINT32>(std::clamp(target_w, 320, 1920));
    const UINT32 req_h = static_cast<UINT32>(std::clamp(target_h, 240, 1080));
    const int req_fps = std::clamp(target_fps, 10, 60);
    const float quality =
        std::clamp(static_cast<float>(quality_pct) / 100.0f, 0.45f, 0.94f);
    const int64_t min_interval_us =
        static_cast<int64_t>((std::max)(1, 1000000 / req_fps));

    auto self = shared_from_this();
    auto ready_sent = std::make_shared<std::atomic<bool>>(false);
    auto finish_start = [self, result, ready_sent](bool ok, int w, int h,
                                                   int fps, int cam_count) {
      if (ready_sent->exchange(true)) return;
      self->PostToUi([result, ok, w, h, fps, cam_count]() {
        flutter::EncodableMap m;
        m[flutter::EncodableValue("ok")] = flutter::EncodableValue(ok);
        m[flutter::EncodableValue("width")] = flutter::EncodableValue(w);
        m[flutter::EncodableValue("height")] = flutter::EncodableValue(h);
        m[flutter::EncodableValue("fps")] = flutter::EncodableValue(fps);
        m[flutter::EncodableValue("cameraCount")] =
            flutter::EncodableValue(cam_count);
        result->Success(flutter::EncodableValue(std::move(m)));
      });
    };

    std::lock_guard<std::mutex> lock(thread_mutex);
    worker = std::thread([self, req_w, req_h, req_fps, quality, camera_index,
                          min_interval_us, finish_start]() {
      const HRESULT com_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
      const bool com_owned = SUCCEEDED(com_hr);
      const HRESULT mf_hr = MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
      const bool mf_owned = SUCCEEDED(mf_hr);

      auto cleanup = [&]() {
        if (mf_owned) MFShutdown();
        if (com_owned) CoUninitialize();
      };

      if (!mf_owned) {
        finish_start(false, 0, 0, 0, 0);
        cleanup();
        return;
      }

      ComPtr<IMFAttributes> enum_attrs;
      if (FAILED(MFCreateAttributes(&enum_attrs, 1)) || !enum_attrs) {
        finish_start(false, 0, 0, 0, 0);
        cleanup();
        return;
      }
      enum_attrs->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE,
                          MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);

      IMFActivate** devices = nullptr;
      UINT32 device_count = 0;
      if (FAILED(MFEnumDeviceSources(enum_attrs.Get(), &devices, &device_count)) ||
          device_count == 0 || !devices) {
        if (devices) CoTaskMemFree(devices);
        finish_start(false, 0, 0, 0, 0);
        cleanup();
        return;
      }

      const UINT32 chosen_idx =
          static_cast<UINT32>(std::clamp(camera_index, 0,
                                         static_cast<int>(device_count - 1)));
      ComPtr<IMFMediaSource> source;
      const HRESULT act_hr =
          devices[chosen_idx]->ActivateObject(IID_PPV_ARGS(&source));
      for (UINT32 i = 0; i < device_count; ++i) {
        devices[i]->Release();
      }
      CoTaskMemFree(devices);

      if (FAILED(act_hr) || !source) {
        finish_start(false, 0, 0, 0, static_cast<int>(device_count));
        cleanup();
        return;
      }

      // Gently soften excessive driver sharpening (which amplifies indoor ISO grain).
      // Leave CameraControl_Exposure on Auto so dim rooms never turn pitch black.
      ComPtr<IAMVideoProcAmp> proc_amp;
      long orig_sharpness = 0;
      long orig_sharpness_flags = 0;
      bool restored_sharpness_needed = false;
      if (SUCCEEDED(source.As(&proc_amp)) && proc_amp) {
        long mn = 0, mx = 0, step = 0, def_val = 0, caps = 0;
        if (SUCCEEDED(proc_amp->GetRange(VideoProcAmp_Sharpness, &mn, &mx, &step,
                                         &def_val, &caps)) &&
            SUCCEEDED(proc_amp->Get(VideoProcAmp_Sharpness, &orig_sharpness,
                                    &orig_sharpness_flags)) &&
            (caps & VideoProcAmp_Flags_Manual) != 0 && orig_sharpness >= 2) {
          const long gentle = std::clamp(1L, mn, mx);
          if (gentle < orig_sharpness &&
              SUCCEEDED(proc_amp->Set(VideoProcAmp_Sharpness, gentle,
                                      VideoProcAmp_Flags_Manual))) {
            restored_sharpness_needed = true;
          }
        }
      }
      auto restore_camera_props = [&]() {
        if (restored_sharpness_needed && proc_amp) {
          proc_amp->Set(VideoProcAmp_Sharpness, orig_sharpness,
                        orig_sharpness_flags);
          restored_sharpness_needed = false;
        }
      };

      ComPtr<IMFAttributes> reader_attrs;
      MFCreateAttributes(&reader_attrs, 2);
      if (reader_attrs) {
        reader_attrs->SetUINT32(MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, TRUE);
        reader_attrs->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
      }

      ComPtr<IMFSourceReader> reader;
      if (FAILED(MFCreateSourceReaderFromMediaSource(
              source.Get(), reader_attrs.Get(), &reader)) ||
          !reader) {
        restore_camera_props();
        proc_amp.Reset();
        reader_attrs.Reset();
        reader.Reset();
        source->Shutdown();
        source.Reset();
        finish_start(false, 0, 0, 0, static_cast<int>(device_count));
        cleanup();
        return;
      }

      bool is_mjpg = false;
      bool is_nv12 = false;
      UINT32 out_w = req_w;
      UINT32 out_h = req_h;
      int out_fps = req_fps;
      INT32 out_stride = static_cast<INT32>(req_w * 4u);
      if (!self->ConfigureReader(reader.Get(), req_w, req_h, req_fps, is_mjpg,
                                 is_nv12, out_w, out_h, out_fps, out_stride)) {
        restore_camera_props();
        proc_amp.Reset();
        reader_attrs.Reset();
        reader.Reset();
        source->Shutdown();
        source.Reset();
        finish_start(false, 0, 0, 0, static_cast<int>(device_count));
        cleanup();
        return;
      }

      ComPtr<IWICImagingFactory> wic;
      if (!is_mjpg) {
        if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                    CLSCTX_INPROC_SERVER,
                                    IID_PPV_ARGS(&wic))) ||
            !wic) {
          wic.Reset();
          restore_camera_props();
          proc_amp.Reset();
          reader_attrs.Reset();
          reader.Reset();
          source->Shutdown();
          source.Reset();
          finish_start(false, 0, 0, 0, static_cast<int>(device_count));
          cleanup();
          return;
        }
      }

      self->active_width.store(static_cast<int>(out_w));
      self->active_height.store(static_cast<int>(out_h));
      self->active_fps.store(out_fps);
      finish_start(true, static_cast<int>(out_w), static_cast<int>(out_h),
                   out_fps, static_cast<int>(device_count));

      auto last_emit = std::chrono::steady_clock::time_point::min();
      std::vector<uint8_t> jpeg_buf;
      jpeg_buf.reserve(262144);
      std::vector<uint8_t> prev_y;
      std::vector<uint8_t> prev_uv;
      std::vector<uint8_t> clean_y;
      std::vector<uint8_t> clean_uv;
      UINT32 buf_w = 0;
      UINT32 buf_h = 0;
      bool has_prev_nv12 = false;

      while (!self->stop_requested.load() && !self->disposed.load()) {
        DWORD stream_idx = 0;
        DWORD flags = 0;
        LONGLONG timestamp = 0;
        ComPtr<IMFSample> sample;
        const HRESULT hr = reader->ReadSample(
            kFirstVideoStream, 0, &stream_idx, &flags,
            &timestamp, &sample);
        if (FAILED(hr) || (flags & MF_SOURCE_READERF_ERROR) ||
            (flags & MF_SOURCE_READERF_ENDOFSTREAM)) {
          break;
        }
        if ((flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) && !is_mjpg) {
          ComPtr<IMFMediaType> cur;
          if (SUCCEEDED(reader->GetCurrentMediaType(
                  kFirstVideoStream, &cur)) &&
              cur) {
            UINT32 cw = 0, ch = 0, s_u32 = 0;
            if (SUCCEEDED(MFGetAttributeSize(cur.Get(), MF_MT_FRAME_SIZE, &cw, &ch)) &&
                cw > 0 && ch > 0) {
              out_w = cw;
              out_h = ch;
              self->active_width.store(static_cast<int>(out_w));
              self->active_height.store(static_cast<int>(out_h));
              has_prev_nv12 = false;
            }
            if (SUCCEEDED(cur->GetUINT32(MF_MT_DEFAULT_STRIDE, &s_u32))) {
              out_stride = static_cast<INT32>(s_u32);
            }
          }
        }
        if (!sample || !self->send_enabled.load()) continue;

        const auto now = std::chrono::steady_clock::now();
        if (last_emit != std::chrono::steady_clock::time_point::min()) {
          const int64_t elapsed_us =
              std::chrono::duration_cast<std::chrono::microseconds>(now - last_emit)
                  .count();
          // 4ms cadence tolerance avoids dropping slightly early 30fps frames to 15fps.
          if (elapsed_us + 4000 < min_interval_us) {
            continue;
          }
          if (elapsed_us > 500000) {
            has_prev_nv12 = false;
          }
        }

        ComPtr<IMFMediaBuffer> buf;
        if (FAILED(sample->ConvertToContiguousBuffer(&buf)) || !buf) continue;

        BYTE* raw = nullptr;
        DWORD max_len = 0;
        DWORD cur_len = 0;
        if (FAILED(buf->Lock(&raw, &max_len, &cur_len))) {
          continue;
        }

        bool produced = false;
        if (raw && cur_len > 0) {
          if (is_mjpg) {
            if (cur_len >= 4 && cur_len <= kMaxEncodedJpegBytes &&
                raw[0] == 0xFF && raw[1] == 0xD8) {
              jpeg_buf.assign(raw, raw + cur_len);
              produced = true;
            }
          } else if (is_nv12) {
            const UINT32 u_stride = out_stride > 0
                                        ? static_cast<UINT32>(out_stride)
                                        : out_w;
            const size_t min_nv12_bytes =
                static_cast<size_t>(u_stride) *
                (static_cast<size_t>(out_h) + static_cast<size_t>(out_h / 2u));
            if (out_w >= 4 && out_h >= 4 && (out_w & 1u) == 0 &&
                (out_h & 1u) == 0 && u_stride >= out_w &&
                static_cast<size_t>(cur_len) >= min_nv12_bytes) {
              if (buf_w != out_w || buf_h != out_h) {
                const size_t y_bytes = static_cast<size_t>(out_w) * out_h;
                const size_t uv_bytes = static_cast<size_t>(out_w) * (out_h / 2u);
                prev_y.resize(y_bytes);
                prev_uv.resize(uv_bytes);
                clean_y.resize(y_bytes);
                clean_uv.resize(uv_bytes);
                buf_w = out_w;
                buf_h = out_h;
                has_prev_nv12 = false;
              }
              const uint8_t* y_src = raw;
              const uint8_t* uv_src = raw + static_cast<size_t>(u_stride) * out_h;
              DenoiseNv12Frame(y_src, uv_src, out_w, out_h, u_stride,
                               prev_y.data(), prev_uv.data(), has_prev_nv12,
                               clean_y.data(), clean_uv.data());
              has_prev_nv12 = true;
              produced = EncodeNv12PlanarToJpeg(wic.Get(), clean_y.data(),
                                                clean_uv.data(), out_w, out_h,
                                                quality, jpeg_buf);
              if (produced && jpeg_buf.size() > kMaxEncodedJpegBytes) {
                produced = EncodeNv12PlanarToJpeg(wic.Get(), clean_y.data(),
                                                  clean_uv.data(), out_w, out_h,
                                                  0.78f, jpeg_buf);
              }
              if (produced && jpeg_buf.size() > kMaxEncodedJpegBytes) {
                produced = false;
              }
            }
          } else {
            const size_t abs_stride = static_cast<size_t>(
                out_stride < 0 ? -out_stride : (out_stride > 0 ? out_stride : static_cast<LONG>(out_w * 4)));
            if (static_cast<size_t>(cur_len) >= abs_stride * static_cast<size_t>(out_h)) {
              produced = EncodeRgb32ToJpeg(wic.Get(), raw, out_w, out_h, out_stride,
                                           quality, jpeg_buf);
              if (produced && jpeg_buf.size() > kMaxEncodedJpegBytes) {
                produced = EncodeRgb32ToJpeg(wic.Get(), raw, out_w, out_h,
                                             out_stride, 0.78f, jpeg_buf);
              }
              if (produced && jpeg_buf.size() > kMaxEncodedJpegBytes) {
                produced = false;
              }
            }
          }
        }
        buf->Unlock();

        if (produced) {
          last_emit = now;
          self->PostFrame(jpeg_buf, static_cast<int>(out_w),
                          static_cast<int>(out_h), out_fps);
        }
      }

      restore_camera_props();
      proc_amp.Reset();
      reader_attrs.Reset();
      wic.Reset();
      reader.Reset();
      source->Shutdown();
      source.Reset();
      cleanup();
    });
  }
};

WinCameraStream::WinCameraStream(HWND hwnd, flutter::BinaryMessenger* messenger)
    : impl_(std::make_shared<Impl>()) {
  impl_->hwnd = hwnd;
  impl_->method_channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "com.tapsend.app/win_camera",
          &flutter::StandardMethodCodec::GetInstance());
  impl_->event_channel =
      std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
          messenger, "com.tapsend.app/win_camera_events",
          &flutter::StandardMethodCodec::GetInstance());

  auto weak = impl_->weak_from_this();
  impl_->event_channel->SetStreamHandler(
      std::make_unique<flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
          [weak](const flutter::EncodableValue*,
                 std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&&
                     events)
              -> std::unique_ptr<
                  flutter::StreamHandlerError<flutter::EncodableValue>> {
            if (auto self = weak.lock()) {
              self->event_sink = std::move(events);
            }
            return nullptr;
          },
          [weak](const flutter::EncodableValue*)
              -> std::unique_ptr<
                  flutter::StreamHandlerError<flutter::EncodableValue>> {
            if (auto self = weak.lock()) {
              self->event_sink = nullptr;
            }
            return nullptr;
          }));

  impl_->method_channel->SetMethodCallHandler(
      [weak](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        auto self = weak.lock();
        if (!self || self->disposed.load()) {
          result->Error("DISPOSED", "Windows camera stream disposed");
          return;
        }
        const auto& method = call.method_name();
        const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());

        if (method == "startCamera") {
          int w = 1280;
          int h = 720;
          int fps = 30;
          int quality = 85;
          int camera_index = 0;
          auto read_int = [&](const char* key, int fallback) -> int {
            if (!args) return fallback;
            auto it = args->find(flutter::EncodableValue(key));
            if (it == args->end()) return fallback;
            if (auto* v = std::get_if<int32_t>(&it->second)) return *v;
            if (auto* v64 = std::get_if<int64_t>(&it->second)) {
              return static_cast<int>(*v64);
            }
            return fallback;
          };
          w = read_int("width", 1280);
          h = read_int("height", 720);
          fps = read_int("fps", 30);
          quality = read_int("quality", 85);
          camera_index = read_int("cameraIndex", 0);

          auto shared_res = std::shared_ptr<
              flutter::MethodResult<flutter::EncodableValue>>(std::move(result));
          self->StartCamera(w, h, fps, quality, camera_index, shared_res);
        } else if (method == "stopCamera") {
          self->StopWorker();
          result->Success();
        } else if (method == "setEnabled") {
          bool enabled = true;
          if (args) {
            auto it = args->find(flutter::EncodableValue("enabled"));
            if (it != args->end()) {
              if (auto* b = std::get_if<bool>(&it->second)) enabled = *b;
            }
          }
          self->send_enabled.store(enabled);
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
}

WinCameraStream::~WinCameraStream() { Shutdown(); }

void WinCameraStream::ProcessPendingEvents() {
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

void WinCameraStream::Shutdown() {
  if (!impl_ || impl_->disposed.exchange(true)) return;
  impl_->StopWorker();
  impl_->event_sink = nullptr;
  if (impl_->method_channel) {
    impl_->method_channel->SetMethodCallHandler(nullptr);
    impl_->method_channel.reset();
  }
  impl_->event_channel.reset();
}
