/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/apu/coreaudio/coreaudio_audio_system.h"

#include <algorithm>

#include "xenia/apu/coreaudio/coreaudio_audio_driver.h"
#include "xenia/apu/nop/nop_audio_driver.h"
#include "xenia/apu/sdl/sdl_audio_input.h"
#include "xenia/base/assert.h"
#include "xenia/base/logging.h"

namespace xe {
namespace apu {
namespace coreaudio {

std::unique_ptr<AudioSystem> CoreAudioSystem::Create(
    cpu::Processor* processor) {
  return std::make_unique<CoreAudioSystem>(processor);
}

CoreAudioSystem::CoreAudioSystem(cpu::Processor* processor)
    : AudioSystem(processor) {}

CoreAudioSystem::~CoreAudioSystem() {}

void CoreAudioSystem::Initialize() { AudioSystem::Initialize(); }

X_STATUS CoreAudioSystem::CreateDriver(size_t index,
                                       xe::threading::Semaphore* semaphore,
                                       AudioDriver** out_driver) {
  assert_not_null(out_driver);
  auto driver = std::make_unique<CoreAudioDriver>(semaphore);
  if (driver->Initialize()) {
    CoreAudioDriver* raw = driver.release();
    {
      std::lock_guard<std::mutex> lock(drivers_mutex_);
      active_drivers_.push_back(raw);
    }
    *out_driver = raw;
    return X_STATUS_SUCCESS;
  }
  driver->Shutdown();

  // No host audio device available: register a silent, paced driver instead
  // so titles that assume client registration succeeds do not crash.
  auto silent = std::make_unique<nop::NopAudioDriver>(semaphore);
  if (!silent->Initialize()) {
    silent->Shutdown();
    return X_STATUS_UNSUCCESSFUL;
  }
  XELOGW("CoreAudioSystem: no audio device for client {}; running silent",
         index);
  *out_driver = silent.release();
  return X_STATUS_SUCCESS;
}

AudioDriver* CoreAudioSystem::CreateDriver(xe::threading::Semaphore* semaphore,
                                           uint32_t frequency,
                                           uint32_t channels,
                                           bool need_format_conversion) {
  // Independent driver (e.g. AudioMediaPlayer / XMP) — caller owns its
  // lifetime via unique_ptr, so do not retain a raw pointer in active_drivers_.
  return new CoreAudioDriver(semaphore, frequency, channels,
                             need_format_conversion);
}

void CoreAudioSystem::DestroyDriver(AudioDriver* driver) {
  assert_not_null(driver);
  {
    std::lock_guard<std::mutex> lock(drivers_mutex_);
    auto it = std::find(active_drivers_.begin(), active_drivers_.end(), driver);
    if (it != active_drivers_.end()) {
      active_drivers_.erase(it);
    }
  }
  // The silent fallback (CreateDriver) may be a NopAudioDriver.
  driver->Shutdown();
  delete driver;
}

std::vector<AudioInputDeviceInfo> CoreAudioSystem::EnumerateInputDevices() {
  return sdl::EnumerateSDLAudioInputDevices();
}

std::unique_ptr<AudioInputCapture> CoreAudioSystem::CreateInputCapture(
    uint32_t device_id, const std::string& device_name) {
  return std::make_unique<sdl::SDLAudioInputCapture>(device_id, device_name);
}

void CoreAudioSystem::RefreshOutputDevices(bool force_reopen) {
  std::lock_guard<std::mutex> lock(drivers_mutex_);
  for (CoreAudioDriver* driver : active_drivers_) {
    driver->RefreshOutputDevice(force_reopen);
  }
}

void CoreAudioSystem::RefreshDialogueEnhance() {
  std::lock_guard<std::mutex> lock(drivers_mutex_);
  for (CoreAudioDriver* driver : active_drivers_) {
    driver->RefreshDialogueEnhance();
  }
}

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe
