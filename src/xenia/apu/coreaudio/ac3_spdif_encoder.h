/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APU_COREAUDIO_AC3_SPDIF_ENCODER_H_
#define XENIA_APU_COREAUDIO_AC3_SPDIF_ENCODER_H_

#include <array>
#include <cstddef>
#include <cstdint>

#include "xenia/apu/coreaudio/dialogue_enhancer.h"

struct AVCodecContext;
struct AVFrame;
struct AVPacket;

namespace xe {
namespace apu {
namespace coreaudio {

// Real-time 48 kHz 5.1 Dolby Digital (AC-3) encoder + IEC 61937-3 S/PDIF
// packetizer.
//
// Xbox 360 XAudio render clients deliver 6-channel planar big-endian float32
// frames of 256 samples (5.333 ms) at 48 kHz in L, R, C, LFE, BL, BR order.
// One AC-3 frame spans exactly 1536 samples = 6 Xbox 360 frames (32.0 ms) and
// wraps into one 6144-byte IEC 61937-3 burst (1536 stereo 16-bit PCM frames),
// matching the real Xbox 360's 640 kbps optical Dolby Digital output.
class Ac3SpdifEncoder {
 public:
  static constexpr uint32_t kSampleRate = 48000;
  static constexpr uint32_t kChannels = 6;
  static constexpr uint32_t kGuestFrameSamples = 256;
  static constexpr uint32_t kAc3FrameSamples = 1536;
  static constexpr uint32_t kGuestFramesPerBurst =
      kAc3FrameSamples / kGuestFrameSamples;  // 6
  static constexpr size_t kSpdifBurstBytes =
      kAc3FrameSamples * 2 * sizeof(uint16_t);  // 6144 bytes
  static constexpr int64_t kDefaultBitrate = 640000;

  Ac3SpdifEncoder() = default;
  ~Ac3SpdifEncoder();

  Ac3SpdifEncoder(const Ac3SpdifEncoder&) = delete;
  Ac3SpdifEncoder& operator=(const Ac3SpdifEncoder&) = delete;

  bool Initialize(int64_t bitrate = kDefaultBitrate);
  void Shutdown();
  void ResetAccumulation();

  // Feeds one Xbox 360 6-channel planar big-endian float32 frame (6 x 256
  // floats), applying optional centre-channel dialogue enhancement and |gain|
  // (or silence when |muted| is true).
  // Returns true once 6 guest frames have accumulated and |out_burst| has been
  // filled with a complete 6144-byte IEC 61937-3 AC-3 burst.
  bool PushGuestFrameBE(
      const float* guest_frame_be, float gain, bool muted,
      std::array<uint8_t, kSpdifBurstBytes>* out_burst,
      DialogueEnhancer* dialogue_enhancer = nullptr,
      DialogueEnhanceLevel dialogue_level = DialogueEnhanceLevel::kOff);

  // Returns a pre-encoded silent valid 6144-byte IEC 61937-3 AC-3 burst so the
  // CoreAudio IOProc can keep an AVR locked to Dolby Digital during underruns
  // or muted playback without clicks/pops.
  const std::array<uint8_t, kSpdifBurstBytes>& silent_burst() const {
    return silent_burst_;
  }

  // Packs a raw big-endian AC-3 frame into a 6144-byte IEC 61937-3 burst
  // (little-endian 16-bit S/PDIF words, zero-padded to kSpdifBurstBytes).
  static bool PackIec61937Ac3Burst(
      const uint8_t* ac3_data, size_t ac3_size,
      std::array<uint8_t, kSpdifBurstBytes>* out_burst);

 private:
  bool EncodeCurrentFrame(std::array<uint8_t, kSpdifBurstBytes>* out_burst);

  AVCodecContext* codec_ctx_ = nullptr;
  AVFrame* frame_ = nullptr;
  AVPacket* packet_ = nullptr;
  uint32_t accumulated_samples_ = 0;
  std::array<uint8_t, kSpdifBurstBytes> silent_burst_{};
};

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe

#endif  // XENIA_APU_COREAUDIO_AC3_SPDIF_ENCODER_H_
