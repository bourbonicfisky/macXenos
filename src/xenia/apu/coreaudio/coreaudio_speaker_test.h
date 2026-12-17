/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APU_COREAUDIO_COREAUDIO_SPEAKER_TEST_H_
#define XENIA_APU_COREAUDIO_COREAUDIO_SPEAKER_TEST_H_

#include <atomic>
#include <cstdint>
#include <mutex>
#include <thread>

namespace xe {
namespace apu {
namespace coreaudio {

struct SpeakerTestStatus {
  bool running = false;
  // Active Xbox 360 channel index (0=FL, 1=FR, 2=C, 3=LFE, 4=BL, 5=BR),
  // or -1 when idle.
  int active_channel = -1;
};

// Plays a classic rotating white-noise speaker test (FL -> FR -> C -> LFE ->
// BL -> BR, 1 second per channel at ~65% comfort level) directly through
// CoreAudioDriver so it validates the exact active output device, surround
// mode, and custom CoreAudio channel map.
class CoreAudioSpeakerTest {
 public:
  static constexpr uint32_t kDefaultStepDurationMs = 1000;
  static constexpr float kDefaultGain = 0.65f;

  static CoreAudioSpeakerTest& Get();

  CoreAudioSpeakerTest() = default;
  ~CoreAudioSpeakerTest();

  CoreAudioSpeakerTest(const CoreAudioSpeakerTest&) = delete;
  CoreAudioSpeakerTest& operator=(const CoreAudioSpeakerTest&) = delete;

  // Starts the rotating 5.1 test (restarts if already running). Returns false
  // only if no CoreAudio output device is available.
  bool Start(uint32_t step_duration_ms = kDefaultStepDurationMs);
  void Stop();

  SpeakerTestStatus status() const;

 private:
  void RunThread(uint32_t step_duration_ms);

  std::mutex mutex_;
  std::thread thread_;
  std::atomic<bool> stop_requested_{false};
  std::atomic<bool> running_{false};
  std::atomic<int> active_channel_{-1};
};

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe

#endif  // XENIA_APU_COREAUDIO_COREAUDIO_SPEAKER_TEST_H_
