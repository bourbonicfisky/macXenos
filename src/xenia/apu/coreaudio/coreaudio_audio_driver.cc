/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/apu/coreaudio/coreaudio_audio_driver.h"

#include <Block.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <thread>

#include "xenia/apu/apu_flags.h"
#include "xenia/apu/audio_input_device.h"
#include "xenia/apu/audio_workgroup_mac.h"
#include "xenia/apu/conversion.h"
#include "xenia/base/assert.h"
#include "xenia/base/logging.h"
#include "xenia/base/profiling.h"

namespace xe {
namespace apu {
namespace coreaudio {

namespace {

constexpr uint32_t kIac3FormatId = 'IAC3';
constexpr uint32_t kDataSourceSpdif = 'spdf';
constexpr uint32_t kDataSourceOptical = 'optc';

struct PassthroughStreamMatch {
  AudioStreamID stream_id = kAudioObjectUnknown;
  UInt32 stream_index = 0;
  AudioStreamBasicDescription format{};
  bool is_compressed_ac3_format = false;
};

std::string CFStringToStdString(CFStringRef str) {
  if (!str) {
    return {};
  }
  if (const char* fast = CFStringGetCStringPtr(str, kCFStringEncodingUTF8)) {
    return std::string(fast);
  }
  const CFIndex length = CFStringGetLength(str);
  const CFIndex max_size =
      CFStringGetMaximumSizeForEncoding(length, kCFStringEncodingUTF8) + 1;
  if (max_size <= 0) {
    return {};
  }
  std::string out(static_cast<size_t>(max_size), '\0');
  if (!CFStringGetCString(str, out.data(), max_size, kCFStringEncodingUTF8)) {
    return {};
  }
  out.resize(std::strlen(out.c_str()));
  return out;
}

uint64_t MonotonicNowNs() {
  static mach_timebase_info_data_t timebase = []() {
    mach_timebase_info_data_t info = {};
    mach_timebase_info(&info);
    return info;
  }();
  const uint64_t ticks = mach_continuous_time();
  return static_cast<uint64_t>(
      (__uint128_t(ticks) * timebase.numer) / timebase.denom);
}

bool IsDeviceAlive(AudioDeviceID device_id) {
  if (device_id == kAudioObjectUnknown) {
    return false;
  }
  AudioObjectPropertyAddress addr = {
      kAudioDevicePropertyDeviceIsAlive,
      kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain,
  };
  UInt32 alive = 0;
  UInt32 size = sizeof(alive);
  if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size, &alive) !=
      noErr) {
    return false;
  }
  return alive != 0;
}

std::string GetDeviceName(AudioDeviceID device_id) {
  if (device_id == kAudioObjectUnknown) {
    return {};
  }
  AudioObjectPropertyAddress addr = {
      kAudioObjectPropertyName,
      kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain,
  };
  CFStringRef cf_name = nullptr;
  UInt32 size = sizeof(cf_name);
  if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size,
                                 &cf_name) != noErr ||
      !cf_name) {
    return {};
  }
  std::string name = CFStringToStdString(cf_name);
  CFRelease(cf_name);
  return name;
}

std::vector<std::string> GetDeviceOutputChannelNames(AudioDeviceID device_id,
                                                     uint32_t channels) {
  std::vector<std::string> names;
  if (device_id == kAudioObjectUnknown || channels == 0) {
    return names;
  }
  names.resize(channels);
  for (uint32_t ch = 1; ch <= channels; ++ch) {
    AudioObjectPropertyAddress addr = {
        kAudioObjectPropertyElementName,
        kAudioObjectPropertyScopeOutput,
        static_cast<AudioObjectPropertyElement>(ch),
    };
    if (!AudioObjectHasProperty(device_id, &addr)) {
      continue;
    }
    CFStringRef cf_name = nullptr;
    UInt32 size = sizeof(cf_name);
    if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size,
                                   &cf_name) == noErr &&
        cf_name) {
      names[ch - 1] = CFStringToStdString(cf_name);
      CFRelease(cf_name);
    }
  }
  return names;
}

UInt32 GetDeviceTransportType(AudioDeviceID device_id) {
  if (device_id == kAudioObjectUnknown) {
    return kAudioDeviceTransportTypeUnknown;
  }
  AudioObjectPropertyAddress addr = {
      kAudioDevicePropertyTransportType,
      kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain,
  };
  UInt32 transport = kAudioDeviceTransportTypeUnknown;
  UInt32 size = sizeof(transport);
  if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size,
                                 &transport) != noErr) {
    return kAudioDeviceTransportTypeUnknown;
  }
  return transport;
}

UInt32 GetDeviceOutputDataSource(AudioDeviceID device_id) {
  AudioObjectPropertyAddress addr = {
      kAudioDevicePropertyDataSource,
      kAudioObjectPropertyScopeOutput,
      kAudioObjectPropertyElementMain,
  };
  UInt32 source = 0;
  UInt32 size = sizeof(source);
  if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size,
                                 &source) != noErr) {
    return 0;
  }
  return source;
}

bool IsWirelessTransport(UInt32 transport) {
  switch (transport) {
    case kAudioDeviceTransportTypeBluetooth:
    case kAudioDeviceTransportTypeBluetoothLE:
    case kAudioDeviceTransportTypeAirPlay:
    case kAudioDeviceTransportTypeContinuityCaptureWireless:
      return true;
    default:
      return false;
  }
}

bool SupportsRawDigitalPcmPassthroughTransport(AudioDeviceID device_id,
                                               UInt32 transport) {
  switch (transport) {
    case kAudioDeviceTransportTypeHDMI:
    case kAudioDeviceTransportTypeDisplayPort:
    case kAudioDeviceTransportTypeUSB:
    case kAudioDeviceTransportTypeThunderbolt:
    case kAudioDeviceTransportTypeFireWire:
      return true;
    case kAudioDeviceTransportTypeBuiltIn: {
      const UInt32 src = GetDeviceOutputDataSource(device_id);
      return src == kDataSourceSpdif || src == kDataSourceOptical;
    }
    default:
      return false;
  }
}

bool RangeSupports48kHz(const AudioStreamRangedDescription& desc) {
  constexpr double kTarget = 48000.0;
  if (std::abs(desc.mFormat.mSampleRate - kTarget) < 1.0) {
    return true;
  }
  if (desc.mSampleRateRange.mMinimum <= kTarget + 1.0 &&
      desc.mSampleRateRange.mMaximum >= kTarget - 1.0) {
    return true;
  }
  return false;
}

bool IsCompressedAc3FormatId(AudioFormatID fmt_id) {
  return fmt_id == kAudioFormat60958AC3 || fmt_id == kAudioFormatAC3 ||
         fmt_id == kIac3FormatId;
}

bool FindPassthroughStreamFormat(AudioDeviceID device_id,
                                 PassthroughStreamMatch* out_match) {
  if (device_id == kAudioObjectUnknown) {
    return false;
  }
  const UInt32 transport = GetDeviceTransportType(device_id);
  if (IsWirelessTransport(transport)) {
    return false;
  }
  const bool allow_nonmixable_pcm =
      SupportsRawDigitalPcmPassthroughTransport(device_id, transport);

  AudioObjectPropertyAddress streams_addr = {
      kAudioDevicePropertyStreams,
      kAudioObjectPropertyScopeOutput,
      kAudioObjectPropertyElementMain,
  };
  UInt32 streams_size = 0;
  if (AudioObjectGetPropertyDataSize(device_id, &streams_addr, 0, nullptr,
                                     &streams_size) != noErr ||
      streams_size < sizeof(AudioStreamID)) {
    return false;
  }
  const size_t stream_count = streams_size / sizeof(AudioStreamID);
  std::vector<AudioStreamID> streams(stream_count);
  if (AudioObjectGetPropertyData(device_id, &streams_addr, 0, nullptr,
                                 &streams_size, streams.data()) != noErr) {
    return false;
  }

  bool found_fallback = false;
  PassthroughStreamMatch fallback_match{};

  for (UInt32 s = 0; s < static_cast<UInt32>(stream_count); ++s) {
    AudioObjectPropertyAddress fmts_addr = {
        kAudioStreamPropertyAvailablePhysicalFormats,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain,
    };
    UInt32 fmts_size = 0;
    if (AudioObjectGetPropertyDataSize(streams[s], &fmts_addr, 0, nullptr,
                                       &fmts_size) != noErr ||
        fmts_size < sizeof(AudioStreamRangedDescription)) {
      continue;
    }
    const size_t fmt_count = fmts_size / sizeof(AudioStreamRangedDescription);
    std::vector<AudioStreamRangedDescription> descs(fmt_count);
    if (AudioObjectGetPropertyData(streams[s], &fmts_addr, 0, nullptr,
                                   &fmts_size, descs.data()) != noErr) {
      continue;
    }

    for (const auto& desc : descs) {
      if (!RangeSupports48kHz(desc)) {
        continue;
      }
      const AudioStreamBasicDescription& fmt = desc.mFormat;

      // Priority 1: Explicit IEC 60958 / AC-3 bitstream format advertised by
      // macOS HDMI / DisplayPort / optical S/PDIF HAL streams.
      if (IsCompressedAc3FormatId(fmt.mFormatID)) {
        if (out_match) {
          out_match->stream_id = streams[s];
          out_match->stream_index = s;
          out_match->format = fmt;
          out_match->format.mSampleRate = 48000.0;
          out_match->is_compressed_ac3_format = true;
        }
        return true;
      }

      // Priority 2: Non-mixable 16-bit integer 2ch 48 kHz PCM on a digital
      // transport (used by USB-to-TOSLINK adapters carrying IEC 61937).
      if (!found_fallback && allow_nonmixable_pcm &&
          fmt.mFormatID == kAudioFormatLinearPCM &&
          (fmt.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0 &&
          (fmt.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 &&
          fmt.mBitsPerChannel == 16 && fmt.mChannelsPerFrame == 2) {
        found_fallback = true;
        fallback_match.stream_id = streams[s];
        fallback_match.stream_index = s;
        fallback_match.format = fmt;
        fallback_match.format.mSampleRate = 48000.0;
        fallback_match.is_compressed_ac3_format = false;
      }
    }
  }

  if (found_fallback) {
    if (out_match) {
      *out_match = fallback_match;
    }
    return true;
  }
  return false;
}

uint32_t GetDeviceOutputChannelCount(AudioDeviceID device_id) {
  if (device_id == kAudioObjectUnknown) {
    return 0;
  }
  AudioObjectPropertyAddress addr = {
      kAudioDevicePropertyStreamConfiguration,
      kAudioObjectPropertyScopeOutput,
      kAudioObjectPropertyElementMain,
  };
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(device_id, &addr, 0, nullptr, &size) !=
          noErr ||
      size < sizeof(AudioBufferList)) {
    return 0;
  }
  std::vector<uint8_t> storage(size);
  auto* buf_list = reinterpret_cast<AudioBufferList*>(storage.data());
  if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size,
                                 buf_list) != noErr) {
    return 0;
  }
  uint32_t total = 0;
  for (UInt32 i = 0; i < buf_list->mNumberBuffers; ++i) {
    total += buf_list->mBuffers[i].mNumberChannels;
  }
  return total;
}

double GetDeviceNominalSampleRate(AudioDeviceID device_id) {
  if (device_id == kAudioObjectUnknown) {
    return 48000.0;
  }
  AudioObjectPropertyAddress addr = {
      kAudioDevicePropertyNominalSampleRate,
      kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain,
  };
  Float64 rate = 48000.0;
  UInt32 size = sizeof(rate);
  if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size, &rate) !=
          noErr ||
      rate <= 0.0) {
    return 48000.0;
  }
  return rate;
}

// The workgroup of the device's own thread, for the threads that make the
// sound (audio_workgroup_mac.h). The same for an AUHAL and an IOProc.
void PublishDeviceWorkgroup(const void* owner, AudioDeviceID device_id) {
  AudioObjectPropertyAddress addr = {
      kAudioDevicePropertyIOThreadOSWorkgroup,
      kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain,
  };
  os_workgroup_t workgroup = nullptr;
  UInt32 size = sizeof(workgroup);
  const OSStatus err = AudioObjectGetPropertyData(device_id, &addr, 0, nullptr,
                                                  &size, &workgroup);
  if (err != noErr || !workgroup) {
    XELOGW("CoreAudioDriver: device {} has no workgroup ({})",
           uint32_t(device_id), int32_t(err));
    WithdrawAudioWorkgroup(owner);
    return;
  }
  PublishAudioWorkgroup(owner, workgroup);
}

AudioDeviceID GetSystemDefaultOutputDevice() {
  AudioObjectPropertyAddress addr = {
      kAudioHardwarePropertyDefaultOutputDevice,
      kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain,
  };
  AudioDeviceID device_id = kAudioObjectUnknown;
  UInt32 size = sizeof(device_id);
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr,
                                 &size, &device_id) != noErr) {
    return kAudioObjectUnknown;
  }
  return device_id;
}

bool HasSurroundLabels(const std::vector<uint32_t>& labels) {
  bool has_left = false;
  bool has_right = false;
  bool has_center = false;
  bool has_left_surround = false;
  bool has_right_surround = false;
  for (uint32_t label : labels) {
    switch (label) {
      case kAudioChannelLabel_Left:
        has_left = true;
        break;
      case kAudioChannelLabel_Right:
        has_right = true;
        break;
      case kAudioChannelLabel_Center:
        has_center = true;
        break;
      case kAudioChannelLabel_LeftSurround:
      case kAudioChannelLabel_LeftSurroundDirect:
      case kAudioChannelLabel_RearSurroundLeft:
        has_left_surround = true;
        break;
      case kAudioChannelLabel_RightSurround:
      case kAudioChannelLabel_RightSurroundDirect:
      case kAudioChannelLabel_RearSurroundRight:
        has_right_surround = true;
        break;
      default:
        break;
    }
  }
  return has_left && has_right &&
         (has_center || (has_left_surround && has_right_surround));
}

void ExtractLabelsFromLayout(const AudioChannelLayout* layout,
                             std::vector<uint32_t>* out_labels) {
  if (!layout || !out_labels) {
    return;
  }
  out_labels->clear();
  if (layout->mChannelLayoutTag ==
      kAudioChannelLayoutTag_UseChannelDescriptions) {
    out_labels->reserve(layout->mNumberChannelDescriptions);
    for (UInt32 i = 0; i < layout->mNumberChannelDescriptions; ++i) {
      out_labels->push_back(layout->mChannelDescriptions[i].mChannelLabel);
    }
    return;
  }

  AudioFormatPropertyID prop_id = 0;
  const void* spec_ptr = nullptr;
  UInt32 spec_size = 0;
  AudioChannelLayoutTag tag = layout->mChannelLayoutTag;
  AudioChannelBitmap bitmap = layout->mChannelBitmap;
  if (tag == kAudioChannelLayoutTag_UseChannelBitmap) {
    prop_id = kAudioFormatProperty_ChannelLayoutForBitmap;
    spec_ptr = &bitmap;
    spec_size = sizeof(bitmap);
  } else {
    prop_id = kAudioFormatProperty_ChannelLayoutForTag;
    spec_ptr = &tag;
    spec_size = sizeof(tag);
  }

  UInt32 expanded_size = 0;
  if (AudioFormatGetPropertyInfo(prop_id, spec_size, spec_ptr,
                                 &expanded_size) != noErr ||
      expanded_size < sizeof(AudioChannelLayout)) {
    return;
  }
  std::vector<uint8_t> expanded_buf(expanded_size);
  auto* expanded = reinterpret_cast<AudioChannelLayout*>(expanded_buf.data());
  if (AudioFormatGetProperty(prop_id, spec_size, spec_ptr, &expanded_size,
                             expanded) != noErr) {
    return;
  }
  if (expanded->mChannelLayoutTag ==
      kAudioChannelLayoutTag_UseChannelDescriptions) {
    out_labels->reserve(expanded->mNumberChannelDescriptions);
    for (UInt32 i = 0; i < expanded->mNumberChannelDescriptions; ++i) {
      out_labels->push_back(expanded->mChannelDescriptions[i].mChannelLabel);
    }
  }
}

std::string DescribeChannelLayout(const AudioChannelLayout* layout,
                                  UInt32 layout_size) {
  if (!layout || layout_size < sizeof(AudioChannelLayout)) {
    return {};
  }
  CFStringRef cf_desc = nullptr;
  UInt32 size = sizeof(cf_desc);
  if (AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutName,
                             layout_size, layout, &size, &cf_desc) == noErr &&
      cf_desc) {
    std::string desc = CFStringToStdString(cf_desc);
    CFRelease(cf_desc);
    return desc;
  }
  return {};
}

DeviceChannelLayoutInfo QueryDeviceChannelLayout(AudioDeviceID device_id) {
  DeviceChannelLayoutInfo info;
  info.output_channels = GetDeviceOutputChannelCount(device_id);
  if (info.output_channels == 0) {
    return info;
  }
  info.supports_ac3_passthrough =
      FindPassthroughStreamFormat(device_id, nullptr);

  // Preferred stereo pair (1-based channel numbers).
  {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyPreferredChannelsForStereo,
        kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain,
    };
    UInt32 stereo[2] = {1, 2};
    UInt32 size = sizeof(stereo);
    if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size,
                                   stereo) == noErr &&
        size == sizeof(stereo) && stereo[0] >= 1 &&
        stereo[0] <= info.output_channels && stereo[1] >= 1 &&
        stereo[1] <= info.output_channels) {
      info.stereo_channels[0] = stereo[0];
      info.stereo_channels[1] = stereo[1];
    }
  }

  // Preferred speaker layout configured in Audio MIDI Setup / HDMI EDID.
  {
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyPreferredChannelLayout,
        kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain,
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device_id, &addr, 0, nullptr, &size) ==
            noErr &&
        size >= sizeof(AudioChannelLayout)) {
      std::vector<uint8_t> storage(size);
      auto* layout = reinterpret_cast<AudioChannelLayout*>(storage.data());
      if (AudioObjectGetPropertyData(device_id, &addr, 0, nullptr, &size,
                                     layout) == noErr) {
        info.layout_description = DescribeChannelLayout(layout, size);
        ExtractLabelsFromLayout(layout, &info.channel_labels);
        if (layout->mChannelLayoutTag ==
                kAudioChannelLayoutTag_UseChannelDescriptions ||
            layout->mChannelLayoutTag ==
                kAudioChannelLayoutTag_UseChannelBitmap) {
          info.has_surround_layout =
              info.output_channels >= 6 &&
              HasSurroundLabels(info.channel_labels);
        } else {
          info.has_surround_layout =
              info.output_channels >= 6 &&
              (IsSurroundLayoutTag(layout->mChannelLayoutTag) ||
               HasSurroundLabels(info.channel_labels));
        }
      }
    }
  }

  if (info.layout_description.empty()) {
    info.layout_description =
        info.has_surround_layout
            ? "Surround"
            : (info.output_channels == 1 ? "Mono" : "Stereo");
  }
  return info;
}

AudioDeviceID ResolveTargetDevice(const std::string& selector,
                                  std::string* out_name,
                                  bool* out_follow_default) {
  const std::string lower = ToLowerAscii(selector);
  const bool want_default = lower.empty() || lower == "default";
  if (out_follow_default) {
    *out_follow_default = want_default;
  }

  const auto devices = EnumerateCoreAudioOutputDevices();
  if (!want_default) {
    const CoreAudioOutputDeviceInfo* ci_match = nullptr;
    for (const auto& dev : devices) {
      if (dev.name == selector) {
        if (out_name) {
          *out_name = dev.name;
        }
        return static_cast<AudioDeviceID>(dev.id);
      }
      if (!ci_match && ToLowerAscii(dev.name) == lower) {
        ci_match = &dev;
      }
    }
    if (ci_match) {
      if (out_name) {
        *out_name = ci_match->name;
      }
      return static_cast<AudioDeviceID>(ci_match->id);
    }
    XELOGW(
        "CoreAudioDriver: preferred output device '{}' not found; falling back "
        "to system default",
        selector);
  }

  const AudioDeviceID def_id = GetSystemDefaultOutputDevice();
  if (def_id != kAudioObjectUnknown && IsDeviceAlive(def_id) &&
      GetDeviceOutputChannelCount(def_id) > 0) {
    if (out_name) {
      *out_name = GetDeviceName(def_id);
      if (out_name->empty()) {
        *out_name = "System default";
      }
    }
    return def_id;
  }

  if (!devices.empty()) {
    if (out_name) {
      *out_name = devices.front().name;
    }
    return static_cast<AudioDeviceID>(devices.front().id);
  }

  if (out_name) {
    *out_name = "None";
  }
  return kAudioObjectUnknown;
}

void RequestLowLatencyBufferSize(AudioDeviceID device_id, double hw_rate,
                                 uint32_t guest_rate,
                                 uint32_t guest_channel_samples) {
  if (device_id == kAudioObjectUnknown || hw_rate <= 0.0 || guest_rate == 0) {
    return;
  }
  const double scaled =
      std::round((hw_rate / double(guest_rate)) * double(guest_channel_samples));
  UInt32 desired = static_cast<UInt32>(std::clamp(scaled, 64.0, 2048.0));

  AudioObjectPropertyAddress range_addr = {
      kAudioDevicePropertyBufferFrameSizeRange,
      kAudioObjectPropertyScopeOutput,
      kAudioObjectPropertyElementMain,
  };
  AudioValueRange range = {};
  UInt32 range_size = sizeof(range);
  if (AudioObjectGetPropertyData(device_id, &range_addr, 0, nullptr,
                                 &range_size, &range) == noErr &&
      range.mMinimum > 0.0 && range.mMaximum >= range.mMinimum) {
    desired = static_cast<UInt32>(
        std::clamp(double(desired), range.mMinimum, range.mMaximum));
  }

  AudioObjectPropertyAddress size_addr = {
      kAudioDevicePropertyBufferFrameSize,
      kAudioObjectPropertyScopeOutput,
      kAudioObjectPropertyElementMain,
  };
  UInt32 current = 0;
  UInt32 prop_size = sizeof(current);
  if (AudioObjectGetPropertyData(device_id, &size_addr, 0, nullptr, &prop_size,
                                 &current) == noErr &&
      current <= desired) {
    return;
  }
  AudioObjectSetPropertyData(device_id, &size_addr, 0, nullptr, sizeof(desired),
                             &desired);
}

bool SetStreamPhysicalFormatAndWait(AudioStreamID stream_id,
                                    const AudioStreamBasicDescription& target) {
  AudioObjectPropertyAddress addr = {
      kAudioStreamPropertyPhysicalFormat,
      kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain,
  };
  OSStatus err = AudioObjectSetPropertyData(stream_id, &addr, 0, nullptr,
                                            sizeof(target), &target);
  if (err != noErr) {
    return false;
  }
  for (int i = 0; i < 15; ++i) {
    AudioStreamBasicDescription actual = {};
    UInt32 size = sizeof(actual);
    if (AudioObjectGetPropertyData(stream_id, &addr, 0, nullptr, &size,
                                   &actual) == noErr &&
        actual.mFormatID == target.mFormatID &&
        std::abs(actual.mSampleRate - target.mSampleRate) < 1.0) {
      return true;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }
  return true;
}

}  // namespace

SurroundMode ParseSurroundMode(std::string_view value) {
  const std::string lower = ToLowerAscii(value);
  if (lower == "stereo" || lower == "2.0") {
    return SurroundMode::kStereo;
  }
  if (lower == "pcm51" || lower == "5.1" || lower == "lpcm") {
    return SurroundMode::kPcm51;
  }
  if (lower == "ac3" || lower == "passthrough" || lower == "spdif" ||
      lower == "dolby") {
    return SurroundMode::kAc3;
  }
  return SurroundMode::kAuto;
}

CustomChannelMap ParseCustomChannelMap(std::string_view value) {
  CustomChannelMap result;
  // Trim whitespace.
  while (!value.empty() &&
         (value.front() == ' ' || value.front() == '\t')) {
    value.remove_prefix(1);
  }
  while (!value.empty() &&
         (value.back() == ' ' || value.back() == '\t')) {
    value.remove_suffix(1);
  }
  const std::string lower = ToLowerAscii(value);
  if (lower.empty() || lower == "auto" || lower == "default" ||
      lower == "off") {
    return result;
  }

  std::array<uint32_t, 6> parsed = {};
  size_t idx = 0;
  size_t pos = 0;
  while (pos <= value.size() && idx < 6) {
    size_t comma = value.find(',', pos);
    std::string_view token = (comma == std::string_view::npos)
                                 ? value.substr(pos)
                                 : value.substr(pos, comma - pos);
    while (!token.empty() && (token.front() == ' ' || token.front() == '\t')) {
      token.remove_prefix(1);
    }
    while (!token.empty() && (token.back() == ' ' || token.back() == '\t')) {
      token.remove_suffix(1);
    }
    if (token.empty()) {
      return CustomChannelMap{};
    }
    uint32_t ch = 0;
    for (char c : token) {
      if (c < '0' || c > '9') {
        return CustomChannelMap{};
      }
      ch = ch * 10 + static_cast<uint32_t>(c - '0');
      if (ch > 256) {
        return CustomChannelMap{};
      }
    }
    parsed[idx++] = ch;
    if (comma == std::string_view::npos) {
      pos = value.size() + 1;
    } else {
      pos = comma + 1;
    }
  }
  if (idx != 6 || pos <= value.size()) {
    return CustomChannelMap{};
  }
  result.enabled = true;
  result.hw_channels = parsed;
  return result;
}

std::vector<int32_t> BuildCustomChannelMap(const CustomChannelMap& custom,
                                           uint32_t hw_output_channels) {
  if (!custom.enabled || hw_output_channels == 0) {
    return {};
  }
  std::vector<int32_t> map(hw_output_channels, -1);
  for (uint32_t src = 0; src < 6; ++src) {
    const uint32_t hw_1based = custom.hw_channels[src];
    if (hw_1based >= 1 && hw_1based <= hw_output_channels) {
      map[hw_1based - 1] = static_cast<int32_t>(src);
    }
  }
  return map;
}

bool IsSurroundLayoutTag(uint32_t layout_tag) {
  if (layout_tag == kAudioChannelLayoutTag_UseChannelDescriptions ||
      layout_tag == kAudioChannelLayoutTag_UseChannelBitmap ||
      layout_tag == kAudioChannelLayoutTag_Unknown) {
    return false;
  }
  const uint32_t upper = layout_tag & 0xFFFF0000U;
  if (upper == kAudioChannelLayoutTag_DiscreteInOrder ||
      upper == kAudioChannelLayoutTag_Unknown) {
    return false;
  }
  const uint32_t channels =
      AudioChannelLayoutTag_GetNumberOfChannels(layout_tag);
  return channels >= 6;
}

ActiveOutputMode ResolveOutputMode(uint32_t guest_channels,
                                   bool need_format_conversion,
                                   SurroundMode mode,
                                   const DeviceChannelLayoutInfo& layout,
                                   const CustomChannelMap& custom_map) {
  if (guest_channels <= 2 || !need_format_conversion) {
    return ActiveOutputMode::kStereoPcm;
  }
  switch (mode) {
    case SurroundMode::kStereo:
      return ActiveOutputMode::kStereoPcm;
    case SurroundMode::kAc3:
      if (layout.supports_ac3_passthrough) {
        return ActiveOutputMode::kAc3SpdifPassthrough;
      }
      if (custom_map.enabled && layout.output_channels >= 2) {
        return ActiveOutputMode::kSurround51Pcm;
      }
      if (layout.output_channels >= 6 && layout.has_surround_layout) {
        return ActiveOutputMode::kSurround51Pcm;
      }
      return ActiveOutputMode::kStereoPcm;
    case SurroundMode::kPcm51:
      if (layout.output_channels >= 6 ||
          (custom_map.enabled && layout.output_channels >= 2)) {
        return ActiveOutputMode::kSurround51Pcm;
      }
      return ActiveOutputMode::kStereoPcm;
    case SurroundMode::kAuto:
    default:
      if (custom_map.enabled && layout.output_channels >= 2) {
        return ActiveOutputMode::kSurround51Pcm;
      }
      if (layout.output_channels >= 6 && layout.has_surround_layout) {
        return ActiveOutputMode::kSurround51Pcm;
      }
      return ActiveOutputMode::kStereoPcm;
  }
}

uint32_t DetermineOutputChannels(uint32_t guest_channels,
                                 const DeviceChannelLayoutInfo& layout) {
  const ActiveOutputMode mode = ResolveOutputMode(
      guest_channels, guest_channels == 6, SurroundMode::kAuto, layout);
  return (mode == ActiveOutputMode::kSurround51Pcm) ? 6 : 2;
}

std::vector<int32_t> BuildChannelMap(uint32_t output_channels,
                                     const DeviceChannelLayoutInfo& layout) {
  if (layout.output_channels == 0) {
    return {};
  }

  if (output_channels == 2) {
    const uint32_t left_idx =
        (layout.stereo_channels[0] >= 1 &&
         layout.stereo_channels[0] <= layout.output_channels)
            ? layout.stereo_channels[0] - 1
            : 0;
    const uint32_t right_idx =
        (layout.stereo_channels[1] >= 1 &&
         layout.stereo_channels[1] <= layout.output_channels)
            ? layout.stereo_channels[1] - 1
            : (layout.output_channels > 1 ? 1 : 0);

    if (layout.output_channels == 2 && left_idx == 0 && right_idx == 1) {
      return {};
    }
    if (layout.output_channels == 1) {
      return {};
    }
    std::vector<int32_t> map(layout.output_channels, -1);
    map[left_idx] = 0;
    if (right_idx != left_idx) {
      map[right_idx] = 1;
    }
    return map;
  }

  if (output_channels == 6) {
    if (layout.channel_labels.empty()) {
      if (layout.output_channels == 6) {
        return {};
      }
      std::vector<int32_t> map(layout.output_channels, -1);
      const size_t n = std::min<size_t>(6, layout.output_channels);
      for (size_t i = 0; i < n; ++i) {
        map[i] = static_cast<int32_t>(i);
      }
      return map;
    }

    // Xbox 360 5.1 channel order: 0=L, 1=R, 2=C, 3=LFE, 4=Ls, 5=Rs.
    std::vector<int32_t> map(layout.output_channels, -1);
    bool assigned[6] = {};
    const size_t label_count =
        std::min<size_t>(layout.channel_labels.size(), layout.output_channels);

    for (size_t i = 0; i < label_count; ++i) {
      int32_t src = -1;
      switch (layout.channel_labels[i]) {
        case kAudioChannelLabel_Left:
          src = 0;
          break;
        case kAudioChannelLabel_Right:
          src = 1;
          break;
        case kAudioChannelLabel_Center:
          src = 2;
          break;
        case kAudioChannelLabel_LFEScreen:
          src = 3;
          break;
        case kAudioChannelLabel_LeftSurround:
        case kAudioChannelLabel_LeftSurroundDirect:
          src = 4;
          break;
        case kAudioChannelLabel_RightSurround:
        case kAudioChannelLabel_RightSurroundDirect:
          src = 5;
          break;
        default:
          break;
      }
      if (src >= 0 && !assigned[src]) {
        map[i] = src;
        assigned[src] = true;
      }
    }

    for (size_t i = 0; i < label_count; ++i) {
      if (map[i] != -1) {
        continue;
      }
      if (!assigned[4] &&
          layout.channel_labels[i] == kAudioChannelLabel_RearSurroundLeft) {
        map[i] = 4;
        assigned[4] = true;
      } else if (!assigned[5] &&
                 layout.channel_labels[i] ==
                     kAudioChannelLabel_RearSurroundRight) {
        map[i] = 5;
        assigned[5] = true;
      }
    }

    if (!assigned[0] || !assigned[1]) {
      return {};
    }

    bool is_identity = (map.size() == 6);
    if (is_identity) {
      for (size_t i = 0; i < 6; ++i) {
        if (map[i] != static_cast<int32_t>(i)) {
          is_identity = false;
          break;
        }
      }
    }
    return is_identity ? std::vector<int32_t>{} : map;
  }

  return {};
}

