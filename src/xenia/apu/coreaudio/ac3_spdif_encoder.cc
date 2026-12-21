/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/apu/coreaudio/ac3_spdif_encoder.h"

#include <algorithm>
#include <cstring>

extern "C" {
#include "third_party/FFmpeg/libavcodec/avcodec.h"
#include "third_party/FFmpeg/libavutil/channel_layout.h"
#include "third_party/FFmpeg/libavutil/opt.h"
}

#include "xenia/base/byte_order.h"
#include "xenia/base/logging.h"

namespace xe {
namespace apu {
namespace coreaudio {

namespace {

constexpr uint16_t kIec61937SyncPa = 0xF872;
constexpr uint16_t kIec61937SyncPb = 0x4E1F;
constexpr uint16_t kIec61937DataTypeAc3 = 0x0001;

inline void WriteLE16(uint8_t* dst, uint16_t val) {
  dst[0] = static_cast<uint8_t>(val & 0xFF);
  dst[1] = static_cast<uint8_t>((val >> 8) & 0xFF);
}

}  // namespace

Ac3SpdifEncoder::~Ac3SpdifEncoder() { Shutdown(); }

bool Ac3SpdifEncoder::Initialize(int64_t bitrate) {
  Shutdown();

  const AVCodec* codec = avcodec_find_encoder(AV_CODEC_ID_AC3);
  if (!codec) {
    XELOGE("Ac3SpdifEncoder: FFmpeg AC-3 encoder not available");
    return false;
  }

  codec_ctx_ = avcodec_alloc_context3(codec);
  if (!codec_ctx_) {
    return false;
  }

  codec_ctx_->sample_rate = static_cast<int>(kSampleRate);
  codec_ctx_->sample_fmt = AV_SAMPLE_FMT_FLTP;
  codec_ctx_->bit_rate = bitrate;
  const AVChannelLayout layout = AV_CHANNEL_LAYOUT_5POINT1_BACK;
  if (av_channel_layout_copy(&codec_ctx_->ch_layout, &layout) < 0) {
    Shutdown();
    return false;
  }

  // Disable dynamic range compression and dialnorm attenuation so game audio
  // passes through at full fidelity like an Xbox 360 optical output.
  av_opt_set(codec_ctx_->priv_data, "dialnorm", "-31", 0);

  if (avcodec_open2(codec_ctx_, codec, nullptr) < 0) {
    XELOGE("Ac3SpdifEncoder: avcodec_open2(AC-3, 48 kHz, 5.1, {} bps) failed",
           bitrate);
    Shutdown();
    return false;
  }

  if (codec_ctx_->frame_size != static_cast<int>(kAc3FrameSamples)) {
    XELOGE("Ac3SpdifEncoder: unexpected AC-3 frame_size {} (expected {})",
           codec_ctx_->frame_size, kAc3FrameSamples);
    Shutdown();
    return false;
  }

  frame_ = av_frame_alloc();
  packet_ = av_packet_alloc();
  if (!frame_ || !packet_) {
    Shutdown();
    return false;
  }

  frame_->nb_samples = static_cast<int>(kAc3FrameSamples);
  frame_->format = AV_SAMPLE_FMT_FLTP;
  frame_->sample_rate = static_cast<int>(kSampleRate);
  if (av_channel_layout_copy(&frame_->ch_layout, &codec_ctx_->ch_layout) < 0 ||
      av_frame_get_buffer(frame_, 32) < 0) {
    Shutdown();
    return false;
  }

  // Pre-encode one silent AC-3 burst so underrun/mute playback keeps the
  // receiver cleanly locked in Dolby Digital 5.1 without audible glitches.
  for (uint32_t ch = 0; ch < kChannels; ++ch) {
    std::memset(frame_->extended_data[ch], 0, kAc3FrameSamples * sizeof(float));
  }
  silent_burst_.fill(0);
  if (!EncodeCurrentFrame(&silent_burst_)) {
    // Some encoder builds buffer the very first frame; try one more silent push.
    EncodeCurrentFrame(&silent_burst_);
  }
  accumulated_samples_ = 0;
  return true;
}

void Ac3SpdifEncoder::Shutdown() {
  if (packet_) {
    av_packet_free(&packet_);
  }
  if (frame_) {
    av_frame_free(&frame_);
  }
  if (codec_ctx_) {
    avcodec_free_context(&codec_ctx_);
  }
  accumulated_samples_ = 0;
}

void Ac3SpdifEncoder::ResetAccumulation() { accumulated_samples_ = 0; }

bool Ac3SpdifEncoder::PackIec61937Ac3Burst(
    const uint8_t* ac3_data, size_t ac3_size,
    std::array<uint8_t, kSpdifBurstBytes>* out_burst) {
  if (!ac3_data || !out_burst || ac3_size < 6 ||
      ac3_size + 8 > kSpdifBurstBytes) {
    return false;
  }

  out_burst->fill(0);
  uint8_t* dst = out_burst->data();

  // IEC 61937-3 AC-3 preamble (4 x 16-bit LE words = 8 bytes):
  //   Pa = 0xF872, Pb = 0x4E1F
  //   Pc = data_type (1 = AC-3) | (bsmod << 8)
  //   Pd = payload length in bits
  const uint16_t bsmod = static_cast<uint16_t>(ac3_data[5] & 0x07);
  const uint16_t pc = static_cast<uint16_t>(kIec61937DataTypeAc3 | (bsmod << 8));
  const uint16_t pd = static_cast<uint16_t>(ac3_size * 8);

  WriteLE16(dst + 0, kIec61937SyncPa);
  WriteLE16(dst + 2, kIec61937SyncPb);
  WriteLE16(dst + 4, pc);
  WriteLE16(dst + 6, pd);

  // IEC 61937 transmits each 16-bit big-endian AC-3 word as a little-endian
  // 16-bit S/PDIF word (byte-swapping each 2-byte pair).
  uint8_t* payload = dst + 8;
  const size_t even_size = ac3_size & ~size_t(1);
  for (size_t i = 0; i < even_size; i += 2) {
    payload[i] = ac3_data[i + 1];
    payload[i + 1] = ac3_data[i];
  }
  if (ac3_size & 1) {
    payload[even_size] = 0;
    payload[even_size + 1] = ac3_data[even_size];
  }
  return true;
}

bool Ac3SpdifEncoder::EncodeCurrentFrame(
    std::array<uint8_t, kSpdifBurstBytes>* out_burst) {
  if (!codec_ctx_ || !frame_ || !packet_ || !out_burst) {
    return false;
  }
  if (av_frame_make_writable(frame_) < 0) {
    return false;
  }
  int ret = avcodec_send_frame(codec_ctx_, frame_);
  if (ret < 0) {
    return false;
  }
  av_packet_unref(packet_);
  ret = avcodec_receive_packet(codec_ctx_, packet_);
  if (ret < 0) {
    return false;
  }
  const bool ok =
      PackIec61937Ac3Burst(packet_->data, static_cast<size_t>(packet_->size),
                           out_burst);
  av_packet_unref(packet_);
  return ok;
}

bool Ac3SpdifEncoder::PushGuestFrameBE(
    const float* guest_frame_be, float gain, bool muted,
    std::array<uint8_t, kSpdifBurstBytes>* out_burst,
    DialogueEnhancer* dialogue_enhancer, DialogueEnhanceLevel dialogue_level) {
  if (!codec_ctx_ || !frame_ || !guest_frame_be || !out_burst) {
    return false;
  }
  if (av_frame_make_writable(frame_) < 0) {
    return false;
  }

  const uint32_t dst_offset = accumulated_samples_;
  if (muted || gain <= 0.0f) {
    if (dialogue_enhancer && dialogue_level != DialogueEnhanceLevel::kOff) {
      dialogue_enhancer->Reset();
    }
    for (uint32_t ch = 0; ch < kChannels; ++ch) {
      auto* dst = reinterpret_cast<float*>(frame_->extended_data[ch]) + dst_offset;
      std::memset(dst, 0, kGuestFrameSamples * sizeof(float));
    }
  } else {
    const bool enhance_centre =
        dialogue_enhancer != nullptr &&
        dialogue_level != DialogueEnhanceLevel::kOff;
    if (dialogue_enhancer && !enhance_centre) {
      dialogue_enhancer->Reset();
    }
    for (uint32_t ch = 0; ch < kChannels; ++ch) {
      const float* src = guest_frame_be + size_t(ch) * kGuestFrameSamples;
      auto* dst = reinterpret_cast<float*>(frame_->extended_data[ch]) + dst_offset;
      if (ch == 2 && enhance_centre) {
        for (uint32_t s = 0; s < kGuestFrameSamples; ++s) {
          const float enhanced = dialogue_enhancer->ProcessCentreSample(
              xe::byte_swap(src[s]), dialogue_level);
          dst[s] = std::clamp(enhanced * gain, -1.0f, 1.0f);
        }
      } else if (gain == 1.0f) {
        for (uint32_t s = 0; s < kGuestFrameSamples; ++s) {
          dst[s] = std::clamp(xe::byte_swap(src[s]), -1.0f, 1.0f);
        }
      } else {
        for (uint32_t s = 0; s < kGuestFrameSamples; ++s) {
          dst[s] = std::clamp(xe::byte_swap(src[s]) * gain, -1.0f, 1.0f);
        }
      }
    }
  }

  accumulated_samples_ += kGuestFrameSamples;
  if (accumulated_samples_ < kAc3FrameSamples) {
    return false;
  }

  accumulated_samples_ = 0;
  if (!EncodeCurrentFrame(out_burst)) {
    *out_burst = silent_burst_;
  }
  return true;
}

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe
