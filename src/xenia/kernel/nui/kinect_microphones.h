/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_NUI_KINECT_MICROPHONES_H_
#define XENIA_KERNEL_NUI_KINECT_MICROPHONES_H_

#include <cstdint>
#include <filesystem>
#include <memory>
#include <mutex>
#include <string>

namespace xe {
namespace apu {
class AudioSystem;
}  // namespace apu
namespace kernel {
namespace nui {

// 16 ms of the Kinect's microphone array at 16 kHz, as the console's audio
// driver hands it to titles: the array's processed mix, and each of its four
// microphones.
struct MicrophoneWindow {
  static constexpr uint32_t kSamples = 256;
  static constexpr uint32_t kMicrophones = 4;
  int16_t processed[kSamples];
  int32_t microphones[kMicrophones][kSamples];
};

// Ring buffer between the capture source and the title reading windows every
// 16 ms: primes a couple of windows first to absorb arrival jitter, and drops
// the oldest windows if backlog grows beyond ~100 ms.
class MicrophoneWindowQueue {
 public:
  void Push(const MicrophoneWindow& window);
  bool Pop(MicrophoneWindow& window);

 private:
  static constexpr uint64_t kCapacity = 16;
  static constexpr uint64_t kPrime = 2;
  static constexpr uint64_t kMaxBacklog = 6;
  static_assert(kMaxBacklog < kCapacity);
  std::mutex mutex_;
  MicrophoneWindow windows_[kCapacity];
  uint64_t written_ = 0;
  uint64_t read_ = 0;
  bool primed_ = false;
};

class KinectMotor;

// Source of 16 ms microphone windows: either the Kinect's 4-mic USB audio
// device (045e:02ad) once firmware is loaded, or a host recording device via
// AudioSystem::CreateInputCapture standing in for it.
class KinectMicrophones {
 public:
  static constexpr uint32_t kSampleRate = 16000;

  static std::unique_ptr<KinectMicrophones> Open(
      apu::AudioSystem* audio_system,
      const std::filesystem::path& content_root, bool log_errors = true);
  virtual ~KinectMicrophones() = default;

  virtual std::string name() const = 0;
  virtual bool ReadWindow(MicrophoneWindow& window) = 0;
};

// Opens the Model 1473 Kinect's integrated tilt motor / LED controller on USB
// 045e:02ad (uploading audios.bin firmware if needed). Shares the USB device
// handle with KinectMicrophones so both work simultaneously on macOS.
std::unique_ptr<KinectMotor> OpenKinectMotor1473(
    const std::filesystem::path& content_root);

// Returns true if audios.bin (or FFFE07DF00000001) is configured or installed.
bool HasKinectAudioFirmware(const std::filesystem::path& content_root);

}  // namespace nui
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_NUI_KINECT_MICROPHONES_H_
