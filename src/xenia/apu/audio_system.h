/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2013 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APU_AUDIO_SYSTEM_H_
#define XENIA_APU_AUDIO_SYSTEM_H_

#include <array>
#include <atomic>
#include <memory>
#include <mutex>
#include <queue>
#include <string>
#include <vector>

#include "xenia/apu/audio_input_device.h"
#include "xenia/base/mutex.h"
#include "xenia/base/threading.h"
#include "xenia/cpu/processor.h"
#include "xenia/kernel/xthread.h"
#include "xenia/memory.h"
#include "xenia/xbox.h"

namespace xe {
namespace apu {

constexpr fourcc_t kAudioSaveSignature = make_fourcc("XAUD");

class AudioDriver;
class XmaDecoder;

class AudioSystem {
 public:
  // TODO(gibbed): respect XAUDIO2_MAX_QUEUED_BUFFERS somehow (ie min(64,
  // XAUDIO2_MAX_QUEUED_BUFFERS))
  static constexpr size_t kMinimumQueuedFrames = 4;
  static constexpr size_t kMaximumQueuedFrames = 64;

  virtual ~AudioSystem();

  virtual std::string name() const = 0;

  Memory* memory() const { return memory_; }
  cpu::Processor* processor() const { return processor_; }
  XmaDecoder* xma_decoder() const { return xma_decoder_.get(); }

  virtual X_STATUS Setup(kernel::KernelState* kernel_state);
  virtual void Shutdown();

  X_STATUS RegisterClient(uint32_t callback, uint32_t callback_arg,
                          size_t* out_index);
  void UnregisterClient(size_t index);
  void SubmitFrame(size_t index, float* samples);

  // Sums the last frames submitted by active render clients as big-endian
  // guest floats (6 channels x 256 samples) for XAudioCaptureRenderDriverFrame.
  void CaptureLastFrame(uint8_t* out);

  // Creates an independent, non-registered driver instance.
  virtual AudioDriver* CreateDriver(xe::threading::Semaphore* semaphore,
                                    uint32_t frequency, uint32_t channels,
                                    bool need_format_conversion) = 0;

  // Audio input (microphone) enumeration and capture. Backends without
  // capture support inherit empty/null defaults.
  virtual std::vector<AudioInputDeviceInfo> EnumerateInputDevices();
  virtual std::unique_ptr<AudioInputCapture> CreateInputCapture(
      uint32_t device_id, const std::string& device_name);

  bool Save(ByteStream* stream);
  bool Restore(ByteStream* stream);

  bool is_paused() const { return paused_; }
  void Pause();
  void Resume();

 protected:
  explicit AudioSystem(cpu::Processor* processor);

  virtual void Initialize();

  void WorkerThreadMain();

  virtual X_STATUS CreateDriver(size_t index,
                                xe::threading::Semaphore* semaphore,
                                AudioDriver** out_driver) = 0;
  virtual void DestroyDriver(AudioDriver* driver) = 0;

  Memory* memory_ = nullptr;
  cpu::Processor* processor_ = nullptr;
  std::unique_ptr<XmaDecoder> xma_decoder_;
  uint32_t queued_frames_;

  std::atomic<bool> worker_running_ = {false};
  kernel::object_ref<kernel::XHostThread> worker_thread_;

  xe::global_critical_region global_critical_region_;
  static constexpr size_t kMaximumClientCount = 8;
  struct {
    AudioDriver* driver;
    uint32_t callback;
    uint32_t callback_arg;
    uint32_t wrapped_callback_arg;
    bool in_use;
  } clients_[kMaximumClientCount];
  // Held by the worker across a client's callback and by
  // UnregisterClient/Shutdown while its driver is destroyed, so a client
  // cannot be torn down mid-callback (upstream 7ef873b0d, adapted). Kept
  // beside clients_ rather than inside it: the client records are plain
  // aggregates that get zero-initialized and copied, which would corrupt a
  // mutex living in them.
  std::recursive_mutex client_locks_[kMaximumClientCount];
  std::mutex last_frame_mutex_;
  std::array<uint8_t, sizeof(float) * 6 * 256> last_frames_[kMaximumClientCount] = {};
  bool has_last_frame_[kMaximumClientCount] = {};

  int FindFreeClient();

  std::unique_ptr<xe::threading::Semaphore>
      client_semaphores_[kMaximumClientCount];
  // Event is always there in case we have no clients.
  std::unique_ptr<xe::threading::Event> shutdown_event_;
  xe::threading::WaitHandle* wait_handles_[kMaximumClientCount + 1];

  bool paused_ = false;
  threading::Fence pause_fence_;
  std::unique_ptr<threading::Event> resume_event_;
};

}  // namespace apu
}  // namespace xe

#endif  // XENIA_APU_AUDIO_SYSTEM_H_
