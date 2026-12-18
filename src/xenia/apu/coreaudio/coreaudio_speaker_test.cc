/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/apu/coreaudio/coreaudio_speaker_test.h"

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <vector>

#include "xenia/apu/apu_flags.h"
#include "xenia/apu/audio_driver.h"
#include "xenia/apu/coreaudio/ac3_spdif_encoder.h"
#include "xenia/apu/coreaudio/coreaudio_audio_driver.h"
#include "xenia/base/byte_order.h"
#include "xenia/base/logging.h"
#include "xenia/base/threading.h"

namespace xe {
namespace apu {
namespace coreaudio {

namespace {

// Fast deterministic xorshift32 white-noise generator in [-1.0, 1.0].
class NoiseGenerator {
 public:
  explicit NoiseGenerator(uint32_t seed = 0x5A17C0DEu) : state_(seed) {}

  float NextWhite() {
    uint32_t x = state_;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state_ = x;
    return (static_cast<float>(x) / 2147483648.0f) - 1.0f;
  }

  // Band-limited white noise for full-range speakers (gentle ~6 kHz roll-off
  // so it sounds like a classic AV receiver calibration noise burst without
  // harsh digital aliasing).
  float NextSpeakerNoise() {
    const float w = NextWhite();
    lp_ = lp_ + 0.55f * (w - lp_);
    return lp_;
  }

  // Two-pole ~85 Hz low-pass filtered noise for the Subwoofer (LFE) channel.
  float NextLfeNoise() {
    const float w = NextWhite();
    lfe1_ += 0.011f * (w - lfe1_);
    lfe2_ += 0.011f * (lfe1_ - lfe2_);
    return std::clamp(lfe2_ * 8.0f, -1.0f, 1.0f);
  }