std::vector<CoreAudioOutputDeviceInfo> EnumerateCoreAudioOutputDevices() {
  std::vector<CoreAudioOutputDeviceInfo> result;

  AudioObjectPropertyAddress addr = {
      kAudioHardwarePropertyDevices,
      kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain,
  };
  UInt32 data_size = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0,
                                     nullptr, &data_size) != noErr ||
      data_size < sizeof(AudioDeviceID)) {
    return result;
  }

  const size_t count = data_size / sizeof(AudioDeviceID);
  std::vector<AudioDeviceID> ids(count);
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr,
                                 &data_size, ids.data()) != noErr) {
    return result;
  }

  const AudioDeviceID default_id = GetSystemDefaultOutputDevice();
  result.reserve(count);
  bool matched_default = false;
  for (AudioDeviceID id : ids) {
    if (!IsDeviceAlive(id)) {
      continue;
    }
    const DeviceChannelLayoutInfo layout = QueryDeviceChannelLayout(id);
    if (layout.output_channels == 0) {
      continue;
    }
    std::string name = GetDeviceName(id);
    if (name.empty()) {
      continue;
    }
    CoreAudioOutputDeviceInfo info;
    info.id = static_cast<uint32_t>(id);
    info.name = std::move(name);
    info.channels = layout.output_channels;
    info.nominal_sample_rate = GetDeviceNominalSampleRate(id);
    info.is_default = (id == default_id);
    info.is_surround = layout.has_surround_layout;
    info.supports_ac3_passthrough = layout.supports_ac3_passthrough;
    info.channel_names = GetDeviceOutputChannelNames(id, layout.output_channels);
    if (info.is_default) {
      matched_default = true;
    }
    result.push_back(std::move(info));
  }

  if (!matched_default && !result.empty()) {
    result.front().is_default = true;
  }
  return result;
}

bool FrameRingBuffer::Push(const float* samples, size_t float_count) {
  assert_true(float_count <= AudioDriver::kFrameSamplesMax);
  const uint32_t write = write_index_.load(std::memory_order_relaxed);
  const uint32_t read = read_index_.load(std::memory_order_acquire);
  if (write - read >= kCapacity) {
    return false;
  }
  std::memcpy(slots_[write & kMask].data(), samples,
              float_count * sizeof(float));
  write_index_.store(write + 1, std::memory_order_release);
  return true;
}

bool FrameRingBuffer::Pop(float* dst, size_t float_count) {
  assert_true(float_count <= AudioDriver::kFrameSamplesMax);
  const uint32_t read = read_index_.load(std::memory_order_relaxed);
  const uint32_t write = write_index_.load(std::memory_order_acquire);
  if (read == write) {
    return false;
  }
  std::memcpy(dst, slots_[read & kMask].data(), float_count * sizeof(float));
  read_index_.store(read + 1, std::memory_order_release);
  return true;
}

size_t FrameRingBuffer::Size() const {
  const uint32_t write = write_index_.load(std::memory_order_acquire);
  const uint32_t read = read_index_.load(std::memory_order_acquire);
  return static_cast<size_t>(write - read);
}

void FrameRingBuffer::Clear() {
  const uint32_t write = write_index_.load(std::memory_order_acquire);
  read_index_.store(write, std::memory_order_release);
}

bool SpdifBurstRingBuffer::Push(const Burst& burst) {
  const uint32_t write = write_index_.load(std::memory_order_relaxed);
  const uint32_t read = read_index_.load(std::memory_order_acquire);
  if (write - read >= kCapacity) {
    return false;
  }
  slots_[write & kMask] = burst;
  write_index_.store(write + 1, std::memory_order_release);
  return true;
}

bool SpdifBurstRingBuffer::Pop(Burst* dst) {
  const uint32_t read = read_index_.load(std::memory_order_relaxed);
  const uint32_t write = write_index_.load(std::memory_order_acquire);
  if (read == write) {
    return false;
  }
  *dst = slots_[read & kMask];
  read_index_.store(read + 1, std::memory_order_release);
  return true;
}

size_t SpdifBurstRingBuffer::Size() const {
  const uint32_t write = write_index_.load(std::memory_order_acquire);
  const uint32_t read = read_index_.load(std::memory_order_acquire);
  return static_cast<size_t>(write - read);
}

void SpdifBurstRingBuffer::Clear() {
  const uint32_t write = write_index_.load(std::memory_order_acquire);
  read_index_.store(write, std::memory_order_release);
}

CoreAudioDriver::CoreAudioDriver(xe::threading::Semaphore* semaphore,
                                 uint32_t frequency, uint32_t channels,
                                 bool need_format_conversion)
    : semaphore_(semaphore),
      frame_frequency_(frequency),
      frame_channels_(channels),
      need_format_conversion_(need_format_conversion) {
  switch (frame_channels_) {
    case 6:
      channel_samples_ = 256;
      break;
    case 2:
      channel_samples_ = 768;
      break;
    default:
      assert_unhandled_case(frame_channels_);
      channel_samples_ = 256;
      break;
  }
  frame_sample_count_ = frame_channels_ * channel_samples_;
  assert_true(frame_sample_count_ <= kFrameSamplesMax);
  assert_true(!need_format_conversion_ || frame_channels_ == 6);
  current_frame_pos_ = channel_samples_;
  producer_dialogue_enhancer_.Configure(frame_frequency_);
  rt_dialogue_enhancer_.Configure(frame_frequency_);
}

CoreAudioDriver::~CoreAudioDriver() { Shutdown(); }

bool CoreAudioDriver::Initialize() {
  if (initialized_.load(std::memory_order_acquire)) {
    return true;
  }
  shutting_down_.store(false, std::memory_order_release);
  paused_.store(false, std::memory_order_release);
  stats_enabled_ = std::getenv("XE_APU_STATS") != nullptr;
  RefreshDialogueEnhance();

  reconfig_queue_ = dispatch_queue_create("com.macxenos.coreaudio.reconfig",
                                          DISPATCH_QUEUE_SERIAL);
  if (!reconfig_queue_) {
    XELOGE("CoreAudioDriver: failed to create dispatch queue");
    return false;
  }

  std::string device_name;
  bool follow_default = true;
  const AudioDeviceID target_id = ResolveTargetDevice(
      cvars::audio_output_device, &device_name, &follow_default);
  if (target_id == kAudioObjectUnknown) {
    XELOGW("CoreAudioDriver: no output audio device available");
    dispatch_release(reconfig_queue_);
    reconfig_queue_ = nullptr;
    return false;
  }

  follow_default_device_ = follow_default;

  system_listener_block_ = Block_copy(
      ^(UInt32 /*num_addresses*/,
        const AudioObjectPropertyAddress* /*addresses*/) {
        if (shutting_down_.load(std::memory_order_acquire)) {
          return;
        }
        ReconfigureOnQueue(false);
      });
  device_listener_block_ = Block_copy(
      ^(UInt32 /*num_addresses*/,
        const AudioObjectPropertyAddress* /*addresses*/) {
        if (shutting_down_.load(std::memory_order_acquire)) {
          return;
        }
        ReconfigureOnQueue(false);
      });

  if (const char* dump_env = std::getenv("XE_APU_DUMP")) {
    static std::atomic<uint32_t> dump_count{0};
    const uint32_t dump_index = dump_count.fetch_add(1);
    const std::string dump_path =
        dump_index ? fmt::format("{}.{}", dump_env, dump_index) : dump_env;
    dump_file_ = std::fopen(dump_path.c_str(), "wb");
    dump_flags_file_ = std::fopen((dump_path + ".flags").c_str(), "wb");
  }

  __block bool opened = false;
  dispatch_sync(reconfig_queue_, ^{
    opened = OpenOutputOnQueue(target_id, device_name);
    if (!opened && target_id != GetSystemDefaultOutputDevice()) {
      const AudioDeviceID fallback_id = GetSystemDefaultOutputDevice();
      if (fallback_id != kAudioObjectUnknown && IsDeviceAlive(fallback_id) &&
          GetDeviceOutputChannelCount(fallback_id) > 0) {
        std::string fallback_name = GetDeviceName(fallback_id);
        if (fallback_name.empty()) {
          fallback_name = "System default";
        }
        opened = OpenOutputOnQueue(fallback_id, fallback_name);
      }
    }
  });

  if (!opened) {
    if (dump_file_) {
      std::fclose(dump_file_);
      dump_file_ = nullptr;
    }
    if (dump_flags_file_) {
      std::fclose(dump_flags_file_);
      dump_flags_file_ = nullptr;
    }
    if (system_listener_block_) {
      Block_release(system_listener_block_);
      system_listener_block_ = nullptr;
    }
    if (device_listener_block_) {
      Block_release(device_listener_block_);
      device_listener_block_ = nullptr;
    }
    dispatch_release(reconfig_queue_);
    reconfig_queue_ = nullptr;
    return false;
  }

  if (dump_file_) {
    XELOGI("ApuDump: {} Hz x {} channels float32 (CoreAudio)",
           frame_frequency_, output_channels_.load(std::memory_order_acquire));
  }

  InstallSystemListeners();
  initialized_.store(true, std::memory_order_release);
  return true;
}

void CoreAudioDriver::Shutdown() {
  if (!initialized_.exchange(false, std::memory_order_acq_rel)) {
    return;
  }
  shutting_down_.store(true, std::memory_order_release);

  RemoveSystemListeners();

  const AudioDeviceID active_dev =
      current_device_id_.load(std::memory_order_acquire);
  if (device_listener_block_ && active_dev != kAudioObjectUnknown &&
      reconfig_queue_) {
    static constexpr AudioObjectPropertyAddress kDeviceProps[] = {
        {kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal,
         kAudioObjectPropertyElementMain},
        {kAudioDevicePropertyStreamConfiguration,
         kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain},
        {kAudioDevicePropertyPreferredChannelLayout,
         kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain},
        {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
         kAudioObjectPropertyElementMain},
    };
    for (const auto& prop : kDeviceProps) {
      AudioObjectRemovePropertyListenerBlock(active_dev, &prop, reconfig_queue_,
                                             device_listener_block_);
    }
  }

  if (reconfig_queue_) {
    dispatch_sync(reconfig_queue_, ^{
      RemoveDeviceListenersOnQueue();
      StopSilentFallbackOnQueue();
      ClosePassthroughStreamOnQueue(false);
      CloseAudioUnitOnQueue(false);
    });
  }

  {
    std::lock_guard<std::mutex> guard(producer_mutex_);
    ac3_encoder_.Shutdown();
    ring_.Clear();
    spdif_ring_.Clear();
    pending_guest_frames_.store(0, std::memory_order_release);
  }

  if (dump_file_) {
    std::fclose(dump_file_);
    dump_file_ = nullptr;
  }
  if (dump_flags_file_) {
    std::fclose(dump_flags_file_);
    dump_flags_file_ = nullptr;
  }
  if (system_listener_block_) {
    Block_release(system_listener_block_);
    system_listener_block_ = nullptr;
  }
  if (device_listener_block_) {
    Block_release(device_listener_block_);
    device_listener_block_ = nullptr;
  }
  if (reconfig_queue_) {
    dispatch_release(reconfig_queue_);
    reconfig_queue_ = nullptr;
  }
}

void CoreAudioDriver::SubmitFrame(float* frame) {
  if (!frame) {
    return;
  }
  std::lock_guard<std::mutex> guard(producer_mutex_);
  if (active_output_mode_.load(std::memory_order_acquire) ==
      ActiveOutputMode::kAc3SpdifPassthrough) {
    const bool muted = cvars::mute;
    const int volume = std::clamp(int(cvars::volume), 0, 100);
    const float gain =
        muted ? 0.0f
              : (float(volume * volume) / (100.0f * 100.0f)) *
                    volume_.load(std::memory_order_relaxed);
    const DialogueEnhanceLevel enhance_level =
        dialogue_enhance_level_.load(std::memory_order_acquire);
    if (ac3_encoder_.PushGuestFrameBE(frame, gain, muted, &encoder_burst_,
                                      &producer_dialogue_enhancer_,
                                      enhance_level)) {
      if (!spdif_ring_.Push(encoder_burst_)) {
        XELOGW("CoreAudioDriver: AC-3 S/PDIF burst ring overflow (capacity={})",
               SpdifBurstRingBuffer::kCapacity);
      }
    }
    pending_guest_frames_.fetch_add(1, std::memory_order_release);
    stats_submitted_.fetch_add(1, std::memory_order_relaxed);
    return;
  }

  if (!ring_.Push(frame, frame_sample_count_)) {
    XELOGW("CoreAudioDriver: frame ring buffer overflow (capacity={})",
           FrameRingBuffer::kCapacity);
    return;
  }
  stats_submitted_.fetch_add(1, std::memory_order_relaxed);
}

void CoreAudioDriver::Pause() {
  paused_.store(true, std::memory_order_release);
  if (!initialized_.load(std::memory_order_acquire) || !reconfig_queue_) {
    return;
  }
  dispatch_sync(reconfig_queue_, ^{
    if (audio_unit_) {
      AudioOutputUnitStop(audio_unit_);
    }
    if (passthrough_io_proc_id_ &&
        passthrough_device_id_ != kAudioObjectUnknown) {
      AudioDeviceStop(passthrough_device_id_, passthrough_io_proc_id_);
    }
  });
}

void CoreAudioDriver::Resume() {
  paused_.store(false, std::memory_order_release);
  if (!initialized_.load(std::memory_order_acquire) || !reconfig_queue_) {
    return;
  }
  dispatch_sync(reconfig_queue_, ^{
    if (audio_unit_) {
      AudioOutputUnitStart(audio_unit_);
    }
    if (passthrough_io_proc_id_ &&
        passthrough_device_id_ != kAudioObjectUnknown) {
      AudioDeviceStart(passthrough_device_id_, passthrough_io_proc_id_);
    }
  });
}

void CoreAudioDriver::RefreshDialogueEnhance() {
  dialogue_enhance_level_.store(
      ParseDialogueEnhanceLevel(cvars::audio_dialogue_enhance),
      std::memory_order_release);
}

void CoreAudioDriver::RefreshOutputDevice(bool force_reopen) {
  if (!initialized_.load(std::memory_order_acquire) ||
      shutting_down_.load(std::memory_order_acquire) || !reconfig_queue_) {
    return;
  }
  dispatch_async(reconfig_queue_, ^{
    if (shutting_down_.load(std::memory_order_acquire)) {
      return;
    }
    ReconfigureOnQueue(force_reopen);
  });
}

void CoreAudioDriver::InstallSystemListeners() {
  if (system_listeners_installed_ || !system_listener_block_ ||
      !reconfig_queue_) {
    return;
  }
  static constexpr AudioObjectPropertyAddress kSystemProps[] = {
      {kAudioHardwarePropertyDefaultOutputDevice,
       kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
      {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
       kAudioObjectPropertyElementMain},
  };
  for (const auto& prop : kSystemProps) {
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &prop,
                                        reconfig_queue_,
                                        system_listener_block_);
  }
  system_listeners_installed_ = true;
}

void CoreAudioDriver::RemoveSystemListeners() {
  if (!system_listeners_installed_ || !system_listener_block_ ||
      !reconfig_queue_) {
    return;
  }
  static constexpr AudioObjectPropertyAddress kSystemProps[] = {
      {kAudioHardwarePropertyDefaultOutputDevice,
       kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
      {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
       kAudioObjectPropertyElementMain},
  };
  for (const auto& prop : kSystemProps) {
    AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &prop,
                                           reconfig_queue_,
                                           system_listener_block_);
  }
  system_listeners_installed_ = false;
}

void CoreAudioDriver::InstallDeviceListenersOnQueue(AudioDeviceID device_id) {
  RemoveDeviceListenersOnQueue();
  if (device_id == kAudioObjectUnknown || !device_listener_block_ ||
      !reconfig_queue_) {
    return;
  }
  static constexpr AudioObjectPropertyAddress kDeviceProps[] = {
      {kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal,
       kAudioObjectPropertyElementMain},
      {kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput,
       kAudioObjectPropertyElementMain},
      {kAudioDevicePropertyPreferredChannelLayout,
       kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain},
      {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
       kAudioObjectPropertyElementMain},
  };
  for (const auto& prop : kDeviceProps) {
    AudioObjectAddPropertyListenerBlock(device_id, &prop, reconfig_queue_,
                                        device_listener_block_);
  }
  listened_device_id_ = device_id;
}

void CoreAudioDriver::RemoveDeviceListenersOnQueue() {
  if (listened_device_id_ == kAudioObjectUnknown || !device_listener_block_ ||
      !reconfig_queue_) {
    listened_device_id_ = kAudioObjectUnknown;
    return;
  }
  static constexpr AudioObjectPropertyAddress kDeviceProps[] = {
      {kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal,
       kAudioObjectPropertyElementMain},
      {kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput,
       kAudioObjectPropertyElementMain},
      {kAudioDevicePropertyPreferredChannelLayout,
       kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain},
      {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
       kAudioObjectPropertyElementMain},
  };
  for (const auto& prop : kDeviceProps) {
    AudioObjectRemovePropertyListenerBlock(listened_device_id_, &prop,
                                           reconfig_queue_,
                                           device_listener_block_);
  }
  listened_device_id_ = kAudioObjectUnknown;
}

bool CoreAudioDriver::OpenOutputOnQueue(AudioDeviceID device_id,
                                        const std::string& device_name) {
  const DeviceChannelLayoutInfo layout = QueryDeviceChannelLayout(device_id);
  if (layout.output_channels == 0) {
    XELOGE("CoreAudioDriver: device '{}' (id={}) has 0 output channels",
           device_name, uint32_t(device_id));
    return false;
  }

  const SurroundMode requested = ParseSurroundMode(cvars::audio_surround_mode);
  const CustomChannelMap custom_map =
      ParseCustomChannelMap(cvars::audio_channel_map);
  const ActiveOutputMode resolved = ResolveOutputMode(
      frame_channels_, need_format_conversion_, requested, layout, custom_map);

  if (requested == SurroundMode::kAc3 &&
      resolved != ActiveOutputMode::kAc3SpdifPassthrough) {
    XELOGW(
        "CoreAudioDriver: Dolby Digital 5.1 (AC-3) passthrough requested, but "
        "'{}' does not expose a compatible S/PDIF or HDMI bitstream format; "
        "falling back to {} PCM",
        device_name,
        resolved == ActiveOutputMode::kSurround51Pcm ? "5.1" : "stereo");
  } else if (requested == SurroundMode::kPcm51 &&
             resolved != ActiveOutputMode::kSurround51Pcm) {
    XELOGW(
        "CoreAudioDriver: 5.1 LPCM surround requested, but '{}' only exposes "
        "{} output channels; falling back to stereo PCM",
        device_name, layout.output_channels);
  }

  current_surround_mode_ = requested;
  current_channel_map_ = custom_map;

  if (resolved == ActiveOutputMode::kAc3SpdifPassthrough) {
    if (OpenPassthroughStreamOnQueue(device_id, device_name)) {
      return true;
    }
    XELOGW(
        "CoreAudioDriver: AC-3 passthrough setup failed on '{}'; falling back "
        "to PCM",
        device_name);
    const uint32_t fallback_ch =
        ((custom_map.enabled && layout.output_channels >= 2) ||
         (layout.output_channels >= 6 && layout.has_surround_layout))
            ? 6
            : 2;
    return OpenAudioUnitOnQueue(device_id, device_name, layout, fallback_ch,
                                custom_map);
  }

  const uint32_t out_ch =
      (resolved == ActiveOutputMode::kSurround51Pcm) ? 6 : 2;
  return OpenAudioUnitOnQueue(device_id, device_name, layout, out_ch,
                              custom_map);
}

