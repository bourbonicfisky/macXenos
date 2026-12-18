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

enum class SpeakerTestMode {
  kNone = 0,
  kStereoPcm,
  kSurround51Pcm,
  kAc3Passthrough,
  kFailed,
};

struct SpeakerTestStatus {
  bool running = false;
  // Active Xbox 360 channel index (0=FL, 1=FR, 2=C, 3=LFE, 4=BL, 5=BR),
  // kLockingChannel (-2) during AC-3 receiver lock-in pre-roll, or -1 idle.
  int active_channel = -1;
  // Actual CoreAudio output mode opened for the active or most recent test.
  SpeakerTestMode output_mode = SpeakerTestMode::kNone;
  // True if the test ran while Dolby Digital (AC-3) passthrough was requested.
  bool requested_ac3 = false;
};

// Plays a classic rotating white-noise speaker test (FL -> FR -> C -> LFE ->
// BL -> BR, 1 second per channel at ~65% comfort level) directly through
// CoreAudioDriver so it validates the exact active output device, surround
// mode (including IEC 61937-3 Dolby Digital AC-3 passthrough), and custom
// CoreAudio channel map.
class CoreAudioSpeakerTest {
 public:
  static constexpr uint32_t kDefaultStepDurationMs = 1000;
  static constexpr uint32_t kAc3PreRollMs = 700;
  static constexpr int kLockingChannel = -2;
  static constexpr float kDefaultGain = 0.65f;

  static CoreAudioSpeakerTest& Get();

  CoreAudioSpeakerTest() = default;
  ~CoreAudioSpeakerTest();

  CoreAudioSpeakerTest(const CoreAudioSpeakerTest&) = delete;
  CoreAudioSpeakerTest& operator=(const CoreAudioSpeakerTest&) = delete;

  // Starts the rotating 5.1 test (restarts if already running). Returns false
  // only if no CoreAudio output device is available.
  bool Start(uint32_t step_duration_ms = kDefaultStepDurationMs);
  void Stop(bool clear_result = false);
  void ClearResult();

  SpeakerTestStatus status() const;

  // Guest-frame counts (256 samples/frame at 48 kHz; 6 guest frames = 1 AC-3
  // frame of 1536 samples) used to lock an AVR onto AC-3 before FL plays and
  // flush the final AC-3 burst cleanly after BR finishes.
  static uint32_t Ac3PreRollGuestFrames(uint32_t pre_roll_ms = kAc3PreRollMs);
  static uint32_t TrailingSilentGuestFrames(bool is_ac3);

 private:
  void RunThread(uint32_t step_duration_ms, bool requested_ac3);

  std::mutex mutex_;
  std::thread thread_;
  std::atomic<bool> stop_requested_{false};
  std::atomic<bool> running_{false};
  std::atomic<int> active_channel_{-1};
  std::atomic<SpeakerTestMode> output_mode_{SpeakerTestMode::kNone};
  std::atomic<bool> requested_ac3_{false};
};

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe

#endif  // XENIA_APU_COREAUDIO_COREAUDIO_SPEAKER_TEST_H_
