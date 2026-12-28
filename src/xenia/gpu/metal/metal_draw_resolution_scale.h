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

#include <cmath>
#include <cstdint>
#include <cstdlib>

#include "xenia/gpu/xenos.h"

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
  // The scale the session renders at: the requested scale, or 1x1 when scaled
  // rendering is unavailable.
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

// The geometry shift in host pixels for an axis at this scale (right and down).
inline float MetalScaledPixelShiftHostPixels(uint32_t scale) {
  return (!(scale & 1)) ? 0.5f
                                                                   : 0.0f;
}

// Whether a rectangle is drawn without that shift: a plain fill of a target
// that keeps its samples, with edges between guest pixels. Shifted, it leaves
// out the samples in the first half of its first host pixels. Halo: Reach
// clears the last 32 of 1152 columns this way and showed a line at 1120.
constexpr bool MetalFillKeepsEdges(bool is_rectangle, uint32_t host_samples,
                                   bool has_textures, bool half_pixel_offset) {
  return is_rectangle && host_samples > 1 && !has_textures &&
         !half_pixel_offset;
}

// Unreal Engine 3 games offset the viewport of a multisampled pass by the
// position of sample 0, so that the depth resolved from that sample lines up
// with the pixel centers of a later single-sampled pass. A target drawn
// single-sampled at a scale is sampled at its pixel centers already, so the
// offset has to be taken back: Leisure Suit Larry: Box Office Bust lights its
// characters against that depth, and lost the triangles facing one way.
// Returns whether the viewport has it, and the guest pixels to add (right and
// down). The positions are those of metal_xenos_sample_positions.h.
inline bool MetalViewportSample0Offset(xenos::MsaaSamples samples,
                                       float viewport_x, float viewport_y,
                                       float (&correction_out)[2]) {
  if (samples != xenos::MsaaSamples::k2X &&
      samples != xenos::MsaaSamples::k4X) {
    return false;
  }
  // Sample 0 from the pixel center: (-4, 4) / 16 in 2x, (-2, -2) / 16 in 4x.
  const bool is_2x = samples == xenos::MsaaSamples::k2X;
  const float x = is_2x ? 0.25f : 0.125f;
  const float y = is_2x ? -0.25f : 0.125f;
  if (viewport_x + x != std::floor(viewport_x + x) ||
      viewport_y + y != std::floor(viewport_y + y)) {
    return false;
  }
  correction_out[0] = x;
  correction_out[1] = y;
  return true;
}

// At a draw resolution scale, multisampled guest targets are drawn single-
// sampled, one host pixel for all the samples of a guest pixel. That merges the
// pixels of a surface with fewer samples whose tiles the target continues, so
// such a target keeps its samples instead. For a depth target this is any live
// depth (RDR's 2x Z-prepass rebound at 4x), or color seen as 4x depth. For a
// color target it is depth, when the draw writes only some of the channels:
// Halo: Reach replaces the stencil byte of its 1x depth through the red channel
// of a 4x k_8_8_8_8 view and goes on testing against the depth it left alone.
constexpr bool MetalDemotionMergesLivePixels(xenos::MsaaSamples target_samples,
                                             bool target_is_depth,
                                             bool target_keeps_channels,
                                             xenos::MsaaSamples owner_samples,
                                             bool owner_is_depth) {
  if (owner_samples >= target_samples) {
    return false;
  }
  if (target_is_depth) {
    return owner_is_depth || target_samples == xenos::MsaaSamples::k4X;
  }
  return owner_is_depth && target_keeps_channels;
}

// Small (<= 320x256) scaled color fitted views (e.g. Ultra Street Fighter IV
// and Madden quarter-/eighth-res DoF blur chains: 320x180, 160x90) are sampled
// by fixed-tap guest blur shaders whose normalized UV offsets space taps by 2 *
// scale host texels. Pre-filtering the fitted copy with a scale-matched 9-tap
// Gaussian kernel removes sub-guest-texel high frequencies so those taps
// overlap smoothly while preserving full scaled resolution. Default on (mode 1
// = 0.5*scale offset, mode 2 = 0.75*scale).
constexpr uint32_t kMetalSnapshotFitPrefilterMaxWidth = 320;
constexpr uint32_t kMetalSnapshotFitPrefilterMaxHeight = 256;

struct MetalScaledSnapshotFitPrefilterParams {
  uint32_t width;
  uint32_t height;
  float offset_x;
  float offset_y;
};

inline uint32_t MetalScaledSnapshotFitPrefilterMode() {
  static const uint32_t mode = 1u;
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
