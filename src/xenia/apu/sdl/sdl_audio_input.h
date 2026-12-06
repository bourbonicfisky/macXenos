/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APU_SDL_SDL_AUDIO_INPUT_H_
#define XENIA_APU_SDL_SDL_AUDIO_INPUT_H_

#include <atomic>
#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

#include "xenia/apu/audio_input_device.h"
#include "xenia/base/platform.h"
#include "xenia/helper/sdl/sdl_helper.h"

namespace xe {
namespace apu {
namespace sdl {

#if XE_PLATFORM_MAC
enum class MacMicPermission {
  kAuthorized,
  kPending,
  kDenied,
};
MacMicPermission CheckAndRequestMacMicrophonePermission();
#endif

// Enumerates all host audio recording devices currently visible to SDL3.
// Safe to call even when the SDL audio playback driver has not opened a
// stream yet (e.g. from the Preferences Audio blade).
std::vector<AudioInputDeviceInfo> EnumerateSDLAudioInputDevices();

class SDLAudioInputCapture : public AudioInputCapture {
 public:
  SDLAudioInputCapture(uint32_t device_id, std::string device_name);
  ~SDLAudioInputCapture() override;

  bool Start(uint32_t sample_rate, uint32_t channels) override;
  void Stop() override;
  void Pause() override;
  void Resume() override;
  bool IsRunning() const override;
  uint32_t sample_rate() const override { return sample_rate_; }
  uint32_t channels() const override { return channels_; }
  const std::string& device_name() const override { return device_name_; }

  size_t Read(void* dst, size_t max_bytes) override;
  size_t AvailableBytes() const override;
  void Clear() override;
  bool WaitForBytes(size_t min_bytes, uint32_t timeout_ms) override;
  void SetDataReadyCallback(std::function<void()> callback) override;

 private:
  static void SDLCALL CaptureCallback(void* userdata, SDL_AudioStream* stream,
                                      int additional_amount, int total_amount);
  void OnAudioData(SDL_AudioStream* stream);
  void AppendRingLocked(const uint8_t* data, size_t len);

  uint32_t device_id_ = 0;
  std::string device_name_;
  uint32_t sample_rate_ = 0;
  uint32_t channels_ = 1;
  uint32_t capture_channels_ = 1;

  bool sdl_subsystem_init_ = false;
  SDL_AudioStream* stream_ = nullptr;
  std::atomic<bool> running_{false};

  mutable std::mutex mutex_;
  std::condition_variable cond_;
  std::vector<uint8_t> ring_;
  size_t read_pos_ = 0;
  size_t write_pos_ = 0;
  size_t buffered_bytes_ = 0;
  std::function<void()> data_ready_callback_;
};

}  // namespace sdl
}  // namespace apu
}  // namespace xe

#endif  // XENIA_APU_SDL_SDL_AUDIO_INPUT_H_
