/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/util/mic_manager.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>

#include "xenia/apu/apu_flags.h"
#include "xenia/apu/audio_system.h"
#include "xenia/base/byte_order.h"
#include "xenia/base/cvar.h"
#include "xenia/base/logging.h"
#include "xenia/cpu/processor.h"
#include "xenia/emulator.h"
#include "xenia/kernel/kernel_state.h"

DECLARE_bool(allow_mic_initialization);

namespace xe {
namespace kernel {

namespace {

constexpr X_STATUS kStatusDeviceNotConnected =
    static_cast<X_STATUS>(0xC000009Du);
constexpr X_STATUS kStatusCancelled = static_cast<X_STATUS>(0xC0000120u);

// USB Audio Class 1.0 request codes used by xmic.lib!XMicSetGain.
constexpr uint8_t kUacSetCur = 0x01;
constexpr uint8_t kUacGetCur = 0x81;
constexpr uint8_t kUacGetMin = 0x82;
constexpr uint8_t kUacGetMax = 0x83;
constexpr uint8_t kUacGetRes = 0x84;

constexpr int16_t kUacGainMin = 0x0000;  // 0.0 dB (unity)
constexpr int16_t kUacGainMax = 0x0C00;  // +12.0 dB in UAC 8.8 fixed-point
constexpr int16_t kUacGainRes = 0x0100;  // 1.0 dB step

constexpr auto kDeviceEnumCacheTtl = std::chrono::milliseconds(250);
constexpr auto kStartFailureBackoff = std::chrono::seconds(1);

}  // namespace

MicManager::MicManager(KernelState* kernel_state)
    : kernel_state_(kernel_state) {}

MicManager::~MicManager() { Reset(); }

std::string MicManager::SelectorForSlot(uint32_t user_index) const {
  if (user_index == 0) {
    return cvars::mic_input_device;
  }
  if (user_index == 1) {
    return cvars::mic_input_device_2;
  }
  return "none";
}

void MicManager::RefreshDeviceList(bool force_refresh) {
  std::string sel0;
  std::string sel1;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    const auto now = std::chrono::steady_clock::now();
    const bool selector_changed =
        (cvars::mic_input_device != last_selector_0_) ||
        (cvars::mic_input_device_2 != last_selector_1_);
    if (!force_refresh && !selector_changed &&
        last_enum_time_.time_since_epoch().count() != 0 &&
        (now - last_enum_time_) < kDeviceEnumCacheTtl) {
      return;
    }
    sel0 = cvars::mic_input_device;
    sel1 = cvars::mic_input_device_2;
  }

  // Enumerate outside mutex_: SDL_GetAudioDeviceFormat acquires SDL's per-
  // device lock, while CaptureCallback invokes data_ready_callback_ (which
  // locks mutex_) while already holding that device lock.
  auto* emulator = kernel_state_ ? kernel_state_->emulator() : nullptr;
  auto* audio_system = emulator ? emulator->audio_system() : nullptr;
  std::vector<apu::AudioInputDeviceInfo> devices;
  if (audio_system) {
    devices = audio_system->EnumerateInputDevices();
  }

  bool should_log = false;
  size_t device_count = 0;
  std::string cur_names;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    last_selector_0_ = sel0;
    last_selector_1_ = sel1;
    last_enum_time_ = std::chrono::steady_clock::now();

    const size_t prev_count = cached_devices_.size();
    std::string prev_names;
    for (const auto& d : cached_devices_) {
      prev_names += d.name + "|";
    }
    cached_devices_ = std::move(devices);
    device_count = cached_devices_.size();
    std::string cur_key;
    for (const auto& d : cached_devices_) {
      cur_key += d.name + "|";
    }
    if (prev_count != cached_devices_.size() || prev_names != cur_key ||
        !logged_initial_enum_) {
      logged_initial_enum_ = true;
      should_log = true;
      for (const auto& d : cached_devices_) {
        if (!cur_names.empty()) {
          cur_names += ", ";
        }
        cur_names += fmt::format(
            "'{}'{}{}{}", d.name,
            d.channels > 1 ? fmt::format(" [{}ch]", d.channels) : "",
            d.is_default ? " [default]" : "", d.is_usb_mic ? " [usb-mic]" : "");
      }
    }
  }
  if (should_log) {
    XELOGI("MicManager: enumerated {} audio input device(s) (selector0='{}', "
           "selector1='{}'): {}",
           device_count, sel0, sel1, cur_names.empty() ? "<none>" : cur_names);
  }
}

std::optional<apu::AudioInputDeviceInfo> MicManager::ResolveSlotDeviceLocked(
    uint32_t user_index) {
  if (user_index >= kMaxMicSlots) {
    return std::nullopt;
  }
  const std::string selector = SelectorForSlot(user_index);
  const std::string lower = apu::ToLowerAscii(selector);
  if (lower == "none" || lower == "off") {
    return std::nullopt;
  }
  return apu::ResolveAudioInputDevice(cached_devices_, selector, user_index,
                                      cvars::allow_mic_initialization);
}

bool MicManager::IsMicrophoneConnected(uint32_t user_index) {
  RefreshDeviceList(false);
  std::lock_guard<std::mutex> lock(mutex_);
  return ResolveSlotDeviceLocked(user_index).has_value();
}

bool MicManager::EnsureWorkerStartedLocked() {
  if (!scratch_guest_addr_) {
    scratch_guest_addr_ =
        kernel_state_->memory()->SystemHeapAlloc(kScratchSize);
    if (!scratch_guest_addr_) {
      XELOGE("MicManager: failed to allocate guest scratch memory");
      return false;
    }
  }
  if (worker_running_ && worker_thread_) {
    return true;
  }
  worker_running_ = true;
  worker_thread_ = object_ref<XHostThread>(new XHostThread(
      kernel_state_, 128 * 1024, 0,
      [this]() {
        WorkerThreadMain();
        return 0;
      },
      kernel_state_->GetSystemProcess()));
  // Paused/resumed cooperatively via MicManager::Pause()/Resume() so it is
  // never Mach-suspended while holding mutex_.
  worker_thread_->set_can_debugger_suspend(false);
  worker_thread_->set_name("Microphone Worker");
  worker_thread_->Create();
  return true;
}

void MicManager::StopWorker() {
  object_ref<XHostThread> thread_to_join;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    worker_running_ = false;
    paused_ = false;
    thread_to_join = std::move(worker_thread_);
  }
  worker_cond_.notify_all();

  if (thread_to_join) {
    thread_to_join->Wait(0, 0, 0, nullptr);
    thread_to_join.reset();
  }
}

void MicManager::Reset() {
  // Stop the worker first so no guest callbacks are in flight when captures
  // and guest scratch memory are torn down.
  StopWorker();

  std::array<std::unique_ptr<apu::AudioInputCapture>, kMaxMicSlots> to_stop;
  uint32_t scratch_to_free = 0;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    for (uint32_t i = 0; i < kMaxMicSlots; ++i) {
      to_stop[i] = std::move(slots_[i].capture);
      slots_[i].pending_reads.clear();
      slots_[i].state = XMicState::MicNotConnected;
      slots_[i].active_device_name.clear();
      slots_[i].active_device_id = 0;
      slots_[i].reads_completed = 0;
      slots_[i].underruns = 0;
      slots_[i].failed_device_name.clear();
      slots_[i].retry_after = {};
    }
    scratch_to_free = scratch_guest_addr_;
    scratch_guest_addr_ = 0;
  }

  for (auto& capture : to_stop) {
    if (capture) {
      capture->SetDataReadyCallback(nullptr);
      capture->Stop();
    }
  }
  if (scratch_to_free && kernel_state_ && kernel_state_->memory()) {
    kernel_state_->memory()->SystemHeapFree(scratch_to_free);
  }
}

void MicManager::Pause() {
  std::array<apu::AudioInputCapture*, kMaxMicSlots> captures = {};
  {
    std::unique_lock<std::mutex> lock(mutex_);
    paused_ = true;
    worker_cond_.notify_all();
    // Wait for any in-flight guest completion callback to return before
    // Emulator::Pause() suspends guest threads.
    callback_done_cond_.wait(lock, [&]() { return !in_callback_; });
    for (uint32_t i = 0; i < kMaxMicSlots; ++i) {
      captures[i] = slots_[i].capture.get();
    }
  }
  for (auto* capture : captures) {
    if (capture) {
      capture->Pause();
    }
  }
}

void MicManager::Resume() {
  std::array<apu::AudioInputCapture*, kMaxMicSlots> captures = {};
  {
    std::lock_guard<std::mutex> lock(mutex_);
    for (uint32_t i = 0; i < kMaxMicSlots; ++i) {
      captures[i] = slots_[i].capture.get();
    }
  }
  for (auto* capture : captures) {
    if (capture) {
      capture->Resume();
    }
  }
  {
    std::lock_guard<std::mutex> lock(mutex_);
    paused_ = false;
    const auto now = std::chrono::steady_clock::now();
    for (auto& slot : slots_) {
      slot.last_completed_at = now;
    }
    // Force device re-check in case the user changed mic_input_device in the
    // Audio blade while paused.
    last_enum_time_ = {};
  }
  worker_cond_.notify_all();
}

void MicManager::InvokeSimpleCompletion(uint32_t req_ptr,
                                        uint32_t completion_ptr,
                                        X_STATUS status) {
  if (!completion_ptr) {
    return;
  }
  uint64_t args[2] = {
      static_cast<uint64_t>(req_ptr),
      static_cast<uint64_t>(static_cast<uint32_t>(status)),
  };
  kernel_state_->processor()->Execute(
      XThread::GetCurrentThread()->thread_state(), completion_ptr, args, 2);
}

void MicManager::InvokeDataCompletion(uint32_t req_ptr,
                                      uint32_t completion_ptr, X_STATUS status,
                                      uint32_t num_packets,
                                      uint32_t packet_size) {
  if (!completion_ptr) {
    return;
  }
  uint32_t statuses_addr = 0;
  uint32_t lengths_addr = 0;
  if (status == X_STATUS_SUCCESS && scratch_guest_addr_ && num_packets > 0) {
    const uint32_t count = std::min(num_packets, kMaxPacketsPerRead);
    auto* statuses = kernel_state_->memory()->TranslateVirtual<xe::be<int32_t>*>(
        scratch_guest_addr_);
    auto* lengths = kernel_state_->memory()->TranslateVirtual<xe::be<uint16_t>*>(
        scratch_guest_addr_ + kScratchLengthsOffset);
    for (uint32_t i = 0; i < count; ++i) {
      statuses[i] = 0;
      lengths[i] = static_cast<uint16_t>(packet_size);
    }
    statuses_addr = scratch_guest_addr_;
    lengths_addr = scratch_guest_addr_ + kScratchLengthsOffset;
  }
  uint64_t args[4] = {
      static_cast<uint64_t>(req_ptr),
      static_cast<uint64_t>(static_cast<uint32_t>(status)),
      static_cast<uint64_t>(statuses_addr),
      static_cast<uint64_t>(lengths_addr),
  };
  kernel_state_->processor()->Execute(
      XThread::GetCurrentThread()->thread_state(), completion_ptr, args, 4);
}

void MicManager::CancelReads(std::deque<PendingRead>& reads, X_STATUS status) {
  while (!reads.empty()) {
    PendingRead pending = reads.front();
    reads.pop_front();
    InvokeDataCompletion(pending.req_ptr, pending.completion_ptr, status, 0, 0);
  }
}

X_STATUS MicManager::HandleRequest(uint32_t req_guest_addr) {
  if (!req_guest_addr) {
    return X_STATUS_INVALID_PARAMETER;
  }
  auto* mem = kernel_state_->memory();
  auto* header = mem->TranslateVirtual<X_MIC_REQUEST_HEADER*>(req_guest_addr);

  const XMicRequestType request_type = header->request_type;
  const uint16_t user_index = header->user_index;
  const uint32_t completion_ptr = header->completion_ptr;

  if (user_index >= kMaxMicSlots) {
    return X_STATUS_INVALID_PARAMETER;
  }
  if (static_cast<uint16_t>(request_type) >
      static_cast<uint16_t>(XMicRequestType::MicUnk)) {
    return X_STATUS_INVALID_DEVICE_REQUEST;
  }

  switch (request_type) {
    case XMicRequestType::MicGetStatus: {
      RefreshDeviceList(false);
      std::unique_ptr<apu::AudioInputCapture> stale_capture;
      std::deque<PendingRead> cancelled_reads;
      XMicState out_state = XMicState::MicNotConnected;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        Slot& slot = slots_[user_index];
        auto resolved = ResolveSlotDeviceLocked(user_index);

        if (slot.state == XMicState::MicRecording) {
          const bool capture_alive =
              slot.capture && slot.capture->IsRunning();
          const bool same_device =
              resolved.has_value() &&
              resolved->name == slot.active_device_name;
          if (!capture_alive || !same_device) {
            XELOGI("Mic[{}]: active device '{}' {} — signalling MicNeedsStop",
                   user_index, slot.active_device_name,
                   resolved.has_value()
                       ? fmt::format("changed to '{}'", resolved->name)
                       : "disconnected");
            stale_capture = std::move(slot.capture);
            cancelled_reads = std::move(slot.pending_reads);
            slot.pending_reads.clear();
            slot.state = XMicState::MicNeedsStop;
          }
        } else if (slot.state == XMicState::MicNeedsStop) {
          // Hold MicNeedsStop until the title calls MicStop.
        } else {
          const auto now = std::chrono::steady_clock::now();
          const bool in_backoff =
              resolved.has_value() &&
              resolved->name == slot.failed_device_name &&
              now < slot.retry_after;
          slot.state = (resolved.has_value() && !in_backoff)
                           ? XMicState::MicConnected
                           : XMicState::MicNotConnected;
        }
        out_state = slot.state;
      }

      if (stale_capture) {
        stale_capture->SetDataReadyCallback(nullptr);
        stale_capture->Stop();
      }
      if (!cancelled_reads.empty()) {
        CancelReads(cancelled_reads, kStatusDeviceNotConnected);
      }

      header->state = out_state;
      if (std::getenv("XE_MIC_STATS") != nullptr) {
        static std::array<uint32_t, kMaxMicSlots> last_logged_state = {
            0xFF, 0xFF, 0xFF, 0xFF};
        if (last_logged_state[user_index] != static_cast<uint32_t>(out_state)) {
          last_logged_state[user_index] = static_cast<uint32_t>(out_state);
          XELOGI("MicStats: MicGetStatus[{}] -> state={}", user_index,
                 static_cast<uint32_t>(out_state));
        }
      }
      return X_STATUS_SUCCESS;
    }

    case XMicRequestType::MicOpen: {
      RefreshDeviceList(true);
      bool connected = false;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        auto resolved = ResolveSlotDeviceLocked(user_index);
        connected = resolved.has_value();
        if (connected && slots_[user_index].state == XMicState::MicNotConnected) {
          slots_[user_index].state = XMicState::MicConnected;
        }
      }
      XELOGD("Mic[{}]: MicOpen -> {} (completion={:08X})", user_index,
             connected ? "connected" : "not connected", completion_ptr);
      InvokeSimpleCompletion(
          req_guest_addr, completion_ptr,
          connected ? X_STATUS_SUCCESS : kStatusDeviceNotConnected);
      return X_STATUS_PENDING;
    }

    case XMicRequestType::MicUsbControlTransfer: {
      auto* params = mem->TranslateVirtual<X_MIC_USB_CONTROL_PARAMS*>(
          req_guest_addr + sizeof(X_MIC_REQUEST_HEADER));
      const uint32_t data_ptr = params->data_buffer_ptr;
      const uint16_t data_len = params->data_length;
      const uint8_t b_request = params->b_request;

      if (data_ptr && data_len >= 2) {
        uint8_t* data = mem->TranslateVirtual(data_ptr);
        std::lock_guard<std::mutex> lock(mutex_);
        Slot& slot = slots_[user_index];
        switch (b_request) {
          case kUacGetMin: {
            const int16_t v = kUacGainMin;
            std::memcpy(data, &v, sizeof(v));
            break;
          }
          case kUacGetMax: {
            const int16_t v = kUacGainMax;
            std::memcpy(data, &v, sizeof(v));
            break;
          }
          case kUacGetRes: {
            const int16_t v = kUacGainRes;
            std::memcpy(data, &v, sizeof(v));
            break;
          }
          case kUacGetCur: {
            const int16_t v = slot.gain_raw;
            std::memcpy(data, &v, sizeof(v));
            break;
          }
          case kUacSetCur: {
            int16_t v = 0;
            std::memcpy(&v, data, sizeof(v));
            slot.gain_raw = v;
            // UAC 1.0 Feature Unit volume is signed 8.8 fixed-point dB
            // (0x0000 = 0 dB unity, 0x0C00 = +12 dB). CoreAudio already
            // applies the Mac's input volume slider, so treat 0 dB as 1.0x.
            const float db =
                std::clamp(static_cast<float>(v) / 256.0f, -24.0f, 18.0f);
            slot.gain_linear = std::pow(10.0f, db / 20.0f);
            if (std::getenv("XE_MIC_STATS") != nullptr) {
              XELOGI("MicStats: XMicSetGain[{}] raw=0x{:04X} ({:+.1f} dB, "
                     "{:.2f}x)",
                     user_index, static_cast<uint16_t>(v), db,
                     slot.gain_linear);
            }
            break;
          }
          default:
            XELOGD("Mic[{}]: unhandled USB control bRequest=0x{:02X} "
                   "wValue=0x{:04X}",
                   user_index, b_request, params->w_value.get());
            break;
        }
      }
      InvokeSimpleCompletion(req_guest_addr, completion_ptr, X_STATUS_SUCCESS);
      return X_STATUS_PENDING;
    }

    case XMicRequestType::MicStart: {
      auto* params = mem->TranslateVirtual<X_MIC_START_PARAMS*>(
          req_guest_addr + sizeof(X_MIC_REQUEST_HEADER));
      uint32_t sample_rate = params->sample_rate;
      uint32_t packet_size = params->packet_size;
      XELOGD("Mic[{}]: MicStart(rate={}, packet_size={}, completion={:08X})",
             user_index, sample_rate, packet_size, completion_ptr);
      if (sample_rate < 8000 || sample_rate > 96000) {
        sample_rate = 48000;
      }
      if (packet_size == 0 || packet_size > 4096) {
        packet_size = (sample_rate / 1000) * sizeof(int16_t);
      }

      RefreshDeviceList(true);
      std::unique_ptr<apu::AudioInputCapture> old_capture;
      std::deque<PendingRead> cancelled_reads;
      std::optional<apu::AudioInputDeviceInfo> resolved;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        resolved = ResolveSlotDeviceLocked(user_index);
        old_capture = std::move(slots_[user_index].capture);
        cancelled_reads = std::move(slots_[user_index].pending_reads);
        slots_[user_index].pending_reads.clear();
      }
      if (old_capture) {
        old_capture->SetDataReadyCallback(nullptr);
        old_capture->Stop();
      }
      if (!cancelled_reads.empty()) {
        CancelReads(cancelled_reads, kStatusCancelled);
      }

      auto* emulator = kernel_state_->emulator();
      auto* audio_system = emulator ? emulator->audio_system() : nullptr;
      if (!resolved.has_value() || !audio_system) {
        {
          std::lock_guard<std::mutex> lock(mutex_);
          slots_[user_index].state = XMicState::MicNotConnected;
        }
        InvokeSimpleCompletion(req_guest_addr, completion_ptr,
                               kStatusDeviceNotConnected);
        return X_STATUS_PENDING;
      }

      auto capture =
          audio_system->CreateInputCapture(resolved->id, resolved->name);
      if (!capture || !capture->Start(sample_rate, 1)) {
        bool should_log = false;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          Slot& slot = slots_[user_index];
          should_log = (slot.failed_device_name != resolved->name);
          slot.state = XMicState::MicNotConnected;
          slot.failed_device_name = resolved->name;
          slot.retry_after =
              std::chrono::steady_clock::now() + kStartFailureBackoff;
        }
        if (should_log) {
          XELOGW("Mic[{}]: failed to start capture on '{}' ({} Hz). "
                 "If macOS microphone permission was denied, enable it in "
                 "System Settings > Privacy & Security > Microphone.",
                 user_index, resolved->name, sample_rate);
        }
        InvokeSimpleCompletion(req_guest_addr, completion_ptr,
                               kStatusDeviceNotConnected);
        return X_STATUS_PENDING;
      }

      capture->SetDataReadyCallback([this]() {
        {
          std::lock_guard<std::mutex> lock(mutex_);
        }
        worker_cond_.notify_one();
      });

      bool worker_ok = false;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        worker_ok = EnsureWorkerStartedLocked();
        if (worker_ok) {
          Slot& slot = slots_[user_index];
          slot.capture = std::move(capture);
          slot.active_device_name = resolved->name;
          slot.active_device_id = resolved->id;
          slot.sample_rate = sample_rate;
          slot.packet_size = packet_size;
          slot.last_completed_at = std::chrono::steady_clock::now();
          slot.reads_completed = 0;
          slot.underruns = 0;
          slot.failed_device_name.clear();
          slot.retry_after = {};
          slot.state = XMicState::MicRecording;
        }
      }

      if (!worker_ok) {
        if (capture) {
          capture->SetDataReadyCallback(nullptr);
          capture->Stop();
        }
        InvokeSimpleCompletion(req_guest_addr, completion_ptr,
                               X_STATUS_UNSUCCESSFUL);
        return X_STATUS_PENDING;
      }

      XELOGI("Mic[{}]: recording from '{}' ({} Hz mono S16LE, packet={} bytes)",
             user_index, resolved->name, sample_rate, packet_size);
      InvokeSimpleCompletion(req_guest_addr, completion_ptr, X_STATUS_SUCCESS);
      return X_STATUS_PENDING;
    }

    case XMicRequestType::MicStop: {
      RefreshDeviceList(true);
      std::unique_ptr<apu::AudioInputCapture> old_capture;
      std::deque<PendingRead> cancelled_reads;
      uint64_t reads_done = 0;
      uint64_t underruns = 0;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        Slot& slot = slots_[user_index];
        old_capture = std::move(slot.capture);
        cancelled_reads = std::move(slot.pending_reads);
        slot.pending_reads.clear();
        reads_done = slot.reads_completed;
        underruns = slot.underruns;
        slot.active_device_name.clear();
        slot.active_device_id = 0;
        auto resolved = ResolveSlotDeviceLocked(user_index);
        slot.state = resolved.has_value() ? XMicState::MicConnected
                                          : XMicState::MicNotConnected;
      }
      if (old_capture) {
        old_capture->SetDataReadyCallback(nullptr);
        old_capture->Stop();
        XELOGI("Mic[{}]: stopped recording ({} reads, {} underruns)",
               user_index, reads_done, underruns);
      }
      if (!cancelled_reads.empty()) {
        CancelReads(cancelled_reads, kStatusCancelled);
      }
      InvokeSimpleCompletion(req_guest_addr, completion_ptr, X_STATUS_SUCCESS);
      return X_STATUS_PENDING;
    }

    case XMicRequestType::MicGetData: {
      auto* params = mem->TranslateVirtual<X_MIC_DATA_PARAMS*>(
          req_guest_addr + sizeof(X_MIC_REQUEST_HEADER));
      const uint32_t buffer_ptr = params->buffer_ptr;
      const uint32_t num_packets = params->num_packets;

      if (!buffer_ptr || num_packets == 0 ||
          num_packets > kMaxPacketsPerRead) {
        InvokeDataCompletion(req_guest_addr, completion_ptr,
                             X_STATUS_INVALID_PARAMETER, 0, 0);
        return X_STATUS_PENDING;
      }

      bool queued = false;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        Slot& slot = slots_[user_index];
        if (slot.state == XMicState::MicRecording && slot.capture &&
            slot.capture->IsRunning()) {
          PendingRead read;
          read.user_index = user_index;
          read.req_ptr = req_guest_addr;
          read.completion_ptr = completion_ptr;
          read.buffer_ptr = buffer_ptr;
          read.num_packets = num_packets;
          read.packet_size = slot.packet_size;
          read.queued_at = std::chrono::steady_clock::now();
          slot.pending_reads.push_back(read);
          queued = true;
        }
      }

      if (!queued) {
        InvokeDataCompletion(req_guest_addr, completion_ptr,
                             kStatusDeviceNotConnected, 0, 0);
        return X_STATUS_PENDING;
      }

      worker_cond_.notify_one();
      return X_STATUS_PENDING;
    }

    case XMicRequestType::MicGetSampleRates: {
      InvokeSimpleCompletion(req_guest_addr, completion_ptr, X_STATUS_SUCCESS);
      return X_STATUS_PENDING;
    }

    case XMicRequestType::MicGetCapabilities: {
      // Upstream Xenia Canary layout puts X_MIC_CAPABILITIES at +0x18.
      auto* caps = mem->TranslateVirtual<X_MIC_CAPABILITIES*>(
          req_guest_addr + sizeof(X_MIC_REQUEST_HEADER) + 4);
      caps->features = 0x100;
      caps->format_tag = 1;  // PCM
      caps->channels = 1;
      caps->sample_rates = 48000;
      caps->bits_per_sample = 16;
      caps->frame_length = 96;
      caps->mic_color = 0;
      caps->vendor_id = 0x046D;   // Logitech (Rock Band / Guitar Hero USB mic)
      caps->product_id = 0x0A03;  // Logitech USB Microphone
      caps->revision = 0x0102;
      caps->device_id = (6u << 28) | static_cast<uint32_t>(user_index);
      InvokeSimpleCompletion(req_guest_addr, completion_ptr, X_STATUS_SUCCESS);
      return X_STATUS_PENDING;
    }

    default: {
      XELOGD("Mic[{}]: unhandled MicDeviceRequest action=0x{:04X}", user_index,
             static_cast<uint16_t>(request_type));
      InvokeSimpleCompletion(req_guest_addr, completion_ptr, X_STATUS_SUCCESS);
      return X_STATUS_PENDING;
    }
  }
}

