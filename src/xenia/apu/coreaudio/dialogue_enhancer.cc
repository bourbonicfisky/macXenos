/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/apu/coreaudio/dialogue_enhancer.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <string>

#include "xenia/apu/conversion.h"
#include "xenia/base/byte_order.h"

namespace xe {
namespace apu {
namespace coreaudio {

namespace {

constexpr double kPi = 3.14159265358979323846;

std::string NormalizeToken(std::string_view value) {
  size_t begin = 0;
  size_t end = value.size();
  while (begin < end &&
         std::isspace(static_cast<unsigned char>(value[begin]))) {
    ++begin;
  }
  while (end > begin &&
         std::isspace(static_cast<unsigned char>(value[end - 1]))) {
    --end;
  }
  std::string out;
  out.reserve(end - begin);
  for (size_t i = begin; i < end; ++i) {
    out.push_back(
        static_cast<char>(std::tolower(static_cast<unsigned char>(value[i]))));
  }
  return out;
}

}  // namespace

DialogueEnhanceLevel ParseDialogueEnhanceLevel(std::string_view value) {
  const std::string token = NormalizeToken(value);
  if (token == "low" || token == "1") {
    return DialogueEnhanceLevel::kLow;
  }
  if (token == "medium" || token == "med" || token == "2") {
    return DialogueEnhanceLevel::kMedium;
  }
  if (token == "high" || token == "3") {
    return DialogueEnhanceLevel::kHigh;
  }
  return DialogueEnhanceLevel::kOff;
}

const char* DialogueEnhanceLevelToString(DialogueEnhanceLevel level) {
  switch (level) {
    case DialogueEnhanceLevel::kLow:
      return "low";
    case DialogueEnhanceLevel::kMedium:
      return "medium";
    case DialogueEnhanceLevel::kHigh:
      return "high";
    case DialogueEnhanceLevel::kOff:
    default:
      return "off";
  }
}

DialogueEnhancer::DialogueEnhancer(uint32_t sample_rate) {
  Configure(sample_rate);
}

DialogueEnhancer::BiquadCoeffs DialogueEnhancer::ComputePeakingCoeffs(
    uint32_t sample_rate, double center_hz, double q, double eq_gain_db,
    float broadband_gain_db) {
  BiquadCoeffs c;
  c.gain = std::pow(10.0f, broadband_gain_db / 20.0f);

  if (eq_gain_db == 0.0 || sample_rate == 0 || q <= 0.0) {
    return c;
  }

  // Clamp center frequency safely below Nyquist.
  const double nyquist = 0.5 * static_cast<double>(sample_rate);
  const double clamped_hz = std::clamp(center_hz, 20.0, nyquist * 0.85);

  // RBJ Audio EQ Cookbook peakingEQ filter.
  const double a = std::pow(10.0, eq_gain_db / 40.0);
  const double w0 = 2.0 * kPi * clamped_hz / static_cast<double>(sample_rate);
  const double cos_w0 = std::cos(w0);
  const double sin_w0 = std::sin(w0);
  const double alpha = sin_w0 / (2.0 * q);

  const double b0 = 1.0 + alpha * a;
  const double b1 = -2.0 * cos_w0;
  const double b2 = 1.0 - alpha * a;
  const double a0 = 1.0 + alpha / a;
  const double a1 = -2.0 * cos_w0;
  const double a2 = 1.0 - alpha / a;

  c.b0 = b0 / a0;
  c.b1 = b1 / a0;
  c.b2 = b2 / a0;
  c.a1 = a1 / a0;
  c.a2 = a2 / a0;
  return c;
}

void DialogueEnhancer::Configure(uint32_t sample_rate) {
  const uint32_t rate = sample_rate ? sample_rate : kDefaultSampleRate;
  for (size_t i = 0; i < presets_.size(); ++i) {
    presets_[i] = ComputePeakingCoeffs(rate, kPresenceCenterHz, kPresenceQ,
                                       kPresenceEqDb[i], kCentreGainDb[i]);
  }
  Reset();
}

void DialogueEnhancer::Reset() {
  z1_ = 0.0;
  z2_ = 0.0;
  last_level_ = DialogueEnhanceLevel::kOff;
}

float DialogueEnhancer::SoftLimit(float x) {
  if (!std::isfinite(x)) {
    return 0.0f;
  }
  const float ax = std::fabs(x);
  if (ax <= kSoftLimitKnee) {
    return x;
  }
  constexpr float kHeadroom = 1.0f - kSoftLimitKnee;
  const float shaped =
      kSoftLimitKnee + kHeadroom * std::tanh((ax - kSoftLimitKnee) / kHeadroom);
  return std::copysign(shaped, x);
}

float DialogueEnhancer::FilterAndBoostCentre(float sample,
                                             DialogueEnhanceLevel level) {
  if (level == DialogueEnhanceLevel::kOff) {
    if (last_level_ != DialogueEnhanceLevel::kOff) {
      z1_ = 0.0;
      z2_ = 0.0;
      last_level_ = DialogueEnhanceLevel::kOff;
    }
    return sample;
  }

  last_level_ = level;
  const size_t idx =
      std::min<size_t>(static_cast<size_t>(level), presets_.size() - 1);
  const BiquadCoeffs& c = presets_[idx];

  const double x = std::isfinite(sample) ? static_cast<double>(sample) : 0.0;
  // Direct Form II Transposed biquad.
  const double y = c.b0 * x + z1_;
  z1_ = c.b1 * x - c.a1 * y + z2_;
  z2_ = c.b2 * x - c.a2 * y;

  return static_cast<float>(y) * c.gain;
}

float DialogueEnhancer::ProcessCentreSample(float sample,
                                            DialogueEnhanceLevel level) {
  if (level == DialogueEnhanceLevel::kOff) {
    if (last_level_ != DialogueEnhanceLevel::kOff) {
      z1_ = 0.0;
      z2_ = 0.0;
      last_level_ = DialogueEnhanceLevel::kOff;
    }
    return sample;
  }
  return SoftLimit(FilterAndBoostCentre(sample, level));
}

void DialogueEnhancer::ProcessInterleaved6(float* interleaved_6ch,
                                           size_t frames,
                                           DialogueEnhanceLevel level) {
  if (!interleaved_6ch || frames == 0) {
    return;
  }
  if (level == DialogueEnhanceLevel::kOff) {
    if (last_level_ != DialogueEnhanceLevel::kOff) {
      Reset();
    }
    return;
  }
  for (size_t i = 0; i < frames; ++i) {
    float& centre = interleaved_6ch[i * 6 + 2];
    centre = SoftLimit(FilterAndBoostCentre(centre, level));
  }
}

void DialogueEnhancer::Downmix6BEToInterleaved2LE(float* output_2ch,
                                                  const float* input_6ch_be,
                                                  size_t frames,
                                                  DialogueEnhanceLevel level) {
  if (!output_2ch || !input_6ch_be || frames == 0) {
    return;
  }
  if (level == DialogueEnhanceLevel::kOff) {
    if (last_level_ != DialogueEnhanceLevel::kOff) {
      Reset();
    }
    conversion::sequential_6_BE_to_interleaved_2_LE(output_2ch, input_6ch_be,
                                                    frames);
    return;
  }

  // Matches conversion::sequential_6_BE_to_interleaved_2_LE weights (FL, FR,
  // C, LFE [discarded], BL, BR), boosting the centre stem before summing and
  // soft-limiting L/R so louder speech never hard-clips.
  constexpr float kDownmixScale = 1.0f / 2.5f;
  for (size_t sample = 0; sample < frames; ++sample) {
    const float fl = xe::byte_swap(input_6ch_be[0 * frames + sample]);
    const float fr = xe::byte_swap(input_6ch_be[1 * frames + sample]);
    const float fc_raw = xe::byte_swap(input_6ch_be[2 * frames + sample]);
    const float bl = xe::byte_swap(input_6ch_be[4 * frames + sample]);
    const float br = xe::byte_swap(input_6ch_be[5 * frames + sample]);

    const float fc = FilterAndBoostCentre(fc_raw, level);
    const float center_halved = fc * 0.5f;
    output_2ch[sample * 2] = SoftLimit((fl + bl + center_halved) * kDownmixScale);
    output_2ch[sample * 2 + 1] =
        SoftLimit((fr + br + center_halved) * kDownmixScale);
  }
}

}  // namespace coreaudio
}  // namespace apu
}  // namespace xe
