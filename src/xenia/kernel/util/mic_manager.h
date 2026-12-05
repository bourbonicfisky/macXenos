/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_UTIL_MIC_MANAGER_H_
#define XENIA_KERNEL_UTIL_MIC_MANAGER_H_

#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

#include "xenia/apu/audio_input_device.h"
#include "xenia/kernel/xthread.h"
#include "xenia/xbox.h"

namespace xe {
namespace kernel {

class KernelState;

enum class XMicRequestType : uint16_t {
  MicGetStatus = 0x0000,
  MicOpen = 0x0001,
  MicUsbControlTransfer = 0x0002,
  MicStart = 0x0004,
  MicStop = 0x0005,
  MicGetData = 0x0007,
  MicGetSampleRates = 0x0008,
  MicGetCapabilities = 0x0009,
  MicUnk = 0x000B,
};

enum class XMicState : uint32_t {
  MicNotConnected = 0x00000000,
  MicConnected = 0x00000001,
  MicConnecting = 0x00000002,
  MicStarting = 0x00000003,
  MicNeedsStop = 0x00000004,
  MicRecording = 0x00000005,
  MicDisconnected = 0x00000006,
};

struct X_MIC_REQUEST_HEADER {
  xe::be<XMicRequestType> request_type;  // 0x00
  xe::be<uint16_t> user_index;           // 0x02
  xe::be<XMicState> state;               // 0x04
  xe::be<uint32_t> reserved;             // 0x08
  xe::be<uint32_t> context;              // 0x0C (opaque guest xmic.lib ptr)
  xe::be<uint32_t> completion_ptr;       // 0x10 (guest completion routine)
};
static_assert_size(X_MIC_REQUEST_HEADER, 0x14);

struct X_MIC_USB_CONTROL_PARAMS {
  xe::be<uint32_t> data_buffer_ptr;  // 0x14
  xe::be<uint16_t> data_length;      // 0x18
  xe::be<uint16_t> padding;          // 0x1A
  uint8_t bm_request_type;           // 0x1C
  uint8_t b_request;                 // 0x1D
  xe::be<uint16_t> w_value;          // 0x1E
  xe::be<uint16_t> w_index;          // 0x20
  xe::be<uint16_t> w_length;         // 0x22
};
static_assert_size(X_MIC_USB_CONTROL_PARAMS, 0x10);

struct X_MIC_START_PARAMS {
  xe::be<uint32_t> sample_rate;  // 0x14
  xe::be<uint32_t> packet_size;  // 0x18
};
static_assert_size(X_MIC_START_PARAMS, 0x08);

struct X_MIC_DATA_PARAMS {
  xe::be<uint32_t> buffer_ptr;   // 0x14
  xe::be<uint32_t> num_packets;  // 0x18
};
static_assert_size(X_MIC_DATA_PARAMS, 0x08);

struct X_MIC_CAPABILITIES {
  xe::be<uint32_t> features;         // 0x00
  xe::be<uint16_t> format_tag;       // 0x04 (1 = PCM)
  xe::be<uint16_t> channels;         // 0x06
  xe::be<uint32_t> sample_rates;     // 0x08
  xe::be<uint16_t> bits_per_sample;  // 0x0C
  xe::be<uint16_t> frame_length;     // 0x0E
  uint8_t mic_color;                 // 0x10
  xe::be<uint16_t> vendor_id;        // 0x12
  xe::be<uint16_t> product_id;       // 0x14
  xe::be<uint16_t> revision;         // 0x16
  xe::be<uint32_t> device_id;        // 0x18
};
static_assert_size(X_MIC_CAPABILITIES, 0x1C);

// Manages Xbox 360 USB microphone emulation (xboxkrnl MicDeviceRequest 0x2B1)
// backed by host audio capture devices via AudioSystem.
class MicManager {
 public:
  static constexpr uint32_t kMaxMicSlots = XUserMaxUserCount;
  static constexpr uint32_t kMaxPacketsPerRead = 16;

  explicit MicManager(KernelState* kernel_state);
  ~MicManager();

  // Handles xboxkrnl!MicDeviceRequest(X_MIC_REQUEST* req).
  X_STATUS HandleRequest(uint32_t req_guest_addr);

  // True if a host audio input device is currently resolved for |user_index|.
  bool IsMicrophoneConnected(uint32_t user_index);

  // Stops all active capture streams and cancels pending reads cleanly on
  // title termination or emulator shutdown.
  void Reset();

  // Pauses / resumes capture and completion dispatch while the emulator is
  // paused (e.g. Preferences dashboard open).
  void Pause();
  void Resume();

 private:
  struct PendingRead {
    uint32_t user_index = 0;
    uint32_t req_ptr = 0;
    uint32_t completion_ptr = 0;
    uint32_t buffer_ptr = 0;
    uint32_t num_packets = 0;
    uint32_t packet_size = 0;
    std::chrono::steady_clock::time_point queued_at;
  };

  struct Slot {
    XMicState state = XMicState::MicNotConnected;
    std::unique_ptr<apu::AudioInputCapture> capture;
    std::string active_device_name;
    uint32_t active_device_id = 0;
    uint32_t sample_rate = 48000;
    uint32_t packet_size = 96;
    int16_t gain_raw = 0x0000;  // UAC 8.8 dB volume (0x0000 = 0 dB unity)
    float gain_linear = 1.0f;
    std::deque<PendingRead> pending_reads;
    std::chrono::steady_clock::time_point last_completed_at{};
    uint64_t reads_completed = 0;
    uint64_t underruns = 0;
    std::string failed_device_name;
    std::chrono::steady_clock::time_point retry_after;
  };

  std::string SelectorForSlot(uint32_t user_index) const;
  std::optional<apu::AudioInputDeviceInfo> ResolveSlotDeviceLocked(
      uint32_t user_index, bool force_refresh);
  void RefreshDeviceListLocked(bool force_refresh);

  bool EnsureWorkerStartedLocked();
  void StopWorker();
  void WorkerThreadMain();

  void InvokeSimpleCompletion(uint32_t req_ptr, uint32_t completion_ptr,
                              X_STATUS status);
  void InvokeDataCompletion(uint32_t req_ptr, uint32_t completion_ptr,
                            X_STATUS status, uint32_t num_packets,
                            uint32_t packet_size);
  void CancelReads(std::deque<PendingRead>& reads, X_STATUS status);

  KernelState* kernel_state_ = nullptr;

  std::mutex mutex_;
  std::condition_variable worker_cond_;
  std::condition_variable callback_done_cond_;
  std::array<Slot, kMaxMicSlots> slots_;

  // Cached host recording device list to avoid hammering CoreAudio on every
  // MicGetStatus poll.
  std::vector<apu::AudioInputDeviceInfo> cached_devices_;
  std::chrono::steady_clock::time_point last_enum_time_{};
  std::string last_selector_0_;
  std::string last_selector_1_;
  bool logged_initial_enum_ = false;

  // Dedicated XHostThread for real-time paced MicGetData completions.
  object_ref<XHostThread> worker_thread_;
  bool worker_running_ = false;
  bool paused_ = false;
  bool in_callback_ = false;

  // 128-byte guest scratch memory for DataCompletionRoutine r5/r6 arrays:
  //   +0x00: be<int32_t>[16] packet_statuses (64 bytes)
  //   +0x40: be<uint16_t>[16] packet_lengths (32 bytes)
  uint32_t scratch_guest_addr_ = 0;
  static constexpr uint32_t kScratchSize = 128;
  static constexpr uint32_t kScratchLengthsOffset = 64;
};

}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_UTIL_MIC_MANAGER_H_
