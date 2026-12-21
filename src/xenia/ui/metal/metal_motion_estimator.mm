/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/ui/metal/metal_motion_estimator.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <cstring>

#include "xenia/base/logging.h"

namespace xe {
namespace ui {
namespace metal {
namespace {

// Shared GPU compute kernels for temporal upscalers & frame interpolation:
//  1) frame_diff_stats: 32x32 luma MAD for zero-stall scene-cut detection.
//  2) rgba_to_luma_grad_half / downsample_luma_grad: 4-level pyramid storing
//     (luma, encoded grad_x, encoded grad_y) in RGBA8Unorm so flow matching is
//     invariant to lighting/exposure flicker (muzzle flashes, auto-exposure).
//  3) flow_refine_grad: 5-neighbor sharp coarse propagation + local 3x3 search
//     using combined luma+gradient cost + 2-iteration sub-pixel Lucas-Kanade
//     refinement gated by structure-tensor eigenvalue confidence.
//  4) flow_median3x3: 3x3 component median outlier rejection per level.
//  5) flow_upsample_depth_reactive: depth-aware sharp bilateral upsample +
//     5-tap static-HUD near-depth lock + per-pixel reactive mask (R8Unorm) for
//     disocclusions and alpha/particle residuals.
//  6) fill_flat_motion_depth_reactive: fast fallback when optical flow is off.
NSString* const kMotionEstimatorMSL = @R"MSL(
#include <metal_stdlib>
using namespace metal;

struct GuardParams {
  uint width;
  uint height;
  float cut_threshold;
  float static_threshold;
};

struct FlowParams {
  uint width;
  uint height;
  uint has_coarse;
  int search_radius;
  float coarse_scale_x;
  float coarse_scale_y;
};

struct UpsampleParams {
  float inv_scale_x;
  float inv_scale_y;
  float mv_scale_x;
  float mv_scale_y;
  uint has_guest_depth;
  uint guest_depth_reversed;
  uint reactive_enabled;
  uint _pad;
};

static inline float luma(float3 rgb) {
  return dot(rgb, float3(0.299f, 0.587f, 0.114f));
}

kernel void frame_diff_stats(
    texture2d<float, access::read> prev_tex [[texture(0)]],
    texture2d<float, access::read> curr_tex [[texture(1)]],
    device float* diff_out [[buffer(0)]],
    constant GuardParams& p [[buffer(1)]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint linear_tid [[thread_index_in_threadgroup]]) {
  threadgroup float partial[256];
  float acc = 0.0f;
  for (uint dy = 0; dy < 2; ++dy) {
    uint gy = tid.y * 2 + dy;
    uint py = min((gy * p.height + p.height / 2) / 32u, p.height - 1u);
    for (uint dx = 0; dx < 2; ++dx) {
      uint gx = tid.x * 2 + dx;
      uint px = min((gx * p.width + p.width / 2) / 32u, p.width - 1u);
      float lp = luma(prev_tex.read(uint2(px, py)).rgb);
      float lc = luma(curr_tex.read(uint2(px, py)).rgb);
      acc += fabs(lc - lp);
    }
  }
  partial[linear_tid] = acc;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (uint stride = 128; stride > 0; stride >>= 1) {
    if (linear_tid < stride) {
      partial[linear_tid] += partial[linear_tid + stride];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
  }
  if (linear_tid == 0) {
    diff_out[0] = partial[0] / 1024.0f;
  }
}

kernel void fill_flat_motion_depth_reactive(
    texture2d<float, access::write> out_mv [[texture(0)]],
    texture2d<float, access::write> out_depth [[texture(1)]],
    texture2d<float, access::write> out_reactive [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= out_mv.get_width() || gid.y >= out_mv.get_height()) return;
  out_mv.write(float4(0.0f, 0.0f, 0.0f, 1.0f), gid);
  out_depth.write(float4(0.5f, 0.0f, 0.0f, 1.0f), gid);
  out_reactive.write(float4(0.0f, 0.0f, 0.0f, 1.0f), gid);
}

// Level 0 pyramid: downsample RGB to luma + Sobel gradient (luma, gx, gy)
// packed into RGBA8Unorm with gradients biased to 0.5.
kernel void rgba_to_luma_grad_half(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
  uint w = dst.get_width();
  uint h = dst.get_height();
  if (gid.x >= w || gid.y >= h) return;
  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
  float2 inv = 1.0f / float2(w, h);
  float2 uv = (float2(gid) + 0.5f) * inv;
  float lc = luma(src.sample(s, uv).rgb);
  float lx1 = luma(src.sample(s, uv + float2(inv.x, 0.0f)).rgb);
  float lx0 = luma(src.sample(s, uv - float2(inv.x, 0.0f)).rgb);
  float ly1 = luma(src.sample(s, uv + float2(0.0f, inv.y)).rgb);
  float ly0 = luma(src.sample(s, uv - float2(0.0f, inv.y)).rgb);
  float gx = clamp(0.5f + 0.5f * (lx1 - lx0), 0.0f, 1.0f);
  float gy = clamp(0.5f + 0.5f * (ly1 - ly0), 0.0f, 1.0f);
  dst.write(float4(lc, gx, gy, 1.0f), gid);
}

kernel void downsample_luma_grad(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
  uint w = dst.get_width();
  uint h = dst.get_height();
  if (gid.x >= w || gid.y >= h) return;
  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
  float2 inv = 1.0f / float2(w, h);
  float2 uv = (float2(gid) + 0.5f) * inv;
  float lc = src.sample(s, uv).r;
  float lx1 = src.sample(s, uv + float2(inv.x, 0.0f)).r;
  float lx0 = src.sample(s, uv - float2(inv.x, 0.0f)).r;
  float ly1 = src.sample(s, uv + float2(0.0f, inv.y)).r;
  float ly0 = src.sample(s, uv - float2(0.0f, inv.y)).r;
  float gx = clamp(0.5f + 0.5f * (lx1 - lx0), 0.0f, 1.0f);
  float gy = clamp(0.5f + 0.5f * (ly1 - ly0), 0.0f, 1.0f);
  dst.write(float4(lc, gx, gy, 1.0f), gid);
}

// Combined luma + spatial gradient 3x3 patch cost: matching gradients alongside
// luma keeps flow locked through lighting/exposure flicker (gun flashes,
// headlights, dynamic auto-exposure).
static inline float patch_cost3x3(
    texture2d<float, access::sample> prev_pyr,
    sampler s,
    float2 base,
    float2 cand,
    thread const float3 curr_p[9]) {
  float cost = 0.0f;
  int k = 0;
  for (int dy = -1; dy <= 1; ++dy) {
    for (int dx = -1; dx <= 1; ++dx) {
      float3 pv = prev_pyr.sample(s, base + cand + float2(dx, dy)).rgb;
      float3 d = fabs(pv - curr_p[k++]);
      cost += d.x + 0.65f * (d.y + d.z);
    }
  }
  return cost;
}

kernel void flow_refine_grad(
    texture2d<float, access::sample> prev_pyr [[texture(0)]],
    texture2d<float, access::sample> curr_pyr [[texture(1)]],
    texture2d<float, access::read> coarse_mv [[texture(2)]],
    texture2d<float, access::write> out_mv [[texture(3)]],
    constant FlowParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.width || gid.y >= p.height) return;
  constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);

  float2 base = float2(gid) + 0.5f;
  float3 curr_p[9];
  int k = 0;
  for (int dy = -1; dy <= 1; ++dy) {
    for (int dx = -1; dx <= 1; ++dx) {
      curr_p[k++] = curr_pyr.sample(s, base + float2(dx, dy)).rgb;
    }
  }

  float2 best_mv = float2(0.0f);
  float best_cost = patch_cost3x3(prev_pyr, s, base, float2(0.0f), curr_p) - 0.010f;

  if (p.has_coarse != 0) {
    // Test 5 sharp (unblended) coarse neighbors so object boundaries snap cleanly.
    uint cw = coarse_mv.get_width();
    uint ch = coarse_mv.get_height();
    int cx = clamp(int((float(gid.x) + 0.5f) * float(cw) / float(p.width)), 0, int(cw) - 1);
    int cy = clamp(int((float(gid.y) + 0.5f) * float(ch) / float(p.height)), 0, int(ch) - 1);
    float2 cscale = float2(p.coarse_scale_x, p.coarse_scale_y);
    const int2 offs[5] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
    for (int i = 0; i < 5; ++i) {
      uint2 cc = uint2(clamp(cx + offs[i].x, 0, int(cw) - 1),
                       clamp(cy + offs[i].y, 0, int(ch) - 1));
      float2 cand = coarse_mv.read(cc).xy * cscale;
      float pen = (i == 0) ? 0.0f : 0.0015f;
      float c = patch_cost3x3(prev_pyr, s, base, cand, curr_p) + pen;
      if (c < best_cost) {
        best_cost = c;
        best_mv = cand;
      }
    }
    // 2-pixel local refinement around best coarse candidate (5x5 = 24 neighbors)
    // so small fast-moving foreground objects whose fine texture blurs out at
    // the coarsest pyramid level still lock cleanly at finer levels.
    float2 center_mv = best_mv;
    for (int sy = -2; sy <= 2; ++sy) {
      for (int sx = -2; sx <= 2; ++sx) {
        if (sx == 0 && sy == 0) continue;
        float2 cand = center_mv + float2(sx, sy);
        float c = patch_cost3x3(prev_pyr, s, base, cand, curr_p) +
                  0.0010f * float(abs(sx) + abs(sy));
        if (c < best_cost) {
          best_cost = c;
          best_mv = cand;
        }
      }
    }
  } else {
    // Coarsest level: full search radius +-R.
    int R = p.search_radius;
    for (int sy = -R; sy <= R; ++sy) {
      for (int sx = -R; sx <= R; ++sx) {
        if (sx == 0 && sy == 0) continue;
        float2 cand = float2(sx, sy);
        float c = patch_cost3x3(prev_pyr, s, base, cand, curr_p) +
                  0.0006f * float(abs(sx) + abs(sy));
        if (c < best_cost) {
          best_cost = c;
          best_mv = cand;
        }
      }
    }
  }

  // 2 iterations of sub-pixel 3x3 Lucas-Kanade refinement with minimum
  // eigenvalue confidence gate so flat regions (sky, walls) don't pick up
  // sub-pixel jitter noise.
  for (int iter = 0; iter < 2; ++iter) {
    float sxx = 1e-4f, syy = 1e-4f, sxy = 0.0f, sxt = 0.0f, syt = 0.0f;
    k = 0;
    for (int dy = -1; dy <= 1; ++dy) {
      for (int dx = -1; dx <= 1; ++dx) {
        float2 q = base + best_mv + float2(dx, dy);
        float p0  = prev_pyr.sample(s, q).r;
        float px1 = prev_pyr.sample(s, q + float2(1, 0)).r;
        float px0 = prev_pyr.sample(s, q - float2(1, 0)).r;
        float py1 = prev_pyr.sample(s, q + float2(0, 1)).r;
        float py0 = prev_pyr.sample(s, q - float2(0, 1)).r;
        float ix = 0.5f * (px1 - px0);
        float iy = 0.5f * (py1 - py0);
        float it = curr_p[k++].x - p0;
        sxx += ix * ix; syy += iy * iy; sxy += ix * iy;
        sxt += ix * it; syt += iy * it;
      }
    }
    float tr = sxx + syy;
    float det = sxx * syy - sxy * sxy;
    float disc = max(0.0f, tr * tr - 4.0f * det);
    float min_eig = 0.5f * (tr - sqrt(disc));
    if (det > 2e-5f && min_eig > 1.5e-4f) {
      float2 delta = float2(syy * sxt - sxy * syt, sxx * syt - sxy * sxt) / det;
      float max_step = (iter == 0) ? 0.55f : 0.25f;
      best_mv += clamp(delta, float2(-max_step), float2(max_step));
    } else {
      break;
    }
  }

  out_mv.write(float4(best_mv.x, best_mv.y, 0.0f, 1.0f), gid);
}

kernel void flow_median3x3(
    texture2d<float, access::read> src_mv [[texture(0)]],
    texture2d<float, access::write> dst_mv [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]) {
  uint w = dst_mv.get_width();
  uint h = dst_mv.get_height();
  if (gid.x >= w || gid.y >= h) return;
  float xs[9], ys[9];
  int k = 0;
  for (int dy = -1; dy <= 1; ++dy) {
    uint yy = uint(clamp(int(gid.y) + dy, 0, int(h) - 1));
    for (int dx = -1; dx <= 1; ++dx) {
      uint xx = uint(clamp(int(gid.x) + dx, 0, int(w) - 1));
      float2 v = src_mv.read(uint2(xx, yy)).xy;
      xs[k] = v.x; ys[k] = v.y; ++k;
    }
  }
  for (int i = 1; i < 9; ++i) {
    float kx = xs[i], ky = ys[i];
    int j = i - 1;
    while (j >= 0 && xs[j] > kx) { xs[j + 1] = xs[j]; --j; }
    xs[j + 1] = kx;
    j = i - 1;
    while (j >= 0 && ys[j] > ky) { ys[j + 1] = ys[j]; --j; }
    ys[j + 1] = ky;
  }
  dst_mv.write(float4(xs[4], ys[4], 0.0f, 1.0f), gid);
}

static inline float sample_norm_depth(
    texture2d<float, access::sample> guest_depth,
    float2 uv,
    uint guest_depth_reversed) {
  constexpr sampler s_depth(coord::normalized, address::clamp_to_edge, filter::nearest);
  float raw_d = guest_depth.sample(s_depth, uv).r;
  float norm_d = (guest_depth_reversed != 0) ? raw_d : (1.0f - raw_d);
  return clamp(isfinite(norm_d) ? norm_d : 0.5f, 0.0f, 1.0f);
}

// Depth-aware sharp bilateral upsample from finest pyramid flow to full-res
// RG16Float motion vectors + hybrid reversed-Z R32Float depth + R8Unorm
// reactive mask for temporal upscalers.
kernel void flow_upsample_depth_reactive(
    texture2d<float, access::read> half_mv [[texture(0)]],
    texture2d<float, access::sample> prev_col [[texture(1)]],
    texture2d<float, access::read> curr_col [[texture(2)]],
    texture2d<float, access::write> out_mv [[texture(3)]],
    texture2d<float, access::write> out_depth [[texture(4)]],
    texture2d<float, access::write> out_reactive [[texture(5)]],
    texture2d<float, access::sample> guest_depth [[texture(6)]],
    constant UpsampleParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  uint w = out_mv.get_width();
  uint h = out_mv.get_height();
  if (gid.x >= w || gid.y >= h) return;
  constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::linear);

  float3 cc = curr_col.read(gid).rgb;
  float2 base = float2(gid) + 0.5f;
  float2 inv_wh = 1.0f / float2(w, h);
  float2 uv = base * inv_wh;

  // Read normalized reversed-Z real guest depth at center (when available) so
  // coarse motion candidates from across a foreground/background edge are
  // penalized and cannot bleed halos across silhouettes.
  float center_d = 0.5f;
  float depth_edge = 0.0f;
  if (p.has_guest_depth != 0) {
    center_d = sample_norm_depth(guest_depth, uv, p.guest_depth_reversed);
    float dl = sample_norm_depth(guest_depth, uv - float2(inv_wh.x, 0.0f), p.guest_depth_reversed);
    float dr = sample_norm_depth(guest_depth, uv + float2(inv_wh.x, 0.0f), p.guest_depth_reversed);
    float du = sample_norm_depth(guest_depth, uv - float2(0.0f, inv_wh.y), p.guest_depth_reversed);
    float dd = sample_norm_depth(guest_depth, uv + float2(0.0f, inv_wh.y), p.guest_depth_reversed);
    depth_edge = max(max(fabs(center_d - dl), fabs(center_d - dr)),
                     max(fabs(center_d - du), fabs(center_d - dd)));
  }

  // 5-tap static-HUD check: center + >=2 cardinal neighbors static.
  float3 cp0 = prev_col.sample(s, base).rgb;
  float err0 = fabs(cc.r - cp0.r) + fabs(cc.g - cp0.g) + fabs(cc.b - cp0.b);
  int static_neighbors = 0;
  if (err0 < 0.015f) {
    const int2 c_offs[4] = { int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
    for (int i = 0; i < 4; ++i) {
      uint2 nc = uint2(clamp(int(gid.x) + c_offs[i].x, 0, int(w) - 1),
                       clamp(int(gid.y) + c_offs[i].y, 0, int(h) - 1));
      float3 ncurr = curr_col.read(nc).rgb;
      float3 nprev = prev_col.sample(s, float2(nc) + 0.5f).rgb;
      float nerr = fabs(ncurr.r - nprev.r) + fabs(ncurr.g - nprev.g) + fabs(ncurr.b - nprev.b);
      if (nerr < 0.015f) {
        ++static_neighbors;
      }
    }
  }
  bool is_static = (err0 < 0.015f) && (static_neighbors >= 2);
  float best_err = err0 - (is_static ? 0.010f : 0.0f);
  float raw_match_err = err0;
  float2 best_mv = float2(0.0f);

  uint hw = half_mv.get_width();
  uint hh = half_mv.get_height();
  float2 inv_hwh = 1.0f / float2(hw, hh);
  int hx = clamp(int(base.x * p.inv_scale_x), 0, int(hw) - 1);
  int hy = clamp(int(base.y * p.inv_scale_y), 0, int(hh) - 1);
  float2 mv_scale = float2(p.mv_scale_x, p.mv_scale_y);
  const int2 offs[5] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
  for (int i = 0; i < 5; ++i) {
    uint2 hc = uint2(clamp(hx + offs[i].x, 0, int(hw) - 1),
                     clamp(hy + offs[i].y, 0, int(hh) - 1));
    float2 cand = half_mv.read(hc).xy * mv_scale;
    float3 cp = prev_col.sample(s, base + cand).rgb;
    float col_err = fabs(cc.r - cp.r) + fabs(cc.g - cp.g) + fabs(cc.b - cp.b);
    float pen = (i == 0) ? 0.0f : 0.002f;
    if (p.has_guest_depth != 0 && i != 0) {
      float2 huv = (float2(hc) + 0.5f) * inv_hwh;
      float hd = sample_norm_depth(guest_depth, huv, p.guest_depth_reversed);
      // Penalize borrowing a motion vector from across a depth silhouette.
      pen += min(0.18f, fabs(center_d - hd) * 0.6f);
    }
    float total_err = col_err + pen;
    if (total_err < best_err) {
      best_err = total_err;
      raw_match_err = col_err;
      best_mv = cand;
      is_static = false;
    }
  }

  out_mv.write(float4(best_mv.x, best_mv.y, 0.0f, 1.0f), gid);

  float out_d = is_static ? 0.95f : 0.5f;
  if (p.has_guest_depth != 0) {
    out_d = is_static ? max(center_d, 0.95f) : center_d;
  }
  out_depth.write(float4(out_d, 0.0f, 0.0f, 1.0f), gid);

  // Reactive mask: flag disoccluded pixels, alpha/particle effects, and
  // depth-silhouette edges where optical flow could not find a clean match so
  // temporal upscalers favor current-frame color instead of ghosting.
  float reactive = 0.0f;
  if (p.reactive_enabled != 0) {
    float residual_r = smoothstep(0.10f, 0.35f, raw_match_err);
    float edge_r = (p.has_guest_depth != 0 && raw_match_err > 0.05f)
                       ? smoothstep(0.02f, 0.12f, depth_edge) * 0.65f
                       : 0.0f;
    reactive = is_static ? 0.0f : clamp(max(residual_r, edge_r), 0.0f, 1.0f);
  }
  out_reactive.write(float4(reactive, 0.0f, 0.0f, 1.0f), gid);
}
)MSL";

struct GuardParams {
  uint32_t width;
  uint32_t height;
  float cut_threshold;
  float static_threshold;
};

struct FlowParams {
  uint32_t width;
  uint32_t height;
  uint32_t has_coarse;
  int32_t search_radius;
  float coarse_scale_x;
  float coarse_scale_y;
};

struct UpsampleParams {
  float inv_scale_x;
  float inv_scale_y;
  float mv_scale_x;
  float mv_scale_y;
  uint32_t has_guest_depth;
  uint32_t guest_depth_reversed;
  uint32_t reactive_enabled;
  uint32_t _pad;
};

constexpr float kSceneCutThreshold = 0.28f;
constexpr float kStaticFrameThreshold = 0.0005f;
constexpr uint32_t kDiffRingSize = 4;
constexpr uint32_t kFlowPyramidLevels = 4;
constexpr uint32_t kMaxPyramidBaseWidth = 640;
constexpr uint32_t kMaxPyramidBaseHeight = 360;
constexpr int32_t kCoarsestSearchRadius = 4;

struct SharedFeedback {
  std::atomic<bool> next_scene_cut{false};
};

}  // namespace

struct MetalMotionEstimator::Impl {
  id<MTLDevice> device = nil;

  id<MTLComputePipelineState> diff_pso = nil;
  id<MTLComputePipelineState> flat_pso = nil;
  id<MTLComputePipelineState> luma_half_pso = nil;
  id<MTLComputePipelineState> luma_down_pso = nil;
  id<MTLComputePipelineState> flow_refine_pso = nil;
  id<MTLComputePipelineState> flow_median_pso = nil;
  id<MTLComputePipelineState> flow_upsample_pso = nil;
  bool pipelines_built = false;
  bool pipelines_failed = false;

  uint32_t width = 0;
  uint32_t height = 0;
  uint64_t motion_usage = 0;
  uint64_t depth_usage = 0;
  uint64_t reactive_usage = 0;

  id<MTLTexture> history_tex[2] = {nil, nil};
  id<MTLTexture> motion_tex = nil;
  id<MTLTexture> depth_tex = nil;
  id<MTLTexture> reactive_tex = nil;
  id<MTLTexture> dummy_depth_tex = nil;

  id<MTLTexture> pyr_tex[2][kFlowPyramidLevels] = {{nil}};
  id<MTLTexture> mv_lvl[kFlowPyramidLevels] = {nil};
  id<MTLTexture> mv_tmp[kFlowPyramidLevels] = {nil};
  uint32_t pyr_w[kFlowPyramidLevels] = {};
  uint32_t pyr_h[kFlowPyramidLevels] = {};
  bool pyr_valid[2] = {false, false};

  id<MTLBuffer> diff_ring[kDiffRingSize] = {nil};
  uint32_t diff_ring_idx = 0;

  uint32_t curr_slot = 0;
  bool has_prev = false;
  bool optical_flow_enabled = true;
  bool guest_depth_enabled = true;
  bool reactive_mask_enabled = true;
  bool logged_guest_depth = false;

  std::shared_ptr<SharedFeedback> feedback = std::make_shared<SharedFeedback>();

  explicit Impl(void* dev) : device((__bridge id<MTLDevice>)dev) {
    if (const char* v = std::getenv("XE_METAL_OPTICAL_FLOW")) {
      if (v[0] == '0' && v[1] == '\0') {
        optical_flow_enabled = false;
      }
    }
    if (const char* v = std::getenv("XE_METAL_GUEST_DEPTH")) {
      if (v[0] == '0' && v[1] == '\0') {
        guest_depth_enabled = false;
      }
    }
    if (const char* v = std::getenv("XE_METAL_REACTIVE_MASK")) {
      if (v[0] == '0' && v[1] == '\0') {
        reactive_mask_enabled = false;
      }
    }
  }

  bool EnsurePipelines() {
    if (pipelines_built) return true;
    if (pipelines_failed || !device) return false;
    pipelines_failed = true;

    NSError* err = nil;
    MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
    id<MTLLibrary> lib = [device newLibraryWithSource:kMotionEstimatorMSL
                                              options:opts
                                                error:&err];
    if (!lib) {
      XELOGE("MetalMotionEstimator: failed to compile MSL: {}",
             err ? [[err localizedDescription] UTF8String] : "unknown");
      return false;
    }

    auto make_pso = [&](NSString* name) -> id<MTLComputePipelineState> {
      id<MTLFunction> fn = [lib newFunctionWithName:name];
      if (!fn) {
        XELOGE("MetalMotionEstimator: missing kernel {}", [name UTF8String]);
        return nil;
      }
      NSError* perr = nil;
      id<MTLComputePipelineState> pso =
          [device newComputePipelineStateWithFunction:fn error:&perr];
      if (!pso) {
        XELOGE("MetalMotionEstimator: failed to build {}: {}",
               [name UTF8String],
               perr ? [[perr localizedDescription] UTF8String] : "unknown");
      }
      return pso;
    };

    diff_pso = make_pso(@"frame_diff_stats");
    flat_pso = make_pso(@"fill_flat_motion_depth_reactive");
    luma_half_pso = make_pso(@"rgba_to_luma_grad_half");
    luma_down_pso = make_pso(@"downsample_luma_grad");
    flow_refine_pso = make_pso(@"flow_refine_grad");
    flow_median_pso = make_pso(@"flow_median3x3");
    flow_upsample_pso = make_pso(@"flow_upsample_depth_reactive");

    if (!diff_pso || !flat_pso || !luma_half_pso || !luma_down_pso ||
        !flow_refine_pso || !flow_median_pso || !flow_upsample_pso) {
      return false;
    }

    for (uint32_t i = 0; i < kDiffRingSize; ++i) {
      diff_ring[i] = [device newBufferWithLength:sizeof(float)
                                         options:MTLResourceStorageModeShared];
      if (!diff_ring[i]) return false;
      *reinterpret_cast<float*>(diff_ring[i].contents) = 0.0f;
    }

    MTLTextureDescriptor* dummy_desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                     width:1
                                    height:1
                                 mipmapped:NO];
    dummy_desc.usage = MTLTextureUsageShaderRead;
    dummy_desc.storageMode = MTLStorageModePrivate;
    dummy_depth_tex = [device newTextureWithDescriptor:dummy_desc];
    if (!dummy_depth_tex) return false;

    pipelines_failed = false;
    pipelines_built = true;
    return true;
  }

  void ReleaseSizeResources() {
    for (int i = 0; i < 2; ++i) {
      history_tex[i] = nil;
      pyr_valid[i] = false;
      for (uint32_t l = 0; l < kFlowPyramidLevels; ++l) {
        pyr_tex[i][l] = nil;
      }
    }
    for (uint32_t l = 0; l < kFlowPyramidLevels; ++l) {
      mv_lvl[l] = nil;
      mv_tmp[l] = nil;
    }
    motion_tex = nil;
    depth_tex = nil;
    reactive_tex = nil;
    width = 0;
    height = 0;
    has_prev = false;
    feedback->next_scene_cut.store(false, std::memory_order_relaxed);
  }

  bool EnsureResources(uint32_t w, uint32_t h, uint64_t extra_mv,
                       uint64_t extra_depth, uint64_t extra_reactive) {
    if (!EnsurePipelines()) return false;
    if (width == w && height == h &&
        (motion_usage & extra_mv) == extra_mv &&
        (depth_usage & extra_depth) == extra_depth &&
        (reactive_usage & extra_reactive) == extra_reactive &&
        history_tex[0] && motion_tex && depth_tex && reactive_tex) {
      return true;
    }
    ReleaseSizeResources();

    auto make_tex = [&](MTLPixelFormat fmt, uint32_t tw, uint32_t th,
                        MTLTextureUsage usage,
                        NSString* label) -> id<MTLTexture> {
      MTLTextureDescriptor* td =
          [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                             width:tw
                                                            height:th
                                                         mipmapped:NO];
      td.usage = usage;
      td.storageMode = MTLStorageModePrivate;
      id<MTLTexture> tex = [device newTextureWithDescriptor:td];
      if (tex) tex.label = label;
      return tex;
    };

    const MTLTextureUsage hist_usage =
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    history_tex[0] = make_tex(MTLPixelFormatRGBA8Unorm, w, h, hist_usage,
                              @"motion:history0");
    history_tex[1] = make_tex(MTLPixelFormatRGBA8Unorm, w, h, hist_usage,
                              @"motion:history1");

    const MTLTextureUsage mv_u = MTLTextureUsageShaderRead |
                                 MTLTextureUsageShaderWrite |
                                 MTLTextureUsage(extra_mv);
    const MTLTextureUsage d_u = MTLTextureUsageShaderRead |
                                MTLTextureUsageShaderWrite |
                                MTLTextureUsage(extra_depth);
    const MTLTextureUsage r_u = MTLTextureUsageShaderRead |
                                MTLTextureUsageShaderWrite |
                                MTLTextureUsage(extra_reactive);

    motion_tex =
        make_tex(MTLPixelFormatRG16Float, w, h, mv_u, @"motion:mv-full");
    depth_tex =
        make_tex(MTLPixelFormatR32Float, w, h, d_u, @"motion:depth-full");
    reactive_tex =
        make_tex(MTLPixelFormatR8Unorm, w, h, r_u, @"motion:reactive-full");

    if (!history_tex[0] || !history_tex[1] || !motion_tex || !depth_tex ||
        !reactive_tex) {
      ReleaseSizeResources();
      return false;
    }

    // Pyramid base capped at 640x360 so 2x/3x render scales keep ~0.5 ms
    // optical-flow cost identical to 1x 720p.
    uint32_t pw = std::max(16u, std::min(kMaxPyramidBaseWidth, (w + 1u) / 2u));
    uint32_t ph = std::max(16u, std::min(kMaxPyramidBaseHeight, (h + 1u) / 2u));
    const MTLTextureUsage rw =
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    for (uint32_t l = 0; l < kFlowPyramidLevels; ++l) {
      pyr_w[l] = pw;
      pyr_h[l] = ph;
      pyr_tex[0][l] = make_tex(MTLPixelFormatRGBA8Unorm, pw, ph, rw,
                               @"motion:luma-grad-0");
      pyr_tex[1][l] = make_tex(MTLPixelFormatRGBA8Unorm, pw, ph, rw,
                               @"motion:luma-grad-1");
      mv_lvl[l] = make_tex(MTLPixelFormatRG16Float, pw, ph, rw, @"motion:mv");
      mv_tmp[l] =
          make_tex(MTLPixelFormatRG16Float, pw, ph, rw, @"motion:mv-tmp");
      if (!pyr_tex[0][l] || !pyr_tex[1][l] || !mv_lvl[l] || !mv_tmp[l]) {
        ReleaseSizeResources();
        return false;
      }
      pw = std::max(8u, (pw + 1u) / 2u);
      ph = std::max(8u, (ph + 1u) / 2u);
    }

    width = w;
    height = h;
    motion_usage = extra_mv;
    depth_usage = extra_depth;
    reactive_usage = extra_reactive;
    return true;
  }

  void EncodeBuildPyramid(id<MTLComputeCommandEncoder> enc, id<MTLTexture> src,
                          uint32_t slot) {
    auto dispatch_2d = [&](uint32_t tw, uint32_t th) {
      [enc dispatchThreadgroups:MTLSizeMake((tw + 15u) / 16u,
                                            (th + 15u) / 16u, 1)
          threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    };
    [enc setComputePipelineState:luma_half_pso];
    [enc setTexture:src atIndex:0];
    [enc setTexture:pyr_tex[slot][0] atIndex:1];
    dispatch_2d(pyr_w[0], pyr_h[0]);

    [enc setComputePipelineState:luma_down_pso];
    for (uint32_t l = 1; l < kFlowPyramidLevels; ++l) {
      [enc setTexture:pyr_tex[slot][l - 1] atIndex:0];
      [enc setTexture:pyr_tex[slot][l] atIndex:1];
      dispatch_2d(pyr_w[l], pyr_h[l]);
    }
    pyr_valid[slot] = true;
  }
};

MetalMotionEstimator::MetalMotionEstimator(void* device)
    : impl_(std::make_unique<Impl>(device)) {}

MetalMotionEstimator::~MetalMotionEstimator() = default;

void MetalMotionEstimator::ResetHistory() {
  impl_->has_prev = false;
  impl_->pyr_valid[0] = false;
  impl_->pyr_valid[1] = false;
  impl_->feedback->next_scene_cut.store(false, std::memory_order_relaxed);
}

void MetalMotionEstimator::SetOpticalFlowEnabled(bool enabled) {
  impl_->optical_flow_enabled = enabled;
}

bool MetalMotionEstimator::IsOpticalFlowEnabled() const {
  return impl_->optical_flow_enabled;
}

void MetalMotionEstimator::SetGuestDepthEnabled(bool enabled) {
  impl_->guest_depth_enabled = enabled;
}

bool MetalMotionEstimator::IsGuestDepthEnabled() const {
  return impl_->guest_depth_enabled;
}

void MetalMotionEstimator::SetReactiveMaskEnabled(bool enabled) {
  impl_->reactive_mask_enabled = enabled;
}

bool MetalMotionEstimator::IsReactiveMaskEnabled() const {
  return impl_->reactive_mask_enabled;
}

bool MetalMotionEstimator::EncodeEstimate(
    void* command_buffer, void* color_texture, uint32_t width, uint32_t height,
    bool force_reset, Output& out, void* guest_depth_texture,
    bool guest_depth_reversed, uint64_t extra_motion_usage,
    uint64_t extra_depth_usage, uint64_t extra_reactive_usage) {
  out = {};
  if (!command_buffer || !color_texture || width < 16 || height < 16) {
    return false;
  }
  if (!impl_->EnsureResources(width, height, extra_motion_usage,
                              extra_depth_usage, extra_reactive_usage)) {
    return false;
  }

  @autoreleasepool {
    id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
    id<MTLTexture> src = (__bridge id<MTLTexture>)color_texture;
    if (src.width != width || src.height != height) {
      return false;
    }

    const uint32_t prev_slot = impl_->curr_slot;
    const uint32_t next_slot = 1u - impl_->curr_slot;
    impl_->curr_slot = next_slot;
    id<MTLTexture> curr_tex = impl_->history_tex[next_slot];
    id<MTLTexture> prev_tex = impl_->history_tex[prev_slot];
    impl_->pyr_valid[next_slot] = false;

    // Snapshot color frame into internal ping-pong history.
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    blit.label = @"motion:snapshot";
    [blit copyFromTexture:src
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(width, height, 1)
                toTexture:curr_tex
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];

    out.prev_color_texture = (__bridge void*)prev_tex;
    out.curr_color_texture = (__bridge void*)curr_tex;
    out.motion_texture = (__bridge void*)impl_->motion_tex;
    out.depth_texture = (__bridge void*)impl_->depth_tex;
    out.reactive_mask_texture = (__bridge void*)impl_->reactive_tex;

    const bool first_frame = force_reset || !impl_->has_prev;
    if (first_frame) {
      impl_->pyr_valid[prev_slot] = false;
      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      enc.label = @"motion:prime";
      auto dispatch_2d = [&](uint32_t tw, uint32_t th) {
        [enc dispatchThreadgroups:MTLSizeMake((tw + 15u) / 16u,
                                              (th + 15u) / 16u, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
      };
      // Populate flat motion/depth/reactive so consumers can still run frame 0
      // with reset = YES cleanly.
      [enc setComputePipelineState:impl_->flat_pso];
      [enc setTexture:impl_->motion_tex atIndex:0];
      [enc setTexture:impl_->depth_tex atIndex:1];
      [enc setTexture:impl_->reactive_tex atIndex:2];
      dispatch_2d(width, height);

      if (impl_->optical_flow_enabled) {
        impl_->EncodeBuildPyramid(enc, curr_tex, next_slot);
      }
      [enc endEncoding];

      impl_->has_prev = true;
      impl_->feedback->next_scene_cut.store(false, std::memory_order_relaxed);
      out.history_reset = true;
      out.has_motion = false;
      out.used_guest_depth = false;
      return true;
    }

    const bool pending_cut =
        impl_->feedback->next_scene_cut.exchange(false,
                                                 std::memory_order_relaxed);

    id<MTLBuffer> diff_buf = impl_->diff_ring[impl_->diff_ring_idx];
    impl_->diff_ring_idx = (impl_->diff_ring_idx + 1u) % kDiffRingSize;
    GuardParams gp{width, height, kSceneCutThreshold, kStaticFrameThreshold};

    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    enc.label = impl_->optical_flow_enabled ? @"motion:diff+flow"
                                            : @"motion:diff+flat";
    auto dispatch_2d = [&](uint32_t tw, uint32_t th) {
      [enc dispatchThreadgroups:MTLSizeMake((tw + 15u) / 16u,
                                            (th + 15u) / 16u, 1)
          threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    };

    [enc setComputePipelineState:impl_->diff_pso];
    [enc setTexture:prev_tex atIndex:0];
    [enc setTexture:curr_tex atIndex:1];
    [enc setBuffer:diff_buf offset:0 atIndex:0];
    [enc setBytes:&gp length:sizeof(gp) atIndex:1];
    [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

    bool used_guest_depth = false;
    if (impl_->optical_flow_enabled) {
      if (!impl_->pyr_valid[prev_slot]) {
        impl_->EncodeBuildPyramid(enc, prev_tex, prev_slot);
      }
      impl_->EncodeBuildPyramid(enc, curr_tex, next_slot);

      for (int l = int(kFlowPyramidLevels) - 1; l >= 0; --l) {
        const uint32_t ul = uint32_t(l);
        const bool has_coarse = (ul + 1u < kFlowPyramidLevels);
        FlowParams fp{
            impl_->pyr_w[ul],
            impl_->pyr_h[ul],
            has_coarse ? 1u : 0u,
            kCoarsestSearchRadius,
            has_coarse ? float(impl_->pyr_w[ul]) / float(impl_->pyr_w[ul + 1])
                       : 2.0f,
            has_coarse ? float(impl_->pyr_h[ul]) / float(impl_->pyr_h[ul + 1])
                       : 2.0f,
        };
        [enc setComputePipelineState:impl_->flow_refine_pso];
        [enc setTexture:impl_->pyr_tex[prev_slot][ul] atIndex:0];
        [enc setTexture:impl_->pyr_tex[next_slot][ul] atIndex:1];
        [enc setTexture:(has_coarse ? impl_->mv_lvl[ul + 1]
                                    : impl_->mv_lvl[ul])
                atIndex:2];
        [enc setTexture:impl_->mv_tmp[ul] atIndex:3];
        [enc setBytes:&fp length:sizeof(fp) atIndex:0];
        dispatch_2d(impl_->pyr_w[ul], impl_->pyr_h[ul]);

        [enc setComputePipelineState:impl_->flow_median_pso];
        [enc setTexture:impl_->mv_tmp[ul] atIndex:0];
        [enc setTexture:impl_->mv_lvl[ul] atIndex:1];
        dispatch_2d(impl_->pyr_w[ul], impl_->pyr_h[ul]);
      }

      id<MTLTexture> guest_depth_mtl = nil;
      if (impl_->guest_depth_enabled && guest_depth_texture) {
        id<MTLTexture> cand = (__bridge id<MTLTexture>)guest_depth_texture;
        if (cand.pixelFormat == MTLPixelFormatR32Float &&
            (cand.usage & MTLTextureUsageShaderRead) != 0 &&
            cand.width >= 64 && cand.height >= 64) {
          guest_depth_mtl = cand;
        }
      }
      used_guest_depth = (guest_depth_mtl != nil);
      if (used_guest_depth != impl_->logged_guest_depth) {
        impl_->logged_guest_depth = used_guest_depth;
        if (used_guest_depth) {
          XELOGI(
              "MetalMotionEstimator: real guest depth active ({}x{}, {})",
              uint32_t(guest_depth_mtl.width), uint32_t(guest_depth_mtl.height),
              guest_depth_reversed ? "reversed-Z" : "standard-Z");
        } else {
          XELOGI("MetalMotionEstimator: using synthetic static-HUD depth");
        }
      }

      UpsampleParams up{
          float(impl_->pyr_w[0]) / float(width),
          float(impl_->pyr_h[0]) / float(height),
          float(width) / float(impl_->pyr_w[0]),
          float(height) / float(impl_->pyr_h[0]),
          used_guest_depth ? 1u : 0u,
          guest_depth_reversed ? 1u : 0u,
          impl_->reactive_mask_enabled ? 1u : 0u,
          0u,
      };
      [enc setComputePipelineState:impl_->flow_upsample_pso];
      [enc setTexture:impl_->mv_lvl[0] atIndex:0];
      [enc setTexture:prev_tex atIndex:1];
      [enc setTexture:curr_tex atIndex:2];
      [enc setTexture:impl_->motion_tex atIndex:3];
      [enc setTexture:impl_->depth_tex atIndex:4];
      [enc setTexture:impl_->reactive_tex atIndex:5];
      [enc setTexture:(used_guest_depth ? guest_depth_mtl
                                        : impl_->dummy_depth_tex)
              atIndex:6];
      [enc setBytes:&up length:sizeof(up) atIndex:0];
      dispatch_2d(width, height);
    } else {
      [enc setComputePipelineState:impl_->flat_pso];
      [enc setTexture:impl_->motion_tex atIndex:0];
      [enc setTexture:impl_->depth_tex atIndex:1];
      [enc setTexture:impl_->reactive_tex atIndex:2];
      dispatch_2d(width, height);
    }
    [enc endEncoding];

    std::shared_ptr<SharedFeedback> fb = impl_->feedback;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> /*done*/) {
      float mad = *reinterpret_cast<const float*>(diff_buf.contents);
      if (mad > kSceneCutThreshold) {
        fb->next_scene_cut.store(true, std::memory_order_relaxed);
      }
    }];

    out.history_reset = pending_cut;
    out.has_motion = impl_->optical_flow_enabled;
    out.used_guest_depth = used_guest_depth;
    return true;
  }
}

}  // namespace metal
}  // namespace ui
}  // namespace xe
