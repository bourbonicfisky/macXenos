/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APU_COREAUDIO_COREAUDIO_AUDIO_SYSTEM_H_
#define XENIA_APU_COREAUDIO_COREAUDIO_AUDIO_SYSTEM_H_

#include <mutex>
#include <vector>

#include "xenia/apu/audio_system.h"

namespace xe {
namespace apu {
namespace coreaudio {

class CoreAudioDriver;

class CoreAudioSystem : public AudioSystem {
 public:
  explicit CoreAudioSystem(cpu::Processor* processor);
  ~CoreAudioSystem() override;

  static bool IsAvailable() { return true; }

  static std::unique_ptr<AudioSystem> Create(cpu::Processor* processor);

  std::string name() const override { return "CoreAudio"; }

  X_STATUS CreateDriver(size_t index, xe::threading::Semaphore* semaphore,
                        AudioDriver** out_driver) override;
  AudioDriver* CreateDriver(xe::threading::Semaphore* semaphore,
                            uint32_t frequency, uint32_t channels,
                            bool need_format_conversion) override;
  void DestroyDriver(AudioDriver* driver) override;

  std::vector<AudioInputDeviceInfo> EnumerateInputDevices() override;
  std::unique_ptr<AudioInputCapture> CreateInputCapture(
      uint32_t device_id, const std::string& device_name) override;

  // Hot-swaps active output drivers to match cvars::audio_output_device and
  // cvars::audio_surround_mode.
  void RefreshOutputDevices(bool force_reopen = false);

  // Updates active drivers to match cvars::audio_dialogue_enhance live without
  // reopening the output device.
  void RefreshDialogueEnhance();

 protected:
  void Initialize() override;

 private:
  std::mutex drivers_mutex_;
  std::vector<CoreAudioDriver*> active_drivers_;
};

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe

#endif  // XENIA_APU_COREAUDIO_COREAUDIO_AUDIO_SYSTEM_H_
