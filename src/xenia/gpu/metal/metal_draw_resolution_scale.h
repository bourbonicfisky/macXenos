/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_DRAW_RESOLUTION_SCALE_H_
#define XENIA_GPU_METAL_METAL_DRAW_RESOLUTION_SCALE_H_

#include <cstdint>
#include <cstdlib>

namespace xe {
namespace gpu {
namespace metal {

// Draw resolution scaling on the native Metal backend
// (implement-metal-draw-resolution-scaling). The scale is an integer per axis,
// read once per session from draw_resolution_scale_x/y and clamped to
// 1..kMetalMaxDrawResolutionScale (memory: the canonical EDRAM, render targets
// and resolve snapshots all grow by x * y).
constexpr uint32_t kMetalMaxDrawResolutionScale = 3;

struct MetalDrawResolutionScale {
  // The configured scale after clamping.
  uint32_t requested_x = 1;
  uint32_t requested_y = 1;
  // Whether either configured value was outside
  // 1..kMetalMaxDrawResolutionScale.
  bool clamped = false;
  // The scale the session renders at: the requested scale, or 1x1 when
  // scaled rendering is unavailable (the XE_METAL_DRAW_RESOLUTION_SCALE=0 kill
  // switch, or a canonical EDRAM raster rollback).
  uint32_t x = 1;
  uint32_t y = 1;
};

constexpr uint32_t ClampMetalDrawResolutionScaleAxis(int32_t value) {
  return value < 1 ? 1u
                   : value > int32_t(kMetalMaxDrawResolutionScale)
                         ? kMetalMaxDrawResolutionScale
                         : uint32_t(value);
}

constexpr MetalDrawResolutionScale ResolveMetalDrawResolutionScale(
    int32_t config_x, int32_t config_y, bool scaled_rendering_enabled) {
  MetalDrawResolutionScale scale;
  scale.requested_x = ClampMetalDrawResolutionScaleAxis(config_x);
  scale.requested_y = ClampMetalDrawResolutionScaleAxis(config_y);
  scale.clamped = int32_t(scale.requested_x) != config_x ||
                  int32_t(scale.requested_y) != config_y;
  if (scaled_rendering_enabled) {
    scale.x = scale.requested_x;
    scale.y = scale.requested_y;
  }
  return scale;
}

// Exact representative pixel (default on; XE_METAL_SCALE_EXACT_PIXEL=0 is the
// rollback). At an even scale no host pixel center coincides with the guest
// pixel's sample point: the representative (scale >> 1) host pixel samples a
// quarter guest pixel past it on each axis, so resolves wrote guest memory
// from shifted samples (Red Dead Redemption's offscreen chains drifted a
// little more with every pass). With this on, geometry is shifted half a host
// pixel on even-scale axes and the translator's pixel position and
// scaled-texture coordinates match, so the representative host pixel renders
// what 1x renders for its guest pixel. No effect at 1x or on odd scales'
// geometry.
inline bool MetalExactScaledPixelPositionEnabled() {
  static const bool enabled = [] {
    const char* v = std::getenv("XE_METAL_SCALE_EXACT_PIXEL");
    return !(v && v[0] == '0');
  }();
  return enabled;
}

// The geometry shift in host pixels for an axis at this scale (right and down).
inline float MetalScaledPixelShiftHostPixels(uint32_t scale) {
  return (MetalExactScaledPixelPositionEnabled() && !(scale & 1)) ? 0.5f
                                                                   : 0.0f;
}

// Anisotropic filtering in a scaled session (default off;
// XE_METAL_SCALE_ANISO=1 keeps the guest's anisotropy). Derivatives at scale
// come from host pixels a fraction of a guest pixel apart, so a shader whose
// coordinates jump between guest pixels - Gears of War 3 builds its color
// grading LUT from frac() of an interpolant that wraps just above each slice's
// first row - gets a huge gradient in the representative pixel's quad, and the
// anisotropic footprint smears neighbouring slices into the 1x bytes (the grey
// menu). At 1x the same jump falls between quads. Bilinear sampling is exact
// there, and the supersampling of a scaled session covers most of what
// anisotropy adds (corpus at 2x2: median 1x distance 1.28 with it, 0.55
// without; only Gears 3 changes visibly).
inline bool MetalScaledAnisotropyEnabled() {
  static const bool enabled = [] {
    const char* v = std::getenv("XE_METAL_SCALE_ANISO");
    return v && v[0] == '1';
  }();
  return enabled;
}

// Small (<= 320x256) scaled color fitted views (e.g. Ultra Street Fighter IV
// and Madden quarter-/eighth-res DoF blur chains: 320x180, 160x90) are sampled
// by fixed-tap guest blur shaders whose normalized UV offsets space taps by
// 2 * scale host texels. Pre-filtering the fitted copy with a scale-matched
// 9-tap Gaussian kernel removes sub-guest-texel high frequencies so those taps
// overlap smoothly while preserving full scaled resolution.
// Default on (mode 1 = 0.5*scale offset, mode 2 = 0.75*scale); rollback is
// XE_METAL_SCALED_FIT_PREFILTER=0.
constexpr uint32_t kMetalSnapshotFitPrefilterMaxWidth = 320;
constexpr uint32_t kMetalSnapshotFitPrefilterMaxHeight = 256;

struct MetalScaledSnapshotFitPrefilterParams {
  uint32_t width;
  uint32_t height;
  float offset_x;
  float offset_y;
};

inline uint32_t MetalScaledSnapshotFitPrefilterMode() {
  static const uint32_t mode = []() -> uint32_t {
    const char* v = std::getenv("XE_METAL_SCALED_FIT_PREFILTER");
    if (!v || !v[0]) return 1u;
    return uint32_t(std::strtoul(v, nullptr, 10));
  }();
  return mode;
}

constexpr bool MetalScaledSnapshotFitWantsPrefilter(bool is_depth,
                                                    uint32_t fetch_w,
                                                    uint32_t fetch_h,
                                                    uint32_t scale_x,
                                                    uint32_t scale_y,
                                                    bool point_sampled = false) {
  return !is_depth && !point_sampled && (scale_x > 1u || scale_y > 1u) &&
         fetch_w <= kMetalSnapshotFitPrefilterMaxWidth &&
         fetch_h <= kMetalSnapshotFitPrefilterMaxHeight;
}

constexpr float MetalScaledSnapshotFitPrefilterOffset(uint32_t scale,
                                                      uint32_t mode) {
  return float(scale) * ((mode >= 2u) ? 0.75f : 0.5f);
}

inline constexpr const char* kMetalSnapshotFitPrefilterMsl = R"MSL(
#include <metal_stdlib>
using namespace metal;
struct FitPrefilterParams {
  uint width;
  uint height;
  float offset_x;
  float offset_y;
};
kernel void snapshot_fit_prefilter_cs(
    texture2d_array<float, access::sample> src [[texture(0)]],
    texture2d_array<float, access::write> dst [[texture(1)]],
    constant FitPrefilterParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.width || gid.y >= p.height) {
    return;
  }
  constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
  float2 center = float2(gid) + 0.5f;
  float2 max_pos = float2(p.width, p.height) - 0.5f;
  const float w[3] = {1.0f, 2.0f, 1.0f};
  float4 acc = float4(0.0f);
  for (int dy = -1; dy <= 1; ++dy) {
    for (int dx = -1; dx <= 1; ++dx) {
      float2 pos = clamp(center + float2(float(dx) * p.offset_x,
                                         float(dy) * p.offset_y),
                         float2(0.5f), max_pos);
      acc += src.sample(s, pos, 0) * (w[dx + 1] * w[dy + 1]);
    }
  }
  dst.write(acc * (1.0f / 16.0f), gid, 0);
}
)MSL";

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_DRAW_RESOLUTION_SCALE_H_
