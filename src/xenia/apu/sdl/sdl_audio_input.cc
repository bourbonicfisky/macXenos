/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/apu/sdl/sdl_audio_input.h"

#include <algorithm>
#include <chrono>
#include <cstring>

#include "xenia/apu/apu_flags.h"
#include "xenia/base/logging.h"

namespace xe {
namespace apu {
namespace sdl {

namespace {

// Ensures SDL3's audio subsystem is initialized for device enumeration without
// repeatedly initializing and tearing down CoreAudio listeners.
bool EnsureSDLAudioReady() {
  if (SDL_WasInit(SDL_INIT_AUDIO)) {
    return true;
  }
  static std::mutex init_mutex;
  std::lock_guard<std::mutex> lock(init_mutex);
  if (SDL_WasInit(SDL_INIT_AUDIO)) {
    return true;
  }
  if (!xe::helper::sdl::SDLHelper::Prepare()) {
    return false;
  }
  if (!SDL_InitSubSystem(SDL_INIT_AUDIO)) {
    XELOGW("SDLAudioInput: SDL_InitSubSystem(SDL_INIT_AUDIO) failed: {}",
           SDL_GetError());
    return false;
  }
  return true;
}

}  // namespace

std::vector<AudioInputDeviceInfo> EnumerateSDLAudioInputDevices() {
  std::vector<AudioInputDeviceInfo> result;
  if (!EnsureSDLAudioReady()) {
    return result;
  }

  std::string default_name;
  if (const char* def = SDL_GetAudioDeviceName(
          SDL_AUDIO_DEVICE_DEFAULT_RECORDING)) {
    default_name = def;
  }

  int count = 0;
  SDL_AudioDeviceID* ids = SDL_GetAudioRecordingDevices(&count);
  if (!ids) {
    return result;
  }

  result.reserve(static_cast<size_t>(std::max(count, 0)));
  bool matched_default = false;
  for (int i = 0; i < count; ++i) {
    const char* name_cstr = SDL_GetAudioDeviceName(ids[i]);
    if (!name_cstr || !*name_cstr) {
      continue;
    }
    AudioInputDeviceInfo info;
    info.id = static_cast<uint32_t>(ids[i]);
    info.name = name_cstr;
    SDL_AudioSpec dev_spec = {};
    if (SDL_GetAudioDeviceFormat(ids[i], &dev_spec, nullptr) &&
        dev_spec.channels > 0) {
      info.channels = static_cast<uint32_t>(dev_spec.channels);
    }
    if (!matched_default && !default_name.empty() &&
        info.name == default_name) {
      info.is_default = true;
      matched_default = true;
    }
    info.is_usb_mic = IsKnownConsoleUsbMicName(info.name);
    result.push_back(std::move(info));
  }
  SDL_free(ids);

  if (!matched_default && !result.empty()) {
    result.front().is_default = true;
  }
  return result;
}

SDLAudioInputCapture::SDLAudioInputCapture(uint32_t device_id,
                                           std::string device_name)
    : device_id_(device_id), device_name_(std::move(device_name)) {}

SDLAudioInputCapture::~SDLAudioInputCapture() { Stop(); }

bool SDLAudioInputCapture::Start(uint32_t sample_rate, uint32_t channels) {
  Stop();

  if (sample_rate == 0 || channels == 0 || channels > 2) {
    XELOGW("SDLAudioInputCapture: invalid format {} Hz x {} ch", sample_rate,
           channels);
    return false;
  }

#if XE_PLATFORM_MAC
  const MacMicPermission perm = CheckAndRequestMacMicrophonePermission();
  if (perm == MacMicPermission::kPending) {
    XELOGD("SDLAudioInputCapture: waiting for macOS microphone permission "
           "before opening '{}'",
           device_name_);
    return false;
  }
  if (perm == MacMicPermission::kDenied) {
    XELOGD("SDLAudioInputCapture: macOS microphone permission denied; enable "
           "it in System Settings > Privacy & Security > Microphone");
    return false;
  }
#endif

  if (!xe::helper::sdl::SDLHelper::Prepare()) {
    return false;
  }
  if (!SDL_InitSubSystem(SDL_INIT_AUDIO)) {
    XELOGE("SDLAudioInputCapture: SDL_InitSubSystem(SDL_INIT_AUDIO) failed: {}",
           SDL_GetError());
    return false;
  }
  sdl_subsystem_init_ = true;

  sample_rate_ = sample_rate;
  channels_ = channels;
  capture_channels_ = channels;

  // Bounded 250 ms ring buffer: large enough to absorb OS scheduling jitter,
  // small enough that microphone latency never builds up.
  const size_t bytes_per_sec =
      static_cast<size_t>(sample_rate_) * channels_ * sizeof(int16_t);
  const size_t ring_capacity = std::max<size_t>(bytes_per_sec / 4, 4096);
  {
    std::lock_guard<std::mutex> lock(mutex_);
    ring_.assign(ring_capacity, 0);
    read_pos_ = 0;
    write_pos_ = 0;
    buffered_bytes_ = 0;
  }

  const SDL_AudioDeviceID target_id =
      device_id_ ? static_cast<SDL_AudioDeviceID>(device_id_)
                 : SDL_AUDIO_DEVICE_DEFAULT_RECORDING;

  // Multi-channel USB audio interfaces (e.g. Audient EVO 4 with Mic 1, Mic 2,
  // and Loopback 3-4) get heavily attenuated and polluted by loopback when
  // downmixed to mono by CoreAudio/SDL. Open at the device's native channel
  // count and extract the selected channel cleanly in OnAudioData.
  if (channels_ == 1) {
    SDL_AudioSpec hw_native = {};
    if (SDL_GetAudioDeviceFormat(target_id, &hw_native, nullptr) &&
        hw_native.channels > 1 && hw_native.channels <= 8) {
      capture_channels_ = static_cast<uint32_t>(hw_native.channels);
    }
  }

  SDL_AudioSpec spec = {};
  spec.format = SDL_AUDIO_S16LE;
  spec.channels = static_cast<int>(capture_channels_);
  spec.freq = static_cast<int>(sample_rate_);

  SDL_AudioStream* stream =
      SDL_OpenAudioDeviceStream(target_id, &spec, CaptureCallback, this);
  if (!stream && capture_channels_ != channels_) {
    capture_channels_ = channels_;
    spec.channels = static_cast<int>(channels_);
    stream = SDL_OpenAudioDeviceStream(target_id, &spec, CaptureCallback, this);
  }
  if (!stream) {
    XELOGE("SDLAudioInputCapture: SDL_OpenAudioDeviceStream('{}' id={}) "
           "failed: {}",
           device_name_, device_id_, SDL_GetError());
    SDL_QuitSubSystem(SDL_INIT_AUDIO);
    sdl_subsystem_init_ = false;
    return false;
  }

  // Record the actual opened physical device name if we opened default.
  if (device_name_.empty()) {
    if (const char* actual = SDL_GetAudioDeviceName(target_id)) {
      device_name_ = actual;
    }
  }

  stream_ = stream;
  running_.store(true, std::memory_order_release);

  if (!SDL_ResumeAudioStreamDevice(stream_)) {
    XELOGE("SDLAudioInputCapture: SDL_ResumeAudioStreamDevice failed: {}",
           SDL_GetError());
    Stop();
    return false;
  }

  SDL_AudioSpec hw_spec = {};
  int hw_frames = 0;
  SDL_AudioDeviceID opened_dev = SDL_GetAudioStreamDevice(stream_);
  if (SDL_GetAudioDeviceFormat(opened_dev, &hw_spec, &hw_frames)) {
    if (capture_channels_ > channels_) {
      XELOGI("SDLAudioInputCapture: started '{}' (target {} Hz mono S16LE from "
             "{}ch ch={}, hardware {} Hz {}ch, {} frames/callback)",
             device_name_, sample_rate_, capture_channels_,
             cvars::mic_input_channel, hw_spec.freq, hw_spec.channels,
             hw_frames);
    } else {
      XELOGI("SDLAudioInputCapture: started '{}' (target {} Hz {}ch S16LE, "
             "hardware {} Hz {}ch, {} frames/callback)",
             device_name_, sample_rate_, channels_, hw_spec.freq,
             hw_spec.channels, hw_frames);
    }
  } else {
    XELOGI("SDLAudioInputCapture: started '{}' ({} Hz {}ch S16LE)",
           device_name_, sample_rate_, channels_);
  }
  return true;
}

void SDLAudioInputCapture::Stop() {
  running_.store(false, std::memory_order_release);
  cond_.notify_all();

  if (stream_) {
    // SDL_DestroyAudioStream closes the recording device and waits for any
    // in-flight CaptureCallback to finish, so call without holding mutex_.
    SDL_DestroyAudioStream(stream_);
    stream_ = nullptr;
  }
  if (sdl_subsystem_init_) {
    SDL_QuitSubSystem(SDL_INIT_AUDIO);
    sdl_subsystem_init_ = false;
  }
  {
    std::lock_guard<std::mutex> lock(mutex_);
    read_pos_ = 0;
    write_pos_ = 0;
    buffered_bytes_ = 0;
  }
}

void SDLAudioInputCapture::Pause() {
  if (stream_) {
    SDL_PauseAudioStreamDevice(stream_);
  }
}

void SDLAudioInputCapture::Resume() {
  Clear();
  if (stream_) {
    SDL_ResumeAudioStreamDevice(stream_);
  }
}

bool SDLAudioInputCapture::IsRunning() const {
  return running_.load(std::memory_order_acquire) && stream_ != nullptr;
}

size_t SDLAudioInputCapture::Read(void* dst, size_t max_bytes) {
  if (!dst || max_bytes == 0) {
    return 0;
  }
  std::lock_guard<std::mutex> lock(mutex_);
  const size_t cap = ring_.size();
  if (cap == 0 || buffered_bytes_ == 0) {
    return 0;
  }
  const size_t to_read = std::min(max_bytes, buffered_bytes_);
  const size_t first_chunk = std::min(to_read, cap - read_pos_);
  std::memcpy(dst, ring_.data() + read_pos_, first_chunk);
  if (to_read > first_chunk) {
    std::memcpy(static_cast<uint8_t*>(dst) + first_chunk, ring_.data(),
                to_read - first_chunk);
  }
  read_pos_ = (read_pos_ + to_read) % cap;
  buffered_bytes_ -= to_read;
  return to_read;
}

size_t SDLAudioInputCapture::AvailableBytes() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return buffered_bytes_;
}

void SDLAudioInputCapture::Clear() {
  std::lock_guard<std::mutex> lock(mutex_);
  read_pos_ = 0;
  write_pos_ = 0;
  buffered_bytes_ = 0;
}

bool SDLAudioInputCapture::WaitForBytes(size_t min_bytes, uint32_t timeout_ms) {
  std::unique_lock<std::mutex> lock(mutex_);
  if (buffered_bytes_ >= min_bytes) {
    return true;
  }
  if (!running_.load(std::memory_order_acquire)) {
    return false;
  }
  cond_.wait_for(lock, std::chrono::milliseconds(timeout_ms), [&]() {
    return buffered_bytes_ >= min_bytes ||
           !running_.load(std::memory_order_acquire);
  });
  return buffered_bytes_ >= min_bytes;
}

void SDLAudioInputCapture::SetDataReadyCallback(
    std::function<void()> callback) {
  std::lock_guard<std::mutex> lock(mutex_);
  data_ready_callback_ = std::move(callback);
}

void SDLCALL SDLAudioInputCapture::CaptureCallback(void* userdata,
                                                   SDL_AudioStream* stream,
                                                   int /*additional_amount*/,
                                                   int /*total_amount*/) {
  auto* self = static_cast<SDLAudioInputCapture*>(userdata);
  if (self) {
    self->OnAudioData(stream);
  }
}

void SDLAudioInputCapture::OnAudioData(SDL_AudioStream* stream) {
  if (!running_.load(std::memory_order_acquire)) {
    return;
  }
  uint8_t temp[4096];
  int16_t mono[2048];
  const size_t in_frame_bytes =
      static_cast<size_t>(capture_channels_) * sizeof(int16_t);
  const int max_read =
      static_cast<int>((sizeof(temp) / in_frame_bytes) * in_frame_bytes);
  while (true) {
    const int avail = SDL_GetAudioStreamAvailable(stream);
    const int aligned_avail =
        (avail / static_cast<int>(in_frame_bytes)) *
        static_cast<int>(in_frame_bytes);
    if (aligned_avail <= 0) {
      break;
    }
    const int want = std::min<int>(aligned_avail, max_read);
    const int got = SDL_GetAudioStreamData(stream, temp, want);
    if (got <= 0) {
      break;
    }
    const uint8_t* out_data = temp;
    size_t out_bytes = static_cast<size_t>(got);
    if (capture_channels_ > 1 && channels_ == 1) {
      const auto* in_samples = reinterpret_cast<const int16_t*>(temp);
      const size_t frames = static_cast<size_t>(got) / in_frame_bytes;
      const int32_t ch_sel = cvars::mic_input_channel;
      if (ch_sel <= 0) {
        const int32_t denom = static_cast<int32_t>(capture_channels_);
        for (size_t f = 0; f < frames; ++f) {
          int32_t sum = 0;
          for (uint32_t c = 0; c < capture_channels_; ++c) {
            sum += in_samples[f * capture_channels_ + c];
          }
          mono[f] =
              static_cast<int16_t>(std::clamp<int32_t>(sum / denom, -32768, 32767));
        }
      } else {
        const uint32_t ch_idx = std::min<uint32_t>(
            static_cast<uint32_t>(ch_sel - 1), capture_channels_ - 1);
        for (size_t f = 0; f < frames; ++f) {
          mono[f] = in_samples[f * capture_channels_ + ch_idx];
        }
      }
      out_data = reinterpret_cast<const uint8_t*>(mono);
      out_bytes = frames * sizeof(int16_t);
    }
    std::function<void()> cb;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      AppendRingLocked(out_data, out_bytes);
      cb = data_ready_callback_;
    }
    cond_.notify_all();
    if (cb) {
      cb();
    }
  }
}

void SDLAudioInputCapture::AppendRingLocked(const uint8_t* data, size_t len) {
  const size_t cap = ring_.size();
  if (cap == 0 || len == 0) {
    return;
  }
  // If a single write exceeds the entire ring capacity, keep only the newest
  // tail so audio stays live.
  if (len >= cap) {
    data += (len - cap);
    len = cap;
    read_pos_ = 0;
    write_pos_ = 0;
    buffered_bytes_ = 0;
  }
  // Drop oldest bytes if adding |len| would overflow the ring.
  if (buffered_bytes_ + len > cap) {
    const size_t overflow = (buffered_bytes_ + len) - cap;
    // Align drop to frame size (channels * 2 bytes) to preserve sample alignment.
    const size_t frame_bytes = static_cast<size_t>(channels_) * sizeof(int16_t);
    const size_t aligned_drop =
        ((overflow + frame_bytes - 1) / frame_bytes) * frame_bytes;
    const size_t drop = std::min(aligned_drop, buffered_bytes_);
    read_pos_ = (read_pos_ + drop) % cap;
    buffered_bytes_ -= drop;
  }
  const size_t first_chunk = std::min(len, cap - write_pos_);
  std::memcpy(ring_.data() + write_pos_, data, first_chunk);
  if (len > first_chunk) {
    std::memcpy(ring_.data(), data + first_chunk, len - first_chunk);
  }
  write_pos_ = (write_pos_ + len) % cap;
  buffered_bytes_ += len;
}

}  // namespace sdl
}  // namespace apu
}  // namespace xe
