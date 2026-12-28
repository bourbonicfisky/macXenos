/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APU_AUDIO_WORKGROUP_MAC_H_
#define XENIA_APU_AUDIO_WORKGROUP_MAC_H_

#include <os/workgroup.h>

#include <cstdint>

namespace xe {
namespace apu {

// The threads that make the game's sound (the audio worker and the XMA
// decoder it waits for) have the output device's deadline: a frame every
// 5.33 ms. macOS schedules them for it once they are real-time threads in the
// workgroup of the device's own thread.
// XE_AUDIO_WORKGROUP=0 leaves them as they were.

// The output driver tells which workgroup its device has. `owner` is the
// driver; takes over the caller's reference to `workgroup`.
void PublishAudioWorkgroup(const void* owner, os_workgroup_t workgroup);
// The driver has closed its device.
void WithdrawAudioWorkgroup(const void* owner);

// Lives on the stack of a thread that makes sound.
class AudioWorkgroupMember {
 public:
  explicit AudioWorkgroupMember(const char* thread_name);
  // A thread must leave before it ends.
  ~AudioWorkgroupMember();
  AudioWorkgroupMember(const AudioWorkgroupMember&) = delete;
  AudioWorkgroupMember& operator=(const AudioWorkgroupMember&) = delete;

  // Follows the output device. Call between pieces of work, on the thread;
  // costs one atomic load when nothing has changed.
  void Update();
  bool joined() const { return joined_ != nullptr; }

 private:
  void Leave();

  const char* thread_name_;
  uint32_t generation_ = 0;
  bool enabled_ = false;
  bool realtime_ = false;
  os_workgroup_t joined_ = nullptr;
  os_workgroup_join_token_s token_ = {};
};

}  // namespace apu
}  // namespace xe

#endif  // XENIA_APU_AUDIO_WORKGROUP_MAC_H_