bool CoreAudioDriver::OpenPassthroughStreamOnQueue(
    AudioDeviceID device_id, const std::string& device_name) {
  ClosePassthroughStreamOnQueue(true);
  CloseAudioUnitOnQueue(true);

  if (frame_frequency_ != Ac3SpdifEncoder::kSampleRate ||
      frame_channels_ != Ac3SpdifEncoder::kChannels ||
      !need_format_conversion_) {
    return false;
  }

  PassthroughStreamMatch match{};
  if (!FindPassthroughStreamFormat(device_id, &match)) {
    return false;
  }

  {
    std::lock_guard<std::mutex> guard(producer_mutex_);
    if (!ac3_encoder_.Initialize(Ac3SpdifEncoder::kDefaultBitrate)) {
      return false;
    }
    producer_dialogue_enhancer_.Reset();
    spdif_ring_.Clear();
    pending_guest_frames_.store(0, std::memory_order_release);
  }

  // Acquire exclusive Hog Mode so macOS does not mix system audio into the
  // compressed AC-3 bitstream.
  AudioObjectPropertyAddress hog_addr = {
      kAudioDevicePropertyHogMode,
      kAudioObjectPropertyScopeOutput,
      kAudioObjectPropertyElementMain,
  };
  pid_t hog_pid = -1;
  UInt32 hog_size = sizeof(hog_pid);
  if (AudioObjectGetPropertyData(device_id, &hog_addr, 0, nullptr, &hog_size,
                                 &hog_pid) == noErr) {
    const pid_t my_pid = getpid();
    if (hog_pid != -1 && hog_pid != my_pid) {
      XELOGW("CoreAudioDriver: '{}' is hogged by pid {}; cannot open AC-3 "
             "passthrough",
             device_name, int(hog_pid));
      std::lock_guard<std::mutex> guard(producer_mutex_);
      ac3_encoder_.Shutdown();
      return false;
    }
    if (hog_pid != my_pid) {
      hog_pid = my_pid;
      if (AudioObjectSetPropertyData(device_id, &hog_addr, 0, nullptr,
                                     sizeof(hog_pid), &hog_pid) == noErr) {
        owns_hog_mode_ = true;
      }
    }
  }

  // Save current physical format so we restore it cleanly on stop/shutdown.
  AudioObjectPropertyAddress phys_addr = {
      kAudioStreamPropertyPhysicalFormat,
      kAudioObjectPropertyScopeGlobal,
      kAudioObjectPropertyElementMain,
  };
  UInt32 fmt_size = sizeof(saved_physical_format_);
  saved_physical_format_valid_ =
      (AudioObjectGetPropertyData(match.stream_id, &phys_addr, 0, nullptr,
                                  &fmt_size, &saved_physical_format_) == noErr);

  if (!SetStreamPhysicalFormatAndWait(match.stream_id, match.format)) {
    XELOGW("CoreAudioDriver: failed to switch '{}' stream {} to AC-3 "
           "passthrough physical format",
           device_name, uint32_t(match.stream_id));
    if (owns_hog_mode_) {
      pid_t release_pid = -1;
      AudioObjectSetPropertyData(device_id, &hog_addr, 0, nullptr,
                                 sizeof(release_pid), &release_pid);
      owns_hog_mode_ = false;
    }
    saved_physical_format_valid_ = false;
    std::lock_guard<std::mutex> guard(producer_mutex_);
    ac3_encoder_.Shutdown();
    return false;
  }

  passthrough_device_id_ = device_id;
  passthrough_stream_id_ = match.stream_id;
  passthrough_stream_index_ = match.stream_index;
  active_burst_ = ac3_encoder_.silent_burst();
  active_burst_byte_pos_ = Ac3SpdifEncoder::kSpdifBurstBytes;
  passthrough_sample_accum_ = 0;

  {
    std::lock_guard<std::mutex> guard(producer_mutex_);
    active_output_mode_.store(ActiveOutputMode::kAc3SpdifPassthrough,
                              std::memory_order_release);
  }
  output_channels_.store(6, std::memory_order_release);
  current_device_id_.store(static_cast<uint32_t>(device_id),
                           std::memory_order_release);
  current_hw_sample_rate_ = 48000.0;
  current_hw_channels_ = GetDeviceOutputChannelCount(device_id);
  current_is_surround_ = true;
  current_device_name_ = device_name;
  using_silent_fallback_.store(false, std::memory_order_release);

  OSStatus err = AudioDeviceCreateIOProcID(
      device_id, &CoreAudioDriver::PassthroughIOProc, this,
      &passthrough_io_proc_id_);
  if (err != noErr || !passthrough_io_proc_id_) {
    XELOGE("CoreAudioDriver: AudioDeviceCreateIOProcID failed for '{}' ({})",
           device_name, int32_t(err));
    ClosePassthroughStreamOnQueue(false);
    return false;
  }

  InstallDeviceListenersOnQueue(device_id);

  if (!paused_.load(std::memory_order_acquire)) {
    err = AudioDeviceStart(device_id, passthrough_io_proc_id_);
    if (err != noErr) {
      XELOGE("CoreAudioDriver: AudioDeviceStart(passthrough) failed for '{}' "
             "({})",
             device_name, int32_t(err));
      RemoveDeviceListenersOnQueue();
      ClosePassthroughStreamOnQueue(false);
      return false;
    }
  }

  PublishDeviceWorkgroup(this, device_id);

  XELOGI(
      "CoreAudioDriver: opened '{}' (id={}, Dolby Digital 5.1 AC-3 640 kbps "
      "IEC 61937 passthrough, {} stream={})",
      device_name, uint32_t(device_id),
      match.is_compressed_ac3_format ? "native 60958-AC3" : "non-mixable PCM",
      uint32_t(match.stream_id));
  return true;
}

void CoreAudioDriver::ClosePassthroughStreamOnQueue(
    bool release_pending_permits) {
  if (passthrough_io_proc_id_ &&
      passthrough_device_id_ != kAudioObjectUnknown) {
    WithdrawAudioWorkgroup(this);
    AudioDeviceStop(passthrough_device_id_, passthrough_io_proc_id_);
    AudioDeviceDestroyIOProcID(passthrough_device_id_, passthrough_io_proc_id_);
    passthrough_io_proc_id_ = nullptr;
  }

  if (saved_physical_format_valid_ &&
      passthrough_stream_id_ != kAudioObjectUnknown) {
    SetStreamPhysicalFormatAndWait(passthrough_stream_id_,
                                   saved_physical_format_);
    saved_physical_format_valid_ = false;
  }

  if (owns_hog_mode_ && passthrough_device_id_ != kAudioObjectUnknown) {
    AudioObjectPropertyAddress hog_addr = {
        kAudioDevicePropertyHogMode,
        kAudioObjectPropertyScopeOutput,
        kAudioObjectPropertyElementMain,
    };
    pid_t release_pid = -1;
    AudioObjectSetPropertyData(passthrough_device_id_, &hog_addr, 0, nullptr,
                               sizeof(release_pid), &release_pid);
    owns_hog_mode_ = false;
  }

  passthrough_device_id_ = kAudioObjectUnknown;
  passthrough_stream_id_ = kAudioObjectUnknown;
  passthrough_stream_index_ = 0;

  uint32_t leftover = 0;
  {
    std::lock_guard<std::mutex> guard(producer_mutex_);
    if (active_output_mode_.load(std::memory_order_acquire) ==
        ActiveOutputMode::kAc3SpdifPassthrough) {
      active_output_mode_.store(ActiveOutputMode::kStereoPcm,
                                std::memory_order_release);
    }
    ac3_encoder_.Shutdown();
    spdif_ring_.Clear();
    leftover = pending_guest_frames_.exchange(0, std::memory_order_acq_rel);
  }
  if (release_pending_permits && leftover > 0 &&
      !shutting_down_.load(std::memory_order_acquire)) {
    semaphore_->Release(static_cast<int>(leftover), nullptr);
  }
}

