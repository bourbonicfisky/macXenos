/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_VRS_MSL_H_
#define XENIA_GPU_METAL_METAL_VRS_MSL_H_

namespace xe::gpu::metal {

inline constexpr char kVrsMsl[] = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct VrsResolveParams {
  uint src_x;
  uint src_y;
  uint dst_x;
  uint dst_y;
  uint w;
  uint h;
  uint logical_w;
  uint logical_h;
};

static inline float2 vrs_screen_to_phys(
    constant rasterization_rate_map_data& map_data,
    float2 screen_pos, uint logical_w, uint logical_h) {
  rasterization_rate_map_decoder decoder(map_data);
  float2 phys_max =
      decoder.map_screen_to_physical_coordinates(float2(logical_w, logical_h)) -
      0.5f;
  float2 phys_pos = decoder.map_screen_to_physical_coordinates(screen_pos);
  return clamp(phys_pos, float2(0.5f), max(float2(0.5f), phys_max));
}

kernel void resolve_vrs_color_cs(
    texture2d_array<float, access::write> dst [[texture(0)]],
    texture2d<float, access::sample> src [[texture(1)]],
    constant rasterization_rate_map_data& map_data [[buffer(0)]],
    constant VrsResolveParams& p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.w || gid.y >= p.h) {
    return;
  }
  float2 screen_pos = float2(p.src_x + gid.x, p.src_y + gid.y) + 0.5f;
  float2 phys_pos =
      vrs_screen_to_phys(map_data, screen_pos, p.logical_w, p.logical_h);
  constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
  float4 c = src.sample(s, phys_pos);
  dst.write(c, uint2(p.dst_x + gid.x, p.dst_y + gid.y), 0);
}

// Fragment-shader equivalent of resolve_vrs_color_cs for compressed scaled
// snapshot targets that omit MTLTextureUsageShaderWrite (preserving Apple GPU
// lossless texture compression while still resolving VRS directly in one pass).
fragment float4 resolve_vrs_color_fs(
    float4 pos [[position]],
    texture2d<float, access::sample> src [[texture(0)]],
    constant rasterization_rate_map_data& map_data [[buffer(0)]],
    constant VrsResolveParams& p [[buffer(1)]]) {
  float2 screen_pos = float2(p.src_x, p.src_y) + (pos.xy - float2(p.dst_x, p.dst_y));
  float2 phys_pos =
      vrs_screen_to_phys(map_data, screen_pos, p.logical_w, p.logical_h);
  constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
  return src.sample(s, phys_pos);
}

kernel void expand_vrs_color_cs(
    texture2d<float, access::write> dst [[texture(0)]],
    texture2d<float, access::sample> src [[texture(1)]],
    constant rasterization_rate_map_data& map_data [[buffer(0)]],
    constant VrsResolveParams& p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.w || gid.y >= p.h) {
    return;
  }
  float2 screen_pos = float2(p.src_x + gid.x, p.src_y + gid.y) + 0.5f;
  float2 phys_pos =
      vrs_screen_to_phys(map_data, screen_pos, p.logical_w, p.logical_h);
  constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
  float4 c = src.sample(s, phys_pos);
  dst.write(c, uint2(p.dst_x + gid.x, p.dst_y + gid.y));
}

vertex float4 expand_vrs_depth_vs(uint vid [[vertex_id]]) {
  float2 p = float2((vid == 1) ? 3.0f : -1.0f, (vid == 2) ? -3.0f : 1.0f);
  return float4(p, 0.0f, 1.0f);
}

struct VrsDepthOut {
  float depth [[depth(any)]];
};

fragment VrsDepthOut expand_vrs_depth_fs(
    float4 pos [[position]],
    depth2d<float, access::sample> src [[texture(0)]],
    constant rasterization_rate_map_data& map_data [[buffer(0)]],
    constant uint2& logical_size [[buffer(1)]]) {
  float2 phys_pos =
      vrs_screen_to_phys(map_data, pos.xy, logical_size.x, logical_size.y);
  constexpr sampler s(coord::pixel, filter::nearest, address::clamp_to_edge);
  VrsDepthOut out;
  out.depth = src.sample(s, phys_pos);
  return out;
}

fragment void expand_vrs_stencil_fs(
    float4 pos [[position]],
    texture2d<uint, access::read> src [[texture(0)]],
    constant rasterization_rate_map_data& map_data [[buffer(0)]],
    constant uint4& params [[buffer(1)]]) {
  float2 phys_pos =
      vrs_screen_to_phys(map_data, pos.xy, params.x, params.y);
  uint2 coord = uint2(phys_pos);
  uint stencil_val = src.read(coord).r;
  if (((stencil_val >> params.z) & 1u) == 0u) {
    discard_fragment();
  }
}
)MSL";

}  // namespace xe::gpu::metal

#endif  // XENIA_GPU_METAL_METAL_VRS_MSL_H_
