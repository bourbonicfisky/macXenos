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
  uint flags;          // bit 0: dest_swap, bit 1: clamp_7e3, bit 2: is_float24_depth
  float exp_bias_scale;
  uint hpo_min_x;
  uint hpo_min_y;
};

static inline float4 vrs_finish_color(float4 c, constant VrsResolveParams& p) {
  if ((p.flags & 2u) != 0u) {
    c.rgb = clamp(select(c.rgb, float3(0.0f), isnan(c.rgb)), 0.0f, 31.875f);
    c.a = round(saturate(c.a) * 3.0f) * (1.0f / 3.0f);
  }
  c *= p.exp_bias_scale;
  return (p.flags & 1u) != 0u ? c.bgra : c;
}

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
  float2 screen_pos = float2(max(p.src_x + gid.x, p.hpo_min_x),
                             p.src_y + max(gid.y, p.hpo_min_y)) + 0.5f;
  float2 phys_pos =
      vrs_screen_to_phys(map_data, screen_pos, p.logical_w, p.logical_h);
  constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
  float4 c = vrs_finish_color(src.sample(s, phys_pos), p);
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
  float2 local = pos.xy - float2(p.dst_x, p.dst_y);
  float2 screen_pos = float2(max(float(p.src_x) + local.x, float(p.hpo_min_x) + 0.5f),
                             float(p.src_y) + max(local.y, float(p.hpo_min_y) + 0.5f));
  float2 phys_pos =
      vrs_screen_to_phys(map_data, screen_pos, p.logical_w, p.logical_h);
  constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
  return vrs_finish_color(src.sample(s, phys_pos), p);
}

// Direct single-pass VRS depth resolve into an R32Float snapshot, avoiding
// full-resolution depth+stencil scratch expansion.
fragment float4 resolve_vrs_depth_fs(
    float4 pos [[position]],
    depth2d<float, access::sample> src [[texture(0)]],
    constant rasterization_rate_map_data& map_data [[buffer(0)]],
    constant VrsResolveParams& p [[buffer(1)]]) {
  float2 local = pos.xy - float2(p.dst_x, p.dst_y);
  float2 screen_pos = float2(max(float(p.src_x) + local.x, float(p.hpo_min_x) + 0.5f),
                             float(p.src_y) + max(local.y, float(p.hpo_min_y) + 0.5f));
  float2 phys_pos =
      vrs_screen_to_phys(map_data, screen_pos, p.logical_w, p.logical_h);
  constexpr sampler s(coord::pixel, filter::nearest, address::clamp_to_edge);
  float d = src.sample(s, phys_pos);
  float out_d;
  if ((p.flags & 4u) != 0u) {
    float f = d * 2.0f;
    if (!(f > 0.0f)) {
      out_d = 0.0f;
    } else {
      uint u = as_type<uint>(f);
      uint f24;
      if (u >= 0x40000000u) {
        f24 = 0xFFFFFFu;
      } else if (u < 0x38800000u) {
        uint sh = min(113u - (u >> 23), 24u);
        f24 = (((0x800000u | (u & 0x7FFFFFu)) >> sh) >> 3) & 0xFFFFFFu;
      } else {
        f24 = ((u - 0x38000000u) >> 3) & 0xFFFFFFu;
      }
      if (f24 == 0u) {
        out_d = 0.0f;
      } else {
        uint man = f24 & 0xFFFFFu;
        uint exp = f24 >> 20;
        if (exp == 0u) {
          uint lz = clz(man) - 11u;
          exp = 1u - lz;
          man = (man << lz) & 0xFFFFFu;
        }
        out_d = as_type<float>(((exp + 112u) << 23) | (man << 3));
      }
    }
  } else {
    uint t = min(uint(rint(saturate(d) * 16777216.0f)), 16777216u);
    uint n24 = (t > 8388608u ? t - 1u : t) & 0xFFFFFFu;
    out_d = float(n24 + (n24 >> 23)) * (1.0f / 16777216.0f);
  }
  return float4(out_d, 0.0f, 0.0f, 0.0f);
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
