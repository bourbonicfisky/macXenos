/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Draw resolution scale configuration on Metal
// (metal_draw_resolution_scale.h): per-axis clamping to 1..3, and a session
// that renders at 1x1 until scaled rendering is enabled.

#include <algorithm>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/metal/metal_draw_resolution_scale.h"

namespace xe {
namespace gpu {
namespace test {

using metal::kMetalMaxDrawResolutionScale;
using metal::MetalDemotionMergesLivePixels;
using metal::MetalFillKeepsEdges;
using metal::MetalScaledPixelShiftHostPixels;
using metal::MetalViewportSample0Offset;
using metal::ResolveMetalDrawResolutionScale;

TEST_CASE("Draw resolution scale: in-range values pass through",
          "[metal][draw_resolution_scale]") {
  auto scale = ResolveMetalDrawResolutionScale(2, 3, true);
  CHECK(scale.requested_x == 2);
  CHECK(scale.requested_y == 3);
  CHECK_FALSE(scale.clamped);
  CHECK(scale.x == 2);
  CHECK(scale.y == 3);
}

TEST_CASE("Draw resolution scale: each axis clamps to 1..3",
          "[metal][draw_resolution_scale]") {
  auto high = ResolveMetalDrawResolutionScale(7, 2, true);
  CHECK(high.requested_x == 3);
  CHECK(high.requested_y == 2);
  CHECK(high.clamped);
  auto low = ResolveMetalDrawResolutionScale(1, 0, true);
  CHECK(low.requested_x == 1);
  CHECK(low.requested_y == 1);
  CHECK(low.clamped);
  auto negative = ResolveMetalDrawResolutionScale(-4, 1, true);
  CHECK(negative.requested_x == 1);
  CHECK(negative.clamped);
}

TEST_CASE("Draw resolution scale: renders at 1x until scaling is enabled",
          "[metal][draw_resolution_scale]") {
  auto scale = ResolveMetalDrawResolutionScale(2, 2, false);
  CHECK(scale.requested_x == 2);
  CHECK(scale.requested_y == 2);
  CHECK(scale.x == 1);
  CHECK(scale.y == 1);
}

// D4a: with the shift, the representative host pixel (scale >> 1) of guest
// pixel g samples exactly g's 1x sample point, and the pixel position the
// translator gives it is exactly g.
TEST_CASE("Draw resolution scale: the representative pixel is 1x-exact",
          "[metal][draw_resolution_scale]") {
  CHECK(MetalScaledPixelShiftHostPixels(1) == 0.0f);
  CHECK(MetalScaledPixelShiftHostPixels(2) == 0.5f);
  CHECK(MetalScaledPixelShiftHostPixels(3) == 0.0f);
  for (uint32_t scale = 1; scale <= kMetalMaxDrawResolutionScale; ++scale) {
    float shift = MetalScaledPixelShiftHostPixels(scale);
    for (uint32_t g = 0; g < 4; ++g) {
      uint32_t host = g * scale + (scale >> 1);
      // The scene point the host pixel center samples, in guest pixels (the
      // 1x sample point of pixel g is g + 0.5).
      float sampled = (float(host) + 0.5f - shift) / float(scale);
      CHECK(sampled == float(g) + 0.5f);
      // The translator's pixel position.
      float position = std::max(
          (float(host) + 0.5f - shift) / float(scale) - 0.5f, 0.0f);
      CHECK(position == float(g));
    }
  }
}

TEST_CASE(
    "Draw resolution scale: a multisampled fill reaches its first samples",
    "[metal][draw_resolution_scale]") {
  // The leftmost sample of a 4x host pixel, against a fill from its left edge.
  constexpr float kFirstSample = 0.125f;
  CHECK(kFirstSample < MetalScaledPixelShiftHostPixels(2));
  CHECK(MetalFillKeepsEdges(true, 4, false, false));
  CHECK(MetalFillKeepsEdges(true, 2, false, false));
  // One sample a pixel is at its center, which the shift keeps covered.
  CHECK_FALSE(MetalFillKeepsEdges(true, 1, false, false));
  // Textures are aligned by the shift, half pixel edges are filled later.
  CHECK_FALSE(MetalFillKeepsEdges(true, 4, true, false));
  CHECK_FALSE(MetalFillKeepsEdges(true, 4, false, true));
  CHECK_FALSE(MetalFillKeepsEdges(false, 4, false, false));
}

TEST_CASE("Draw resolution scale: a viewport offset by sample 0",
          "[metal][draw_resolution_scale]") {
  constexpr auto k1X = xenos::MsaaSamples::k1X;
  constexpr auto k2X = xenos::MsaaSamples::k2X;
  constexpr auto k4X = xenos::MsaaSamples::k4X;
  // Leisure Suit Larry: Box Office Bust, back to 640, 360.
  float correction[2] = {};
  REQUIRE(MetalViewportSample0Offset(k2X, 639.75f, 360.25f, correction));
  CHECK(639.75f + correction[0] == 640.0f);
  CHECK(360.25f + correction[1] == 360.0f);
  REQUIRE(MetalViewportSample0Offset(k4X, 639.875f, 359.875f, correction));
  CHECK(639.875f + correction[0] == 640.0f);
  CHECK(359.875f + correction[1] == 360.0f);
  // No offset, one for something else, another count's, and one sample.
  float untouched[2] = {};
  CHECK_FALSE(MetalViewportSample0Offset(k2X, 640.0f, 360.0f, untouched));
  CHECK_FALSE(MetalViewportSample0Offset(k2X, 639.5f, 359.5f, untouched));
  CHECK_FALSE(MetalViewportSample0Offset(k4X, 639.75f, 360.25f, untouched));
  CHECK_FALSE(MetalViewportSample0Offset(k1X, 639.75f, 360.25f, untouched));
  CHECK(untouched[0] == 0.0f);
  CHECK(untouched[1] == 0.0f);
}

TEST_CASE("Draw resolution scale: which targets keep their samples",
          "[metal][draw_resolution_scale]") {
  constexpr auto k1X = xenos::MsaaSamples::k1X;
  constexpr auto k2X = xenos::MsaaSamples::k2X;
  constexpr auto k4X = xenos::MsaaSamples::k4X;
  // The stencil byte of 1x depth through the red of 4x color (Halo: Reach).
  CHECK(MetalDemotionMergesLivePixels(k4X, false, true, k1X, true));
  // Color that replaces every channel, or was color before.
  CHECK_FALSE(MetalDemotionMergesLivePixels(k4X, false, false, k1X, true));
  CHECK_FALSE(MetalDemotionMergesLivePixels(k4X, false, true, k1X, false));
  // 2x depth going on as 4x depth (Red Dead Redemption), and 1x color as it.
  CHECK(MetalDemotionMergesLivePixels(k4X, true, false, k2X, true));
  CHECK(MetalDemotionMergesLivePixels(k4X, true, false, k1X, false));
  CHECK_FALSE(MetalDemotionMergesLivePixels(k2X, true, false, k1X, false));
  // As many samples: nothing is merged.
  CHECK_FALSE(MetalDemotionMergesLivePixels(k4X, true, false, k4X, true));
  CHECK_FALSE(MetalDemotionMergesLivePixels(k2X, false, true, k4X, true));
}

}  // namespace test
}  // namespace gpu
}  // namespace xe