bool CoreAudioDriver::OpenAudioUnitOnQueue(AudioDeviceID device_id,
                                           const std::string& device_name,
                                           const DeviceChannelLayoutInfo& layout,
                                           uint32_t out_channels,
                                           const CustomChannelMap& custom_map) {
  ClosePassthroughStreamOnQueue(true);
  CloseAudioUnitOnQueue(false);

  AudioComponentDescription desc = {};
  desc.componentType = kAudioUnitType_Output;
  desc.componentSubType = kAudioUnitSubType_HALOutput;
  desc.componentManufacturer = kAudioUnitManufacturer_Apple;
  AudioComponent comp = AudioComponentFindNext(nullptr, &desc);
  if (!comp) {
    XELOGE("CoreAudioDriver: AUHAL component not found");
    return false;
  }

  AudioUnit unit = nullptr;
  OSStatus err = AudioComponentInstanceNew(comp, &unit);
  if (err != noErr || !unit) {
    XELOGE("CoreAudioDriver: AudioComponentInstanceNew failed ({})",
           int32_t(err));
    return false;
  }

  auto fail = [&](const char* step, OSStatus status) {
    XELOGE("CoreAudioDriver: {} failed for '{}' (id={}, status={})", step,
           device_name, uint32_t(device_id), int32_t(status));
    AudioComponentInstanceDispose(unit);
    return false;
  };

  UInt32 enable_io = 1;
  err = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
                             kAudioUnitScope_Output, 0, &enable_io,
                             sizeof(enable_io));
  if (err != noErr) {
    return fail("EnableIO(output)", err);
  }
  UInt32 disable_io = 0;
  err = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
                             kAudioUnitScope_Input, 1, &disable_io,
                             sizeof(disable_io));
  if (err != noErr) {
    return fail("EnableIO(input=0)", err);
  }

  err = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                             kAudioUnitScope_Global, 0, &device_id,
                             sizeof(device_id));
  if (err != noErr) {
    return fail("SetCurrentDevice", err);
  }

  const double hw_rate = GetDeviceNominalSampleRate(device_id);
  RequestLowLatencyBufferSize(device_id, hw_rate, frame_frequency_,
                              channel_samples_);

  UInt32 max_frames = 4096;
  AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice,
                       kAudioUnitScope_Global, 0, &max_frames,
                       sizeof(max_frames));

  AudioStreamBasicDescription asbd = {};
  asbd.mSampleRate = static_cast<Float64>(frame_frequency_);
  asbd.mFormatID = kAudioFormatLinearPCM;
  asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
  asbd.mFramesPerPacket = 1;
  asbd.mChannelsPerFrame = out_channels;
  asbd.mBitsPerChannel = 32;
  asbd.mBytesPerFrame = sizeof(float) * out_channels;
  asbd.mBytesPerPacket = asbd.mBytesPerFrame;

  err = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Input, 0, &asbd, sizeof(asbd));
  if (err != noErr) {
    return fail("SetStreamFormat(Input)", err);
  }

  const bool use_custom_map = (out_channels == 6 && custom_map.enabled);
  AudioChannelLayout input_layout = {};
  if (use_custom_map) {
    // Discrete 6-channel input so AUHAL routes strictly via our explicit
    // ChannelMap without inserting an automatic speaker matrix.
    input_layout.mChannelLayoutTag =
        kAudioChannelLayoutTag_DiscreteInOrder | 6;
  } else {
    input_layout.mChannelLayoutTag = (out_channels == 6)
                                         ? kAudioChannelLayoutTag_MPEG_5_1_A
                                         : kAudioChannelLayoutTag_Stereo;
  }
  AudioUnitSetProperty(unit, kAudioUnitProperty_AudioChannelLayout,
                       kAudioUnitScope_Input, 0, &input_layout,
                       sizeof(input_layout));

  const std::vector<int32_t> channel_map =
      use_custom_map
          ? BuildCustomChannelMap(custom_map, layout.output_channels)
          : BuildChannelMap(out_channels, layout);
  if (!channel_map.empty()) {
    OSStatus map_err = AudioUnitSetProperty(
        unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 0,
        channel_map.data(),
        static_cast<UInt32>(channel_map.size() * sizeof(int32_t)));
    if (map_err != noErr) {
      XELOGW("CoreAudioDriver: SetChannelMap ({} entries) returned {}; "
             "relying on AUHAL layout conversion",
             channel_map.size(), int32_t(map_err));
    }
  }

  AURenderCallbackStruct cb = {};
  cb.inputProc = &CoreAudioDriver::RenderCallback;
  cb.inputProcRefCon = this;
  err = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0, &cb, sizeof(cb));
  if (err != noErr) {
    return fail("SetRenderCallback", err);
  }

  err = AudioUnitInitialize(unit);
  if (err != noErr) {
    return fail("AudioUnitInitialize", err);
  }

  audio_unit_ = unit;
  {
    std::lock_guard<std::mutex> guard(producer_mutex_);
    active_output_mode_.store(out_channels == 6
                                  ? ActiveOutputMode::kSurround51Pcm
                                  : ActiveOutputMode::kStereoPcm,
                              std::memory_order_release);
  }
  output_channels_.store(out_channels, std::memory_order_release);
  current_device_id_.store(static_cast<uint32_t>(device_id),
                           std::memory_order_release);
  current_hw_sample_rate_ = hw_rate;
  current_hw_channels_ = layout.output_channels;
  current_is_surround_ = layout.has_surround_layout;
  current_device_name_ = device_name;
  current_frame_pos_ = channel_samples_;
  rt_dialogue_enhancer_.Reset();
  using_silent_fallback_.store(false, std::memory_order_release);

  InstallDeviceListenersOnQueue(device_id);

  if (!paused_.load(std::memory_order_acquire)) {
    err = AudioOutputUnitStart(audio_unit_);
    if (err != noErr) {
      RemoveDeviceListenersOnQueue();
      AudioUnitUninitialize(audio_unit_);
      AudioComponentInstanceDispose(audio_unit_);
      audio_unit_ = nullptr;
      current_device_id_.store(kAudioObjectUnknown, std::memory_order_release);
      XELOGE("CoreAudioDriver: AudioOutputUnitStart failed for '{}' ({})",
             device_name, int32_t(err));
      return false;
    }
  }

  PublishDeviceWorkgroup(this, device_id);

  UInt32 hw_buf_frames = 0;
  UInt32 hw_buf_size = sizeof(hw_buf_frames);
  AudioObjectPropertyAddress buf_addr = {
      kAudioDevicePropertyBufferFrameSize,
      kAudioObjectPropertyScopeOutput,
      kAudioObjectPropertyElementMain,
  };
  AudioObjectGetPropertyData(device_id, &buf_addr, 0, nullptr, &hw_buf_size,
                             &hw_buf_frames);

  XELOGI(
      "CoreAudioDriver: opened '{}' (id={}, stream {} Hz x {}ch -> hw {:.0f} "
      "Hz x {}ch [{}]{}, {} frames/slice)",
      device_name, uint32_t(device_id), frame_frequency_, out_channels, hw_rate,
      layout.output_channels, layout.layout_description,
      use_custom_map ? fmt::format(", custom map={}", cvars::audio_channel_map)
                     : std::string(),
      hw_buf_frames);

  if (stats_enabled_) {
    XELOGI(
        "ApuStats device {}: stream {} Hz x {} channels ({} guest channels) "
        "into a {:.0f} Hz x {} channel device, {} sample frames/callback "
        "(needs {:.1f} guest frames/s)",
        uint32_t(device_id), frame_frequency_, out_channels, frame_channels_,
        hw_rate, layout.output_channels, hw_buf_frames,
        double(frame_frequency_) / double(channel_samples_));
  }

  return true;
}

void CoreAudioDriver::CloseAudioUnitOnQueue(bool release_queued_permits) {
  if (!audio_unit_) {
    return;
  }
  WithdrawAudioWorkgroup(this);
  AudioOutputUnitStop(audio_unit_);
  AudioUnitUninitialize(audio_unit_);
  AudioComponentInstanceDispose(audio_unit_);
  audio_unit_ = nullptr;

  if (release_queued_permits) {
    size_t leftover = 0;
    {
      std::lock_guard<std::mutex> guard(producer_mutex_);
      leftover = ring_.Size();
      ring_.Clear();
    }
    if (leftover > 0 && !shutting_down_.load(std::memory_order_acquire)) {
      semaphore_->Release(static_cast<int>(leftover), nullptr);
    }
  }
}

void CoreAudioDriver::StartSilentFallbackOnQueue() {
  if (silent_timer_) {
    return;
  }
  using_silent_fallback_.store(true, std::memory_order_release);
  current_device_id_.store(kAudioObjectUnknown, std::memory_order_release);
  XELOGW(
      "CoreAudioDriver: no output device available; pacing silently until a "
      "device reconnects");

  silent_timer_ = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                         reconfig_queue_);
  const uint64_t period_ns =
      (UINT64_C(1000000000) * channel_samples_) / frame_frequency_;
  dispatch_source_set_timer(silent_timer_, DISPATCH_TIME_NOW, period_ns,
                            period_ns / 10);
  dispatch_source_set_event_handler(silent_timer_, ^{
    if (shutting_down_.load(std::memory_order_acquire) ||
        paused_.load(std::memory_order_acquire)) {
      return;
    }
    if (ring_.Pop(popped_frame_.data(), frame_sample_count_)) {
      auto ret = semaphore_->Release(1, nullptr);
      assert_true(ret);
    }
  });
  dispatch_resume(silent_timer_);
}

void CoreAudioDriver::StopSilentFallbackOnQueue() {
  if (!silent_timer_) {
    return;
  }
  dispatch_source_cancel(silent_timer_);
  dispatch_release(silent_timer_);
  silent_timer_ = nullptr;
  using_silent_fallback_.store(false, std::memory_order_release);
}

void CoreAudioDriver::ReconfigureOnQueue(bool force_reopen) {
  if (shutting_down_.load(std::memory_order_acquire)) {
    return;
  }

  std::string target_name;
  bool follow_default = true;
  const AudioDeviceID target_id = ResolveTargetDevice(
      cvars::audio_output_device, &target_name, &follow_default);
  follow_default_device_ = follow_default;

  if (target_id == kAudioObjectUnknown) {
    RemoveDeviceListenersOnQueue();
    ClosePassthroughStreamOnQueue(true);
    CloseAudioUnitOnQueue(false);
    StartSilentFallbackOnQueue();
    return;
  }

  const DeviceChannelLayoutInfo layout = QueryDeviceChannelLayout(target_id);
  const double hw_rate = GetDeviceNominalSampleRate(target_id);
  const SurroundMode requested_mode =
      ParseSurroundMode(cvars::audio_surround_mode);
  const CustomChannelMap requested_map =
      ParseCustomChannelMap(cvars::audio_channel_map);
  const bool have_active_output =
      (audio_unit_ != nullptr) || (passthrough_io_proc_id_ != nullptr);
  const bool same_device =
      have_active_output &&
      (static_cast<AudioDeviceID>(
           current_device_id_.load(std::memory_order_acquire)) == target_id) &&
      IsDeviceAlive(target_id);
  const bool same_format =
      same_device && (requested_mode == current_surround_mode_) &&
      (requested_map == current_channel_map_) &&
      (layout.output_channels == current_hw_channels_) &&
      (layout.has_surround_layout == current_is_surround_) &&
      (std::abs(hw_rate - current_hw_sample_rate_) < 0.5);

  if (!force_reopen && same_format) {
    return;
  }

  XELOGI(
      "CoreAudioDriver: switching output '{}' (id={}, {:.0f} Hz x {}ch) -> "
      "'{}' (id={}, {:.0f} Hz x {}ch [{}], mode={})",
      current_device_name_,
      current_device_id_.load(std::memory_order_acquire),
      current_hw_sample_rate_, current_hw_channels_, target_name,
      uint32_t(target_id), hw_rate, layout.output_channels,
      layout.layout_description, cvars::audio_surround_mode);

  StopSilentFallbackOnQueue();
  if (!OpenOutputOnQueue(target_id, target_name)) {
    RemoveDeviceListenersOnQueue();
    StartSilentFallbackOnQueue();
  }
}