void MicManager::WorkerThreadMain() {
  const bool stats_enabled = std::getenv("XE_MIC_STATS") != nullptr;
  auto stats_window_start = std::chrono::steady_clock::now();
  uint64_t stats_reads = 0;
  uint64_t stats_underruns = 0;
  int32_t stats_peak = 0;

  std::vector<uint8_t> pcm_buf;

  while (true) {
    PendingRead ready_read;
    bool has_ready = false;
    bool timed_out = false;
    bool failed_capture = false;
    float gain = 1.0f;
    size_t total_bytes = 0;
    size_t got_bytes = 0;

    {
      std::unique_lock<std::mutex> lock(mutex_);
      while (worker_running_) {
        if (paused_) {
          worker_cond_.wait(lock);
          continue;
        }

        const auto now = std::chrono::steady_clock::now();
        auto earliest_deadline = now + std::chrono::milliseconds(50);
        bool any_pending = false;

        for (uint32_t i = 0; i < kMaxMicSlots; ++i) {
          Slot& slot = slots_[i];
          if (slot.pending_reads.empty()) {
            continue;
          }
          any_pending = true;

          PendingRead& front = slot.pending_reads.front();
          const size_t want_bytes =
              static_cast<size_t>(front.num_packets) * front.packet_size;

          if (!slot.capture || !slot.capture->IsRunning()) {
            ready_read = front;
            slot.pending_reads.pop_front();
            failed_capture = true;
            has_ready = true;
            in_callback_ = true;
            break;
          }

          const size_t avail = slot.capture->AvailableBytes();
          // Only synthesize a silence underrun if no real capture audio has
          // satisfied a read for 100 ms (avoids spurious underruns when a
          // title pre-queues a deep ring of reads all at once).
          const auto pace_base = std::max(front.queued_at, slot.last_completed_at);
          const auto deadline = pace_base + std::chrono::milliseconds(100);

          if (avail >= want_bytes || now >= deadline) {
            ready_read = front;
            slot.pending_reads.pop_front();
            slot.last_completed_at = now;
            total_bytes = want_bytes;
            gain = slot.gain_linear;
            timed_out = (avail < want_bytes);
            pcm_buf.resize(total_bytes);
            got_bytes = slot.capture->Read(pcm_buf.data(), total_bytes);
            if (got_bytes < total_bytes) {
              std::memset(pcm_buf.data() + got_bytes, 0,
                          total_bytes - got_bytes);
            }
            ++slot.reads_completed;
            if (timed_out) {
              ++slot.underruns;
            }
            has_ready = true;
            in_callback_ = true;
            break;
          }

          if (deadline < earliest_deadline) {
            earliest_deadline = deadline;
          }
        }

        if (has_ready) {
          break;
        }
        if (!any_pending) {
          worker_cond_.wait(lock);
        } else {
          worker_cond_.wait_until(lock, earliest_deadline);
        }
      }

      if (!worker_running_ && !has_ready) {
        break;
      }
    }

    if (!has_ready) {
      continue;
    }

    if (failed_capture) {
      InvokeDataCompletion(ready_read.req_ptr, ready_read.completion_ptr,
                           kStatusDeviceNotConnected, 0, 0);
    } else {
      // Apply software gain (from XMicSetGain) and track optional peak stats.
      auto* samples = reinterpret_cast<int16_t*>(pcm_buf.data());
      const size_t sample_count = total_bytes / sizeof(int16_t);
      const bool apply_gain = std::abs(gain - 1.0f) > 0.001f;
      if (apply_gain || stats_enabled) {
        for (size_t i = 0; i < sample_count; ++i) {
          int32_t s = samples[i];
          if (apply_gain) {
            s = static_cast<int32_t>(std::lround(static_cast<float>(s) * gain));
            s = std::clamp<int32_t>(s, -32768, 32767);
            samples[i] = static_cast<int16_t>(s);
          }
          if (stats_enabled) {
            stats_peak = std::max(stats_peak, std::abs(s));
          }
        }
      }

      // Copy S16LE PCM directly into guest buffer (xmic.lib / game expects
      // little-endian 16-bit PCM).
      uint8_t* guest_dst =
          kernel_state_->memory()->TranslateVirtual(ready_read.buffer_ptr);
      std::memcpy(guest_dst, pcm_buf.data(), total_bytes);

      InvokeDataCompletion(ready_read.req_ptr, ready_read.completion_ptr,
                           X_STATUS_SUCCESS, ready_read.num_packets,
                           ready_read.packet_size);

      if (stats_enabled) {
        ++stats_reads;
        if (timed_out) {
          ++stats_underruns;
        }
        const auto now = std::chrono::steady_clock::now();
        const double elapsed_s =
            std::chrono::duration<double>(now - stats_window_start).count();
        if (elapsed_s >= 5.0) {
          XELOGI("MicStats {:.1f}s: {} reads ({:.1f}/s), {} underruns, "
                 "peak={}/32767",
                 elapsed_s, stats_reads, stats_reads / elapsed_s,
                 stats_underruns, stats_peak);
          stats_window_start = now;
          stats_reads = 0;
          stats_underruns = 0;
          stats_peak = 0;
        }
      }
    }

    {
      std::lock_guard<std::mutex> lock(mutex_);
      in_callback_ = false;
    }
    callback_done_cond_.notify_all();
  }
}

}  // namespace kernel
}  // namespace xe
