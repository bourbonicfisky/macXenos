/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APU_COREAUDIO_COREAUDIO_AUDIO_DRIVER_H_
#define XENIA_APU_COREAUDIO_COREAUDIO_AUDIO_DRIVER_H_

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <dispatch/dispatch.h>

#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

#include "xenia/apu/audio_driver.h"
#include "xenia/apu/coreaudio/ac3_spdif_encoder.h"
#include "xenia/apu/coreaudio/dialogue_enhancer.h"
#include "xenia/base/threading.h"

namespace xe {
namespace apu {
namespace coreaudio {

enum class SurroundMode {
  kAuto,
  kStereo,
  kPcm51,
  kAc3,
};

enum class ActiveOutputMode {
  kStereoPcm,
  kSurround51Pcm,
  kAc3SpdifPassthrough,
};

struct CoreAudioOutputDeviceInfo {
  uint32_t id = 0;  // CoreAudio AudioDeviceID
  std::string name;
  uint32_t channels = 2;
  double nominal_sample_rate = 48000.0;
  bool is_default = false;
  bool is_surround = false;
  bool supports_ac3_passthrough = false;
  // Hardware output channel names (length == channels when non-empty; each
  // entry may be empty if the device did not provide a custom element name).
  std::vector<std::string> channel_names;
};

// Optional user-defined mapping from Xbox 360 5.1 channels
// (0=FL, 1=FR, 2=C, 3=LFE, 4=BL, 5=BR) to 1-based CoreAudio hardware output
// channel numbers (0 = unmapped/muted).
struct CustomChannelMap {
  bool enabled = false;
  std::array<uint32_t, 6> hw_channels = {0, 0, 0, 0, 0, 0};

  bool operator==(const CustomChannelMap& other) const {
    return enabled == other.enabled && hw_channels == other.hw_channels;
  }
  bool operator!=(const CustomChannelMap& other) const {
    return !(*this == other);
  }
};

// Describes a host output device's hardware channel configuration as reported
// by CoreAudio HAL, separated out so channel selection and channel-map logic
// can be tested deterministically without live hardware.
struct DeviceChannelLayoutInfo {
  uint32_t output_channels = 2;
  bool has_surround_layout = false;
  bool supports_ac3_passthrough = false;
  // 1-based hardware channel indices preferred for stereo playback (from
  // kAudioDevicePropertyPreferredChannelsForStereo; {1, 2} when unspecified).
  uint32_t stereo_channels[2] = {1, 2};
  // Ordered per-hardware-channel AudioChannelLabel values when known (empty if
  // the device does not advertise labelled channels).
  std::vector<uint32_t> channel_labels;
  std::string layout_description;
};

// Enumerates currently connected CoreAudio playback devices.
std::vector<CoreAudioOutputDeviceInfo> EnumerateCoreAudioOutputDevices();

// Parses cvars::audio_surround_mode ("auto", "stereo", "pcm51", "ac3").
SurroundMode ParseSurroundMode(std::string_view value);

// Parses cvars::audio_channel_map ("auto" or 6 comma-separated 1-based
// CoreAudio output channel indices for FL,FR,C,LFE,BL,BR; 0 = muted).
CustomChannelMap ParseCustomChannelMap(std::string_view value);

// Builds an AUHAL kAudioOutputUnitProperty_ChannelMap (length ==
// hw_output_channels) from an enabled CustomChannelMap. Unmapped hardware
// outputs receive -1 (silence).
std::vector<int32_t> BuildCustomChannelMap(const CustomChannelMap& custom,
                                           uint32_t hw_output_channels);

// Returns true if |layout_tag| describes a discrete multichannel surround
// speaker layout (>= 5.1, e.g. MPEG 5.1 / AudioUnit 5.1 / 6.1 / 7.1).
bool IsSurroundLayoutTag(uint32_t layout_tag);

// Resolves the actual CoreAudio output path (Stereo PCM, 5.1 LPCM, or
// Dolby Digital 5.1 AC-3 IEC 61937 passthrough) for the requested surround
// mode, optional custom channel map, and host device capabilities.
ActiveOutputMode ResolveOutputMode(uint32_t guest_channels,
                                   bool need_format_conversion,
                                   SurroundMode mode,
                                   const DeviceChannelLayoutInfo& layout,
                                   const CustomChannelMap& custom_map = {});

// Decides whether an AUHAL PCM input stream should be 2-channel stereo or
// 6-channel 5.1 surround given the guest stream channel count and the target
// host device's real speaker layout (equivalent to SurroundMode::kAuto).
uint32_t DetermineOutputChannels(uint32_t guest_channels,
                                 const DeviceChannelLayoutInfo& layout);

// Builds an AUHAL kAudioOutputUnitProperty_ChannelMap (length ==
// layout.output_channels, entries are 0-based input channel indices or -1 for
// silence). Returns an empty vector when the default 1:1 identity mapping is
// already exact.
std::vector<int32_t> BuildChannelMap(uint32_t output_channels,
                                     const DeviceChannelLayoutInfo& layout);

// Fixed-capacity lock-free single-producer / single-consumer ring buffer of
// raw guest audio frames. Producer (SubmitFrame) writes into slot[write & mask]
// and publishes write_index_ with release semantics; consumer (CoreAudio RT
// render callback) reads with acquire semantics and never locks or allocates.
class FrameRingBuffer {
 public:
  // Power of two strictly greater than AudioSystem::kMaximumQueuedFrames (64).
  static constexpr size_t kCapacity = 128;
  static constexpr size_t kMask = kCapacity - 1;