void CoreAudioDriver::LogStatsFromCallback() {
  const uint64_t now_ns = MonotonicNowNs();
  if (!stats_window_start_ns_) {
    stats_window_start_ns_ = now_ns;
    return;
  }
  const uint64_t elapsed_ns = now_ns - stats_window_start_ns_;
  if (elapsed_ns < UINT64_C(5000000000)) {
    return;
  }
  const double seconds = double(elapsed_ns) / 1e9;
  const uint32_t submitted =
      stats_submitted_.exchange(0, std::memory_order_relaxed);
  XELOGI(
      "ApuStats device {} {:.1f}s: callbacks {} ({:.1f}/s), guest frames "
      "submitted {} ({:.1f}/s), underruns {} in {} runs ({:.1f}% silent), "
      "queue depth {}-{}",
      current_device_id_.load(std::memory_order_relaxed), seconds,
      stats_callbacks_, stats_callbacks_ / seconds, submitted,
      submitted / seconds, stats_underruns_, stats_underrun_runs_,
      stats_callbacks_ ? 100.0 * stats_underruns_ / stats_callbacks_ : 0.0,
      stats_depth_min_ == SIZE_MAX ? 0 : stats_depth_min_, stats_depth_max_);
  stats_window_start_ns_ = now_ns;
  stats_callbacks_ = 0;
  stats_underruns_ = 0;
  stats_underrun_runs_ = 0;
  stats_depth_min_ = SIZE_MAX;
  stats_depth_max_ = 0;
}

void CoreAudioDriver::FillCurrentFrameFromRing() {
  const uint32_t out_ch = output_channels_.load(std::memory_order_relaxed);
  const size_t out_floats = size_t(channel_samples_) * out_ch;

  if (stats_enabled_) {
    const size_t depth = ring_.Size();
    ++stats_callbacks_;
    stats_depth_min_ = std::min(stats_depth_min_, depth);
    stats_depth_max_ = std::max(stats_depth_max_, depth);
    if (!depth) {
      ++stats_underruns_;
      if (!stats_in_underrun_) {
        ++stats_underrun_runs_;
      }
    }
    stats_in_underrun_ = !depth;
    LogStatsFromCallback();
  }

  if (!ring_.Pop(popped_frame_.data(), frame_sample_count_)) {
    rt_dialogue_enhancer_.Reset();
    std::memset(current_frame_.data(), 0, out_floats * sizeof(float));
    if (dump_file_) {
      std::fwrite(current_frame_.data(), sizeof(float), out_floats, dump_file_);
      if (dump_flags_file_) {
        std::fputc(1, dump_flags_file_);
      }
    }
    current_frame_pos_ = 0;
    return;
  }

  const bool muted = cvars::mute;
  const DialogueEnhanceLevel enhance_level =
      dialogue_enhance_level_.load(std::memory_order_acquire);
  if (muted && !dump_file_) {
    rt_dialogue_enhancer_.Reset();
    std::memset(current_frame_.data(), 0, out_floats * sizeof(float));
  } else if (need_format_conversion_) {
    switch (out_ch) {
      case 2:
        rt_dialogue_enhancer_.Downmix6BEToInterleaved2LE(
            current_frame_.data(), popped_frame_.data(), channel_samples_,
            enhance_level);
        break;
      case 6:
        conversion::sequential_6_BE_to_interleaved_6_LE(
            current_frame_.data(), popped_frame_.data(), channel_samples_);
        rt_dialogue_enhancer_.ProcessInterleaved6(
            current_frame_.data(), channel_samples_, enhance_level);
        break;
      default:
        assert_unhandled_case(out_ch);
        std::memset(current_frame_.data(), 0, out_floats * sizeof(float));
        break;
    }
    const float driver_vol = volume_.load(std::memory_order_relaxed);
    if (driver_vol != 1.0f) {
      for (size_t i = 0; i < out_floats; ++i) {
        current_frame_[i] *= driver_vol;
      }
    }
  } else {
    assert_true(out_ch == frame_channels_);
    const float driver_vol = volume_.load(std::memory_order_relaxed);
    for (size_t i = 0; i < out_floats; ++i) {
      current_frame_[i] = popped_frame_[i] * driver_vol;
    }
  }

  if (dump_file_) {
    std::fwrite(current_frame_.data(), sizeof(float), out_floats, dump_file_);
    if (dump_flags_file_) {
      std::fputc(0, dump_flags_file_);
    }
    if (muted) {
      std::memset(current_frame_.data(), 0, out_floats * sizeof(float));
    }
  }

  const int volume = std::clamp(int(cvars::volume), 0, 100);
  if (!muted && volume < 100) {
    const float gain = float(volume * volume) / (100.0f * 100.0f);
    for (size_t i = 0; i < out_floats; ++i) {
      current_frame_[i] *= gain;
    }
  }

  current_frame_pos_ = 0;

  auto ret = semaphore_->Release(1, nullptr);
  assert_true(ret);
}

OSStatus CoreAudioDriver::RenderFrames(UInt32 num_frames,
                                       AudioBufferList* io_data) {
  if (!io_data || io_data->mNumberBuffers == 0 || !io_data->mBuffers[0].mData) {
    return noErr;
  }

  for (UInt32 b = 1; b < io_data->mNumberBuffers; ++b) {
    if (io_data->mBuffers[b].mData && io_data->mBuffers[b].mDataByteSize > 0) {
      std::memset(io_data->mBuffers[b].mData, 0,
                  io_data->mBuffers[b].mDataByteSize);
    }
  }

  const uint32_t out_ch = output_channels_.load(std::memory_order_relaxed);
  auto* dst = static_cast<float*>(io_data->mBuffers[0].mData);
  const size_t max_buf_frames =
      io_data->mBuffers[0].mDataByteSize / (sizeof(float) * out_ch);
  const uint32_t target_frames =
      static_cast<uint32_t>(std::min<size_t>(num_frames, max_buf_frames));

  uint32_t written = 0;
  while (written < target_frames) {
    if (current_frame_pos_ >= channel_samples_) {
      FillCurrentFrameFromRing();
    }
    const uint32_t avail = channel_samples_ - current_frame_pos_;
    const uint32_t copy_frames = std::min(target_frames - written, avail);
    std::memcpy(dst + size_t(written) * out_ch,
                current_frame_.data() + size_t(current_frame_pos_) * out_ch,
                size_t(copy_frames) * out_ch * sizeof(float));
    written += copy_frames;
    current_frame_pos_ += copy_frames;
  }

  io_data->mBuffers[0].mDataByteSize =
      static_cast<UInt32>(size_t(target_frames) * out_ch * sizeof(float));
  return noErr;
}

OSStatus CoreAudioDriver::RenderPassthrough(AudioBufferList* out_output_data) {
  if (!out_output_data || out_output_data->mNumberBuffers == 0) {
    return noErr;
  }
  const UInt32 idx =
      (passthrough_stream_index_ < out_output_data->mNumberBuffers)
          ? passthrough_stream_index_
          : 0;
  for (UInt32 b = 0; b < out_output_data->mNumberBuffers; ++b) {
    if (b != idx && out_output_data->mBuffers[b].mData &&
        out_output_data->mBuffers[b].mDataByteSize > 0) {
      std::memset(out_output_data->mBuffers[b].mData, 0,
                  out_output_data->mBuffers[b].mDataByteSize);
    }
  }

  AudioBuffer& buf = out_output_data->mBuffers[idx];
  if (!buf.mData || buf.mDataByteSize == 0) {
    return noErr;
  }

  auto* dst = static_cast<uint8_t*>(buf.mData);
  const size_t total_bytes = buf.mDataByteSize;
  size_t written = 0;
  while (written < total_bytes) {
    if (active_burst_byte_pos_ >= Ac3SpdifEncoder::kSpdifBurstBytes) {
      if (!spdif_ring_.Pop(&active_burst_)) {
        active_burst_ = ac3_encoder_.silent_burst();
      }
      active_burst_byte_pos_ = 0;
    }
    const size_t avail =
        Ac3SpdifEncoder::kSpdifBurstBytes - active_burst_byte_pos_;
    const size_t copy_bytes = std::min(total_bytes - written, avail);
    std::memcpy(dst + written, active_burst_.data() + active_burst_byte_pos_,
                copy_bytes);
    written += copy_bytes;
    active_burst_byte_pos_ += copy_bytes;
  }

  // Pace the guest Audio Worker 1:1 with the 48 kHz S/PDIF word clock
  // (4 bytes = 1 stereo 16-bit S/PDIF frame; 256 frames = 1 Xbox guest frame).
  const uint32_t stereo_frames = static_cast<uint32_t>(total_bytes / 4);
  passthrough_sample_accum_ += stereo_frames;
  const uint32_t ticks = passthrough_sample_accum_ / channel_samples_;
  passthrough_sample_accum_ %= channel_samples_;

  if (ticks > 0) {
    uint32_t pending = pending_guest_frames_.load(std::memory_order_acquire);
    while (pending > 0) {
      const uint32_t release_count = std::min(ticks, pending);
      if (pending_guest_frames_.compare_exchange_weak(
              pending, pending - release_count, std::memory_order_acq_rel,
              std::memory_order_acquire)) {
        semaphore_->Release(static_cast<int>(release_count), nullptr);
        break;
      }
    }
  }
  return noErr;
}

OSStatus CoreAudioDriver::RenderCallback(
    void* in_ref_con, AudioUnitRenderActionFlags* /*io_action_flags*/,
    const AudioTimeStamp* /*in_time_stamp*/, UInt32 /*in_bus_number*/,
    UInt32 in_number_frames, AudioBufferList* io_data) {
  auto* driver = static_cast<CoreAudioDriver*>(in_ref_con);
  if (!driver) {
    return noErr;
  }
  return driver->RenderFrames(in_number_frames, io_data);
}

OSStatus CoreAudioDriver::PassthroughIOProc(
    AudioDeviceID /*in_device*/, const AudioTimeStamp* /*in_now*/,
    const AudioBufferList* /*in_input_data*/,
    const AudioTimeStamp* /*in_input_time*/, AudioBufferList* out_output_data,
    const AudioTimeStamp* /*in_output_time*/, void* in_client_data) {
  auto* driver = static_cast<CoreAudioDriver*>(in_client_data);
  if (!driver) {
    return noErr;
  }
  return driver->RenderPassthrough(out_output_data);
}

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe
