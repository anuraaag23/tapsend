#ifndef RUNNER_WIN_AUDIO_STREAM_H_
#define RUNNER_WIN_AUDIO_STREAM_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>

// Native full-duplex Windows PCM voice engine (WinMM waveIn/waveOut + UDP).
// Speaks the exact ['T','A',srCode,0] 16-bit mono PCM wire protocol used by Android.
class WinAudioStream {
 public:
  explicit WinAudioStream(flutter::BinaryMessenger* messenger);
  ~WinAudioStream();

  WinAudioStream(const WinAudioStream&) = delete;
  WinAudioStream& operator=(const WinAudioStream&) = delete;

  void Shutdown();

 private:
  struct Impl;
  std::shared_ptr<Impl> impl_;
};

#endif  // RUNNER_WIN_AUDIO_STREAM_H_