 private:
  uint32_t state_;
  float lp_ = 0.0f;
  float lfe1_ = 0.0f;
  float lfe2_ = 0.0f;
};

}  // namespace

CoreAudioSpeakerTest& CoreAudioSpeakerTest::Get() {
  static CoreAudioSpeakerTest instance;
  return instance;
}

CoreAudioSpeakerTest::~CoreAudioSpeakerTest() { Stop(); }

uint32_t CoreAudioSpeakerTest::Ac3PreRollGuestFrames(uint32_t pre_roll_ms) {
  constexpr uint32_t kSamplesPerFrame = AudioDriver::kChannelSamplesDefault;
  constexpr uint32_t kSampleRate = AudioDriver::kFrameFrequencyDefault;
  constexpr uint32_t kBatch = Ac3SpdifEncoder::kGuestFramesPerBurst;
  const uint32_t raw_samples = (kSampleRate * pre_roll_ms) / 1000u;
  const uint32_t raw_frames =
      (raw_samples + kSamplesPerFrame - 1u) / kSamplesPerFrame;
  // Round up to a whole number of AC-3 bursts (6 guest frames each).
  const uint32_t aligned = ((raw_frames + kBatch - 1u) / kBatch) * kBatch;
  return std::max<uint32_t>(kBatch, aligned);
}

uint32_t CoreAudioSpeakerTest::TrailingSilentGuestFrames(bool is_ac3) {
  // In AC-3 mode, 6 guest frames form one 1536-sample AC-3 burst; send 2 full
  // silent bursts (12 guest frames) so the last channel's final burst flushes
  // completely through the encoder and IOProc before teardown.
  return is_ac3 ? (Ac3SpdifEncoder::kGuestFramesPerBurst * 2u) : 4u;
}

bool CoreAudioSpeakerTest::Start(uint32_t step_duration_ms) {
  Stop(true);

  const bool requested_ac3 =
      (ParseSurroundMode(cvars::audio_surround_mode) == SurroundMode::kAc3);
  if (EnumerateCoreAudioOutputDevices().empty()) {
    XELOGW("CoreAudioSpeakerTest: no CoreAudio output device available");
    requested_ac3_.store(requested_ac3, std::memory_order_release);
    output_mode_.store(SpeakerTestMode::kFailed, std::memory_order_release);
    return false;
  }

  const uint32_t clamped_ms = std::clamp(step_duration_ms, 20u, 5000u);
  std::lock_guard<std::mutex> lock(mutex_);
  stop_requested_.store(false, std::memory_order_release);
  requested_ac3_.store(requested_ac3, std::memory_order_release);
  output_mode_.store(SpeakerTestMode::kNone, std::memory_order_release);
  running_.store(true, std::memory_order_release);
  active_channel_.store(requested_ac3 ? kLockingChannel : 0,
                        std::memory_order_release);
  thread_ = std::thread([this, clamped_ms, requested_ac3]() {
    RunThread(clamped_ms, requested_ac3);
  });
  return true;
}

void CoreAudioSpeakerTest::Stop(bool clear_result) {
  stop_requested_.store(true, std::memory_order_release);
  std::thread to_join;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    to_join = std::move(thread_);
  }
  if (to_join.joinable()) {
    to_join.join();
  }
  running_.store(false, std::memory_order_release);
  active_channel_.store(-1, std::memory_order_release);
  if (clear_result) {
    output_mode_.store(SpeakerTestMode::kNone, std::memory_order_release);
    requested_ac3_.store(false, std::memory_order_release);
  }
}

void CoreAudioSpeakerTest::ClearResult() {
  if (!running_.load(std::memory_order_acquire)) {
    output_mode_.store(SpeakerTestMode::kNone, std::memory_order_release);
    requested_ac3_.store(false, std::memory_order_release);
  }
}

SpeakerTestStatus CoreAudioSpeakerTest::status() const {
  SpeakerTestStatus s;
  s.running = running_.load(std::memory_order_acquire);
  s.active_channel = active_channel_.load(std::memory_order_acquire);
  s.output_mode = output_mode_.load(std::memory_order_acquire);
  s.requested_ac3 = requested_ac3_.load(std::memory_order_acquire);
  return s;
}

void CoreAudioSpeakerTest::RunThread(uint32_t step_duration_ms,
                                     bool requested_ac3) {
  xe::threading::set_name("CoreAudio Speaker Test");

  constexpr int kQueuedFrames = 8;
  auto sem = xe::threading::Semaphore::Create(kQueuedFrames, kQueuedFrames);
  if (!sem) {
    output_mode_.store(SpeakerTestMode::kFailed, std::memory_order_release);
    running_.store(false, std::memory_order_release);
    active_channel_.store(-1, std::memory_order_release);
    return;
  }

  // Heap-allocate CoreAudioDriver (~1 MB ring buffers exceed macOS's 512 KB
  // secondary thread stack).
  auto driver = std::make_unique<CoreAudioDriver>(
      sem.get(), AudioDriver::kFrameFrequencyDefault,
      AudioDriver::kFrameChannelsDefault, true);
  if (!driver->Initialize()) {
    XELOGW("CoreAudioSpeakerTest: failed to initialize CoreAudioDriver");
    output_mode_.store(SpeakerTestMode::kFailed, std::memory_order_release);
    running_.store(false, std::memory_order_release);
    active_channel_.store(-1, std::memory_order_release);
    return;
  }

  const ActiveOutputMode active_mode = driver->active_output_mode();
  const bool is_ac3 = (active_mode == ActiveOutputMode::kAc3SpdifPassthrough);
  SpeakerTestMode reported_mode = SpeakerTestMode::kStereoPcm;
  if (is_ac3) {
    reported_mode = SpeakerTestMode::kAc3Passthrough;
  } else if (active_mode == ActiveOutputMode::kSurround51Pcm) {
    reported_mode = SpeakerTestMode::kSurround51Pcm;
  }
  output_mode_.store(reported_mode, std::memory_order_release);
  XELOGI(
      "CoreAudioSpeakerTest: started (requested_ac3={}, active_mode={})",
      requested_ac3,
      is_ac3 ? "ac3"
             : (active_mode == ActiveOutputMode::kSurround51Pcm ? "pcm51"
                                                                : "stereo"));

  // Classic 5.1 rotation matching the UI speaker order:
  // FL (0) -> FR (1) -> C (2) -> LFE (3) -> BL (4) -> BR (5).
  const CustomChannelMap custom =
      ParseCustomChannelMap(cvars::audio_channel_map);
  const bool stereo_output = (active_mode == ActiveOutputMode::kStereoPcm);
  std::vector<int> channels_to_test;
  channels_to_test.reserve(6);
  for (int ch = 0; ch < 6; ++ch) {
    // Skip channels explicitly muted (0) in custom mapping (PCM 5.1 only;
    // AC-3 bitstream always carries the fixed 5.1 channel layout).
    if (!stereo_output && !is_ac3 && custom.enabled &&
        custom.hw_channels[ch] == 0) {
      continue;
    }
    // Skip LFE on 2.0 stereo downmix (stereo folddown discards LFE).
    if (stereo_output && ch == 3) {
      continue;
    }
    channels_to_test.push_back(ch);
  }

  constexpr uint32_t kSamplesPerFrame = AudioDriver::kChannelSamplesDefault;
  constexpr uint32_t kSampleRate = AudioDriver::kFrameFrequencyDefault;
  const uint32_t total_samples_per_step =
      std::max<uint32_t>(kSamplesPerFrame, (kSampleRate * step_duration_ms) / 1000);
  const uint32_t frames_per_step =
      (total_samples_per_step + kSamplesPerFrame - 1) / kSamplesPerFrame;
  // 25 ms smooth fade-in / fade-out envelope so bursts never click.
  const uint32_t ramp_samples =
      std::min<uint32_t>(total_samples_per_step / 4, kSampleRate / 40);
  // Base amplitude scaled by kDefaultGain (65%) for a comfortable test level
  // (~-12 dBFS RMS white noise; user's volume slider applies on top).
  constexpr float kSpeakerPeak = 0.42f * kDefaultGain;
  constexpr float kLfePeak = 0.55f * kDefaultGain;

  NoiseGenerator noise;
  std::array<float, AudioDriver::kFrameSamplesMax> frame_be{};

  auto wait_and_submit = [&](const float* samples) -> bool {
    while (!stop_requested_.load(std::memory_order_acquire)) {
      auto res = xe::threading::Wait(sem.get(), false,
                                     std::chrono::milliseconds(25));
      if (res == xe::threading::WaitResult::kSuccess) {
        driver->SubmitFrame(const_cast<float*>(samples));
        return true;
      }
    }
    return false;
  };

  // In Dolby Digital (AC-3) passthrough mode, send silent valid AC-3 bursts
  // first so AV receivers and soundbars lock onto the IEC 61937-3 bitstream
  // and unmute before Front Left starts.
  if (is_ac3 && !stop_requested_.load(std::memory_order_acquire)) {
    active_channel_.store(kLockingChannel, std::memory_order_release);
    frame_be.fill(0.0f);
    const uint32_t pre_roll_frames = Ac3PreRollGuestFrames();
    for (uint32_t i = 0; i < pre_roll_frames; ++i) {
      if (!wait_and_submit(frame_be.data())) {
        break;
      }
    }
  }

  for (int ch : channels_to_test) {
    if (stop_requested_.load(std::memory_order_acquire)) {
      break;
    }
    active_channel_.store(ch, std::memory_order_release);
    const bool is_lfe = (ch == 3);
    const float peak = is_lfe ? kLfePeak : kSpeakerPeak;

    uint32_t sample_cursor = 0;
    for (uint32_t f = 0; f < frames_per_step; ++f) {
      frame_be.fill(0.0f);
      float* ch_dst = frame_be.data() + size_t(ch) * kSamplesPerFrame;
      for (uint32_t s = 0; s < kSamplesPerFrame; ++s, ++sample_cursor) {
        float env = 1.0f;
        if (sample_cursor < ramp_samples) {
          env = float(sample_cursor) / float(ramp_samples);
        } else if (sample_cursor + ramp_samples >= total_samples_per_step) {
          const uint32_t rem = (sample_cursor < total_samples_per_step)
                                   ? (total_samples_per_step - sample_cursor)
                                   : 0;
          env = float(rem) / float(ramp_samples);
        }
        const float raw =
            is_lfe ? noise.NextLfeNoise() : noise.NextSpeakerNoise();
        ch_dst[s] = xe::byte_swap(raw * peak * env);
      }
      if (!wait_and_submit(frame_be.data())) {
        break;
      }
    }
  }

  // Drain trailing silent frames so the final speaker's tail (and final AC-3
  // burst in passthrough mode) plays cleanly before stopping AUHAL/IOProc.
  if (!stop_requested_.load(std::memory_order_acquire)) {
    frame_be.fill(0.0f);
    const uint32_t trailing = TrailingSilentGuestFrames(is_ac3);
    for (uint32_t i = 0; i < trailing; ++i) {
      if (!wait_and_submit(frame_be.data())) {
        break;
      }
    }
  }

  driver->Shutdown();
  active_channel_.store(-1, std::memory_order_release);
  running_.store(false, std::memory_order_release);
}

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe
