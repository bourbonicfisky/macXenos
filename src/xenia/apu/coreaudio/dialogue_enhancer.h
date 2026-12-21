/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APU_COREAUDIO_DIALOGUE_ENHANCER_H_
#define XENIA_APU_COREAUDIO_DIALOGUE_ENHANCER_H_

#include <array>
#include <cstddef>
#include <cstdint>
#include <string_view>

namespace xe {
namespace apu {
namespace coreaudio {

// Dialogue enhancement strength for CoreAudio 5.1 game streams.
// Boosts the Xbox 360 centre channel (channel 2 in FL, FR, C, LFE, BL, BR
// order) with a gentle 1-4 kHz vocal presence peaking EQ and smooth soft
// limiting so speech stays intelligible over effects and music without hard
// clipping.
enum class DialogueEnhanceLevel : uint8_t {
  kOff = 0,
  kLow = 1,
  kMedium = 2,
  kHigh = 3,
};

// Parses cvars::audio_dialogue_enhance ("off", "low", "medium", "high").
// Unknown or empty values fall back to kOff.
DialogueEnhanceLevel ParseDialogueEnhanceLevel(std::string_view value);

// Canonical cvar string name for a DialogueEnhanceLevel.
const char* DialogueEnhanceLevelToString(DialogueEnhanceLevel level);

// Lock-free, allocation-free, real-time-safe centre-channel dialogue enhancer.
// Each audio thread (e.g. RT render thread vs. producer AC-3 encoder thread)
// must own its own DialogueEnhancer instance so filter state is never shared.
class DialogueEnhancer {
 public:
  static constexpr uint32_t kDefaultSampleRate = 48000;
  static constexpr double kPresenceCenterHz = 2400.0;
  static constexpr double kPresenceQ = 0.85;
  static constexpr float kSoftLimitKnee = 0.85f;

  // Per-level broadband centre-channel gain (dB) and 2.4 kHz presence EQ boost.
  static constexpr float kCentreGainDb[4] = {0.0f, 3.0f, 6.0f, 9.0f};
  static constexpr float kPresenceEqDb[4] = {0.0f, 1.5f, 3.0f, 4.5f};

  explicit DialogueEnhancer(uint32_t sample_rate = kDefaultSampleRate);

  // Recomputes biquad coefficients for |sample_rate| and clears filter state.
  void Configure(uint32_t sample_rate);

  // Clears internal biquad delay registers.
  void Reset();

  // Smooth C1 soft limiter: transparent (identity) for |x| <= kSoftLimitKnee,
  // smooth tanh knee asymptotically bounded within (-1.0, 1.0) above the knee.
  static float SoftLimit(float x);

  // Processes one centre-channel sample (presence peaking EQ + broadband gain
  // + SoftLimit). Returns |sample| bit-exact when |level| is kOff.
  float ProcessCentreSample(float sample, DialogueEnhanceLevel level);

  // Processes interleaved 6-channel little-endian PCM (FL, FR, C, LFE, BL, BR)
  // in place, enhancing only channel 2 (centre) and leaving all other channels
  // untouched.
  void ProcessInterleaved6(float* interleaved_6ch, size_t frames,
                           DialogueEnhanceLevel level);

  // Unpacks Xbox 360 6-channel planar big-endian float32 frames and folds down
  // to interleaved 2-channel little-endian stereo, applying presence EQ and
  // centre boost to the centre channel before summing and soft-limiting L/R to
  // prevent clipping. Delegates directly to conversion::sequential_6_BE_to_
  // interleaved_2_LE when |level| is kOff.
  void Downmix6BEToInterleaved2LE(float* output_2ch, const float* input_6ch_be,
                                  size_t frames, DialogueEnhanceLevel level);

 private:
  struct BiquadCoeffs {
    double b0 = 1.0;
    double b1 = 0.0;
    double b2 = 0.0;
    double a1 = 0.0;
    double a2 = 0.0;
    float gain = 1.0f;
  };

  static BiquadCoeffs ComputePeakingCoeffs(uint32_t sample_rate,
                                           double center_hz, double q,
                                           double eq_gain_db,
                                           float broadband_gain_db);

  // Runs presence EQ + broadband gain WITHOUT soft-limiting (used by stereo
  // downmix so L/R soft-limiting runs on the post-mix sum rather than capping
  // centre prematurely before the 0.2x downmix weight).
  float FilterAndBoostCentre(float sample, DialogueEnhanceLevel level);

  std::array<BiquadCoeffs, 4> presets_{};
  DialogueEnhanceLevel last_level_ = DialogueEnhanceLevel::kOff;
  double z1_ = 0.0;
  double z2_ = 0.0;
};

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe

#endif  // XENIA_APU_COREAUDIO_DIALOGUE_ENHANCER_H_
