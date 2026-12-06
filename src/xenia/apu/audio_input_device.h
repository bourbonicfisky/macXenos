/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APU_AUDIO_INPUT_DEVICE_H_
#define XENIA_APU_AUDIO_INPUT_DEVICE_H_

#include <algorithm>
#include <cctype>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace xe {
namespace apu {

struct AudioInputDeviceInfo {
  uint32_t id = 0;          // Backend-specific device ID (e.g. SDL_AudioDeviceID)
  std::string name;         // Human-readable device name
  uint32_t channels = 1;    // Native hardware input channel count
  bool is_default = false;  // Host system default recording device
  bool is_usb_mic = false;  // Known console / rhythm-game USB microphone
};

// Live audio input capture stream producing S16LE PCM samples at the
// requested sample rate and channel count (typically 48000 Hz mono for
// Xbox 360 USB microphones).
class AudioInputCapture {
 public:
  virtual ~AudioInputCapture() = default;

  virtual bool Start(uint32_t sample_rate, uint32_t channels) = 0;
  virtual void Stop() = 0;
  virtual void Pause() = 0;
  virtual void Resume() = 0;
  virtual bool IsRunning() const = 0;
  virtual uint32_t sample_rate() const = 0;
  virtual uint32_t channels() const = 0;
  virtual const std::string& device_name() const = 0;

  // Non-blocking read of up to |max_bytes| of S16LE PCM into |dst|.
  // Returns the number of bytes actually read.
  virtual size_t Read(void* dst, size_t max_bytes) = 0;

  // Number of bytes currently buffered and ready to read.
  virtual size_t AvailableBytes() const = 0;

  // Discards any buffered audio samples.
  virtual void Clear() = 0;

  // Blocks until at least |min_bytes| are available, |timeout_ms| elapses,
  // or Stop() is called. Returns true if |min_bytes| are available.
  virtual bool WaitForBytes(size_t min_bytes, uint32_t timeout_ms) = 0;

  // Optional callback invoked on the capture thread whenever new PCM bytes
  // arrive in the ring buffer.
  virtual void SetDataReadyCallback(std::function<void()> callback) = 0;
};

inline std::string ToLowerAscii(std::string_view input) {
  std::string out(input.size(), '\0');
  std::transform(input.begin(), input.end(), out.begin(), [](unsigned char c) {
    return static_cast<char>(std::tolower(c));
  });
  return out;
}

// Identifies dedicated Xbox 360 / rhythm-game USB microphones (such as the
// Rock Band / Guitar Hero Logitech USB Microphone, VID 0x046D PID 0x0A03) so
// "auto" mode connects them out of the box without grabbing a Mac's built-in
// microphone when no USB mic is plugged in.
inline bool IsKnownConsoleUsbMicName(std::string_view name) {
  const std::string lower = ToLowerAscii(name);
  static constexpr std::string_view kKnownPatterns[] = {
      "logitech usb mic",
      "rock band",
      "guitar hero",
      "harmonix",
      "xbox 360",
      "xbox",
      "pdp",
      "singstar",
      "konami",
      "u-sing",
      "lips",
  };
  for (const auto pattern : kKnownPatterns) {
    if (lower.find(pattern) != std::string::npos) {
      return true;
    }
  }
  return false;
}

// Resolves a user-configured device selector ("auto", "none", "default", or an
// exact device name) against the currently enumerated recording devices.
inline std::optional<AudioInputDeviceInfo> ResolveAudioInputDevice(
    const std::vector<AudioInputDeviceInfo>& devices,
    std::string_view selector, uint32_t slot_index,
    bool allow_default_fallback = false) {
  const std::string lower_selector = ToLowerAscii(selector);
  if (lower_selector == "none" || lower_selector == "off") {
    return std::nullopt;
  }

  if (devices.empty()) {
    return std::nullopt;
  }

  auto find_default = [&]() -> std::optional<AudioInputDeviceInfo> {
    for (const auto& dev : devices) {
      if (dev.is_default) {
        return dev;
      }
    }
    return devices.front();
  };

  if (lower_selector == "default") {
    if (slot_index == 0) {
      return find_default();
    }
    return std::nullopt;
  }

  if (lower_selector.empty() || lower_selector == "auto") {
    uint32_t usb_match_index = 0;
    for (const auto& dev : devices) {
      if (dev.is_usb_mic) {
        if (usb_match_index == slot_index) {
          return dev;
        }
        ++usb_match_index;
      }
    }
    if (allow_default_fallback && slot_index == 0) {
      return find_default();
    }
    return std::nullopt;
  }

  // Exact name match first, then case-insensitive match.
  for (const auto& dev : devices) {
    if (dev.name == selector) {
      return dev;
    }
  }
  for (const auto& dev : devices) {
    if (ToLowerAscii(dev.name) == lower_selector) {
      return dev;
    }
  }
  return std::nullopt;
}

}  // namespace apu
}  // namespace xe

#endif  // XENIA_APU_AUDIO_INPUT_DEVICE_H_