  FrameRingBuffer() = default;

  bool Push(const float* samples, size_t float_count);
  bool Pop(float* dst, size_t float_count);
  size_t Size() const;
  void Clear();

 private:
  alignas(64) std::atomic<uint32_t> write_index_{0};
  alignas(64) std::atomic<uint32_t> read_index_{0};
  std::array<std::array<float, AudioDriver::kFrameSamplesMax>, kCapacity>
      slots_{};
};

// Fixed-capacity lock-free SPSC ring buffer of 6144-byte IEC 61937-3 AC-3
// S/PDIF bursts (32 slots = ~1.02 s at 48 kHz).
class SpdifBurstRingBuffer {
 public:
  static constexpr size_t kCapacity = 32;
  static constexpr size_t kMask = kCapacity - 1;
  using Burst = std::array<uint8_t, Ac3SpdifEncoder::kSpdifBurstBytes>;

  SpdifBurstRingBuffer() = default;

  bool Push(const Burst& burst);
  bool Pop(Burst* dst);
  size_t Size() const;
  void Clear();

 private:
  alignas(64) std::atomic<uint32_t> write_index_{0};
  alignas(64) std::atomic<uint32_t> read_index_{0};
  std::array<Burst, kCapacity> slots_{};
};

class CoreAudioDriver : public AudioDriver {
 public:
  CoreAudioDriver(xe::threading::Semaphore* semaphore,
                  uint32_t frequency = kFrameFrequencyDefault,
                  uint32_t channels = kFrameChannelsDefault,
                  bool need_format_conversion = true);
  ~CoreAudioDriver() override;

  bool Initialize() override;
  void SubmitFrame(float* frame) override;
  void Pause() override;
  void Resume() override;
  void SetVolume(float volume) override {
    volume_.store(volume, std::memory_order_relaxed);
  }
  void Shutdown() override;

  // Re-evaluates cvars::audio_output_device and cvars::audio_surround_mode and
  // hot-swaps the active CoreAudio device or output mode if changed.
  void RefreshOutputDevice(bool force_reopen = false);

  // Re-reads cvars::audio_dialogue_enhance and applies it lock-free on the
  // next audio frame without interrupting playback.
  void RefreshDialogueEnhance();
  void SetDialogueEnhanceLevel(DialogueEnhanceLevel level) {
    dialogue_enhance_level_.store(level, std::memory_order_release);
  }
  DialogueEnhanceLevel dialogue_enhance_level() const {
    return dialogue_enhance_level_.load(std::memory_order_acquire);
  }

  // Read-only accessors for diagnostics and tests.
  uint32_t output_channels() const {
    return output_channels_.load(std::memory_order_acquire);
  }
  uint32_t current_device_id() const {
    return current_device_id_.load(std::memory_order_acquire);
  }
  bool using_silent_fallback() const {
    return using_silent_fallback_.load(std::memory_order_acquire);
  }
  ActiveOutputMode active_output_mode() const {
    return active_output_mode_.load(std::memory_order_acquire);
  }

 private:
  static OSStatus RenderCallback(void* in_ref_con,
                                 AudioUnitRenderActionFlags* io_action_flags,
                                 const AudioTimeStamp* in_time_stamp,
                                 UInt32 in_bus_number, UInt32 in_number_frames,
                                 AudioBufferList* io_data);
  static OSStatus PassthroughIOProc(AudioDeviceID in_device,
                                    const AudioTimeStamp* in_now,
                                    const AudioBufferList* in_input_data,
                                    const AudioTimeStamp* in_input_time,
                                    AudioBufferList* out_output_data,
                                    const AudioTimeStamp* in_output_time,
                                    void* in_client_data);

  OSStatus RenderFrames(UInt32 num_frames, AudioBufferList* io_data);
  OSStatus RenderPassthrough(AudioBufferList* out_output_data);
  void FillCurrentFrameFromRing();
  void LogStatsFromCallback();

  // All AudioUnit / HAL reconfiguration runs serialized on reconfig_queue_.
  bool OpenOutputOnQueue(AudioDeviceID device_id,
                         const std::string& device_name);
  bool OpenAudioUnitOnQueue(AudioDeviceID device_id,
                            const std::string& device_name,
                            const DeviceChannelLayoutInfo& layout,
                            uint32_t out_channels,
                            const CustomChannelMap& custom_map);
  void CloseAudioUnitOnQueue(bool release_queued_permits);
  bool OpenPassthroughStreamOnQueue(AudioDeviceID device_id,
                                    const std::string& device_name);
  void ClosePassthroughStreamOnQueue(bool release_pending_permits);
  void StartSilentFallbackOnQueue();
  void StopSilentFallbackOnQueue();
  void ReconfigureOnQueue(bool force_reopen);
  void InstallSystemListeners();
  void RemoveSystemListeners();
  void InstallDeviceListenersOnQueue(AudioDeviceID device_id);
  void RemoveDeviceListenersOnQueue();

  xe::threading::Semaphore* semaphore_ = nullptr;
  uint32_t frame_frequency_ = kFrameFrequencyDefault;
  uint32_t frame_channels_ = kFrameChannelsDefault;
  uint32_t channel_samples_ = kChannelSamplesDefault;
  uint32_t frame_sample_count_ = kFrameSamplesMax;
  bool need_format_conversion_ = true;

  std::atomic<float> volume_{1.0f};
  std::atomic<bool> initialized_{false};
  std::atomic<bool> shutting_down_{false};
  std::atomic<bool> paused_{false};
  std::atomic<uint32_t> output_channels_{2};
  std::atomic<uint32_t> current_device_id_{kAudioObjectUnknown};
  std::atomic<bool> using_silent_fallback_{false};
  std::atomic<ActiveOutputMode> active_output_mode_{
      ActiveOutputMode::kStereoPcm};
  std::atomic<DialogueEnhanceLevel> dialogue_enhance_level_{
      DialogueEnhanceLevel::kOff};

  // Producer-side serialization only; NEVER touched by the real-time render
  // callback or IOProc.
  std::mutex producer_mutex_;
  FrameRingBuffer ring_;
  DialogueEnhancer producer_dialogue_enhancer_;

  // AC-3 S/PDIF passthrough state (producer encodes into spdif_ring_; RT
  // PassthroughIOProc reads bursts lock-free and paces semaphore_).
  Ac3SpdifEncoder ac3_encoder_;
  SpdifBurstRingBuffer spdif_ring_;
  SpdifBurstRingBuffer::Burst encoder_burst_{};
  SpdifBurstRingBuffer::Burst active_burst_{};
  size_t active_burst_byte_pos_ = Ac3SpdifEncoder::kSpdifBurstBytes;
  uint32_t passthrough_sample_accum_ = 0;
  std::atomic<uint32_t> pending_guest_frames_{0};

  // Render-thread-only scratch buffers and DSP state (pre-allocated in
  // Initialize, never resized while the AudioUnit is running).
  std::array<float, kFrameSamplesMax> popped_frame_{};
  std::array<float, kFrameSamplesMax> current_frame_{};
  uint32_t current_frame_pos_ = 0;
  DialogueEnhancer rt_dialogue_enhancer_;

  // CoreAudio HAL & AudioUnit state (owned by reconfig_queue_).
  dispatch_queue_t reconfig_queue_ = nullptr;
  dispatch_source_t silent_timer_ = nullptr;
  AudioUnit audio_unit_ = nullptr;
  AudioDeviceIOProcID passthrough_io_proc_id_ = nullptr;
  AudioDeviceID passthrough_device_id_ = kAudioObjectUnknown;
  AudioStreamID passthrough_stream_id_ = kAudioObjectUnknown;
  UInt32 passthrough_stream_index_ = 0;
  AudioStreamBasicDescription saved_physical_format_{};
  bool saved_physical_format_valid_ = false;
  bool owns_hog_mode_ = false;

  AudioDeviceID listened_device_id_ = kAudioObjectUnknown;
  double current_hw_sample_rate_ = 0.0;
  uint32_t current_hw_channels_ = 0;
  bool current_is_surround_ = false;
  SurroundMode current_surround_mode_ = SurroundMode::kAuto;
  CustomChannelMap current_channel_map_{};
  std::string current_device_name_;
  bool follow_default_device_ = true;

  AudioObjectPropertyListenerBlock system_listener_block_ = nullptr;
  AudioObjectPropertyListenerBlock device_listener_block_ = nullptr;
  bool system_listeners_installed_ = false;

  // XE_APU_STATS=1 diagnostics.
  bool stats_enabled_ = false;
  uint64_t stats_window_start_ns_ = 0;
  uint32_t stats_callbacks_ = 0;
  std::atomic<uint32_t> stats_submitted_{0};
  uint32_t stats_underruns_ = 0;
  uint32_t stats_underrun_runs_ = 0;
  bool stats_in_underrun_ = false;
  size_t stats_depth_min_ = SIZE_MAX;
  size_t stats_depth_max_ = 0;

  // XE_APU_DUMP=<path> diagnostics (written before mute & volume, matching
  // SDLAudioDriver).
  FILE* dump_file_ = nullptr;
  FILE* dump_flags_file_ = nullptr;
};

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe

#endif  // XENIA_APU_COREAUDIO_COREAUDIO_AUDIO_DRIVER_H_
