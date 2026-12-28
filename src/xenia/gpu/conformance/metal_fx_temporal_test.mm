/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "third_party/catch/include/catch.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <utility>
#include <vector>

#include "xenia/base/logging.h"
#include "xenia/ui/metal/metal4_queue.h"
#include "xenia/ui/metal/metal_fx_temporal_scaler.h"
#include "xenia/ui/metal/metal_motion_estimator.h"

namespace {

NSString* const kTestSceneMSL = @R"MSL(
#include <metal_stdlib>
using namespace metal;

struct SceneParams {
  uint width;
  uint height;
  float t;
  float bg_vx;
  float bg_vy;
  float fg_vx;
  float fg_vy;
  uint solid_flash;
  uint depth_reversed;
  float jitter_x;
  float jitter_y;
  uint pattern_mode; // 0 = moving scene+HUD, 1 = high-freq diagonal stripes
};

kernel void render_temporal_test_scene(
    texture2d<float, access::write> dst [[texture(0)]],
    texture2d<float, access::write> dst_depth [[texture(1)]],
    constant SceneParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.width || gid.y >= p.height) return;
  if (p.solid_flash != 0) {
    dst.write(float4(1.0f, 1.0f, 1.0f, 1.0f), gid);
    dst_depth.write(float4(0.5f, 0.0f, 0.0f, 1.0f), gid);
    return;
  }

  // Geometry shifted by (+jitter_x, +jitter_y) pixels means pixel center gid
  // samples the underlying scene at (gid - jitter).
  float x = float(gid.x) - p.jitter_x;
  float y = float(gid.y) - p.jitter_y;

  if (p.pattern_mode == 1u) {
    // High-frequency slanted bars for empirical jitter-sign verification.
    float u = (x * 0.85f + y * 0.52f) * (1280.0f / float(p.width));
    float s = fract(u * 0.17f);
    float edge = smoothstep(0.42f, 0.58f, s);
    float3 rgb = mix(float3(0.10f, 0.15f, 0.22f), float3(0.92f, 0.88f, 0.80f), edge);
    dst.write(float4(rgb, 1.0f), gid);
    dst_depth.write(float4(0.6f, 0.0f, 0.0f, 1.0f), gid);
    return;
  }

  // Moving scene + static top-left HUD bar (never jittered).
  float lx_hud = float(gid.x);
  float ly_hud = float(gid.y);
  float box_x0 = 360.0f + p.fg_vx * p.t;
  float box_y0 = 220.0f + p.fg_vy * p.t;
  float3 rgb;
  float d_rev = 0.20f;
  if (lx_hud >= 40.0f && lx_hud < 240.0f && ly_hud >= 30.0f && ly_hud < 90.0f) {
    bool border = (lx_hud < 44.0f || lx_hud >= 236.0f ||
                   ly_hud < 34.0f || ly_hud >= 86.0f);
    bool bar = (fmod(lx_hud - 40.0f, 20.0f) < 10.0f) &&
               (ly_hud >= 50.0f && ly_hud < 70.0f);
    rgb = border ? float3(0.95f, 0.95f, 0.95f)
                 : (bar ? float3(0.20f, 0.85f, 0.35f)
                        : float3(0.12f, 0.14f, 0.18f));
    // Simulate a real Xbox 360 HUD rendered with z_write=false (depth = BG).
    d_rev = 0.20f;
  } else if (x >= box_x0 && x < box_x0 + 200.0f &&
             y >= box_y0 && y < box_y0 + 160.0f) {
    float fx = (x - box_x0) / 200.0f;
    float fy = (y - box_y0) / 160.0f;
    // Non-periodic multi-scale texture (macro gradient + mid rings + fine detail).
    float ring = 0.5f + 0.5f * sin(length(float2(fx - 0.35f, fy - 0.40f)) * 22.0f);
    float diag = 0.5f + 0.5f * cos((fx * 9.0f - fy * 7.0f) * 2.1f);
    rgb = float3(0.18f + 0.50f * fx + 0.25f * ring,
                 0.16f + 0.45f * fy + 0.25f * diag,
                 0.22f + 0.35f * (1.0f - fx) + 0.25f * ring * diag);
    d_rev = 0.80f;
  } else {
    float sx = x - p.bg_vx * p.t;
    float sy = y - p.bg_vy * p.t;
    // Non-periodic multi-frequency landscape pattern (no 28px exact alias).
    float macro_x = 0.5f + 0.5f * sin(sx * 0.013f + sy * 0.007f);
    float macro_y = 0.5f + 0.5f * cos(sy * 0.017f - sx * 0.005f);
    float mid = 0.5f + 0.5f * sin(sx * 0.053f) * cos(sy * 0.041f);
    float fine = 0.5f + 0.5f * sin(sx * 0.19f + sy * 0.13f);
    rgb = float3(0.10f + 0.38f * macro_x + 0.24f * mid + 0.16f * fine,
                 0.12f + 0.34f * macro_y + 0.22f * mid + 0.14f * fine,
                 0.16f + 0.30f * (1.0f - macro_x) + 0.20f * (1.0f - mid) + 0.14f * fine);
    d_rev = 0.20f;
  }
  dst.write(float4(clamp(rgb, 0.0f, 1.0f), 1.0f), gid);
  float d_out = (p.depth_reversed != 0) ? d_rev : (1.0f - d_rev);
  dst_depth.write(float4(d_out, 0.0f, 0.0f, 1.0f), gid);
}
)MSL";

struct SceneParams {
  uint32_t width;
  uint32_t height;
  float t;
  float bg_vx;
  float bg_vy;
  float fg_vx;
  float fg_vy;
  uint32_t solid_flash;
  uint32_t depth_reversed;
  float jitter_x;
  float jitter_y;
  uint32_t pattern_mode;
};

id<MTLComputePipelineState> BuildScenePipeline(id<MTLDevice> dev) {
  NSError* err = nil;
  id<MTLLibrary> lib = [dev newLibraryWithSource:kTestSceneMSL
                                         options:[[MTLCompileOptions alloc] init]
                                           error:&err];
  REQUIRE(lib != nil);
  id<MTLFunction> fn = [lib newFunctionWithName:@"render_temporal_test_scene"];
  REQUIRE(fn != nil);
  id<MTLComputePipelineState> pso =
      [dev newComputePipelineStateWithFunction:fn error:&err];
  REQUIRE(pso != nil);
  return pso;
}

id<MTLTexture> MakePrivateTex(id<MTLDevice> dev, MTLPixelFormat fmt, uint32_t w,
                              uint32_t h, MTLTextureUsage usage) {
  MTLTextureDescriptor* d =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                         width:w
                                                        height:h
                                                     mipmapped:NO];
  d.usage = usage;
  d.storageMode = MTLStorageModePrivate;
  return [dev newTextureWithDescriptor:d];
}

template <typename T>
std::vector<T> ReadbackTexture(id<MTLDevice> dev, id<MTLCommandQueue> q,
                               id<MTLTexture> tex, size_t elems_per_pixel) {
  const uint32_t w = uint32_t(tex.width);
  const uint32_t h = uint32_t(tex.height);
  const size_t row_bytes = size_t(w) * elems_per_pixel * sizeof(T);
  id<MTLBuffer> buf = [dev newBufferWithLength:row_bytes * h
                                       options:MTLResourceStorageModeShared];
  REQUIRE(buf != nil);
  id<MTLCommandBuffer> cb = [q commandBuffer];
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  [blit copyFromTexture:tex
             sourceSlice:0
             sourceLevel:0
            sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(w, h, 1)
                toBuffer:buf
       destinationOffset:0
  destinationBytesPerRow:row_bytes
destinationBytesPerImage:row_bytes * h];
  [blit endEncoding];
  [cb commit];
  [cb waitUntilCompleted];
  REQUIRE(cb.status == MTLCommandBufferStatusCompleted);
  std::vector<T> out(size_t(w) * h * elems_per_pixel);
  std::memcpy(out.data(), buf.contents, out.size() * sizeof(T));
  return out;
}

float HalfToFloat(uint16_t h) {
  uint32_t sign = (uint32_t(h & 0x8000u)) << 16;
  uint32_t exp = (h >> 10) & 0x1Fu;
  uint32_t mant = h & 0x03FFu;
  uint32_t f;
  if (exp == 0) {
    if (mant == 0) {
      f = sign;
    } else {
      exp = 1;
      while ((mant & 0x0400u) == 0) {
        mant <<= 1;
        --exp;
      }
      mant &= 0x03FFu;
      f = sign | ((exp + 112) << 23) | (mant << 13);
    }
  } else if (exp == 31) {
    f = sign | 0x7F800000u | (mant << 13);
  } else {
    f = sign | ((exp + 112) << 23) | (mant << 13);
  }
  float out;
  std::memcpy(&out, &f, sizeof(out));
  return out;
}

}  // namespace

TEST_CASE("MetalMotionEstimator tracks moving objects, locks static HUD, and detects scene cuts",
          "[metal][metalfx_motion]") {
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) {
      WARN("No Metal device available");
      return;
    }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLComputePipelineState> scene_pso = BuildScenePipeline(dev);

    const uint32_t w = 1280, h = 720;
    id<MTLTexture> color_tex = MakePrivateTex(
        dev, MTLPixelFormatRGBA8Unorm, w, h,
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> depth_tex = MakePrivateTex(
        dev, MTLPixelFormatR32Float, w, h,
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    xe::ui::metal::MetalMotionEstimator est(
        (__bridge void*)dev);
    xe::ui::metal::MetalMotionEstimator::Output out;

    // Frame 0 (prime), Frame 1 (motion), Frame 2 (motion), Frame 3 (flash cut),
    // Frame 4 (should receive history_reset == true).
    const float bg_vx = 4.0f, bg_vy = 2.0f;
    const float fg_vx = 10.0f, fg_vy = -4.0f;
    for (int f = 0; f < 5; ++f) {
      id<MTLCommandBuffer> cb = [q commandBuffer];
      SceneParams sp{w, h, float(f), bg_vx, bg_vy, fg_vx, fg_vy,
                     (f == 3) ? 1u : 0u, 1u, 0.0f, 0.0f, 0u};
      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:scene_pso];
      [enc setTexture:color_tex atIndex:0];
      [enc setTexture:depth_tex atIndex:1];
      [enc setBytes:&sp length:sizeof(sp) atIndex:0];
      [enc dispatchThreadgroups:MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1)
          threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
      [enc endEncoding];

      REQUIRE(est.EncodeEstimate((__bridge void*)cb, (__bridge void*)color_tex,
                                 w, h, false, out, (__bridge void*)depth_tex,
                                 true));
      [cb commit];
      [cb waitUntilCompleted];
      REQUIRE(cb.status == MTLCommandBufferStatusCompleted);

      if (f == 0) {
        CHECK(out.history_reset == true);
        CHECK(out.has_motion == false);
      } else if (f == 2) {
        CHECK(out.history_reset == false);
        CHECK(out.has_motion == true);
        CHECK(out.used_guest_depth == true);

        // Readback motion, depth, and reactive mask on steady moving frame 2.
        auto mv = ReadbackTexture<uint16_t>(
            dev, q, (__bridge id<MTLTexture>)out.motion_texture, 2);
        auto dp = ReadbackTexture<float>(
            dev, q, (__bridge id<MTLTexture>)out.depth_texture, 1);
        auto rx = ReadbackTexture<uint8_t>(
            dev, q, (__bridge id<MTLTexture>)out.reactive_mask_texture, 1);

        // 1) Static HUD interior (x=140, y=60): mv ~ (0,0), depth >= 0.95.
        size_t hud_idx = size_t(60) * w + 140;
        CHECK(std::fabs(HalfToFloat(mv[hud_idx * 2 + 0])) < 0.25f);
        CHECK(std::fabs(HalfToFloat(mv[hud_idx * 2 + 1])) < 0.25f);
        CHECK(dp[hud_idx] >= 0.94f);
        CHECK(rx[hud_idx] < 10);

        // 2) Moving FG box interior (x=360+20+100=480, y=220-8+80=292):
        //    prev - curr should be ~ (-fg_vx, -fg_vy) = (-10, +4), depth ~ 0.80.
        size_t fg_idx = size_t(292) * w + 480;
        float fg_mx = HalfToFloat(mv[fg_idx * 2 + 0]);
        float fg_my = HalfToFloat(mv[fg_idx * 2 + 1]);
        size_t bg_idx = size_t(500) * w + 900;
        float bg_mx = HalfToFloat(mv[bg_idx * 2 + 0]);
        float bg_my = HalfToFloat(mv[bg_idx * 2 + 1]);
        XELOGI("Motion probe: FG=({:.2f},{:.2f}) exp=({:.2f},{:.2f}) | BG=({:.2f},{:.2f}) exp=({:.2f},{:.2f})",
               fg_mx, fg_my, -fg_vx, -fg_vy, bg_mx, bg_my, -bg_vx, -bg_vy);
        CHECK(std::fabs(fg_mx - (-fg_vx)) < 1.25f);
        CHECK(std::fabs(fg_my - (-fg_vy)) < 1.25f);
        CHECK(std::fabs(dp[fg_idx] - 0.80f) < 0.05f);
        CHECK(rx[fg_idx] < 32);

        // 3) Moving BG interior (x=900, y=500):
        //    prev - curr should be ~ (-bg_vx, -bg_vy) = (-4, -2), depth ~ 0.20.
        CHECK(std::fabs(bg_mx - (-bg_vx)) < 1.25f);
        CHECK(std::fabs(bg_my - (-bg_vy)) < 1.25f);
        CHECK(std::fabs(dp[bg_idx] - 0.20f) < 0.05f);
      } else if (f == 4) {
        // Frame 3 was a full-white flash cut; async feedback resets Frame 4.
        CHECK(out.history_reset == true);
      }
    }
  }
}

TEST_CASE("MetalFxTemporalScaler runs 1x, 2x, 3x, and >3x clamped cleanly with caching",
          "[metal][metalfx_temporal]") {
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev || !xe::ui::metal::MetalFxTemporalScaler::IsSupported(
                    (__bridge void*)dev)) {
      WARN("MTLFXTemporalScaler not supported on this device");
      return;
    }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLComputePipelineState> scene_pso = BuildScenePipeline(dev);

    const uint32_t in_w = 1280, in_h = 720;
    id<MTLTexture> color_tex = MakePrivateTex(
        dev, MTLPixelFormatRGBA8Unorm, in_w, in_h,
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> depth_tex = MakePrivateTex(
        dev, MTLPixelFormatR32Float, in_w, in_h,
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    xe::ui::metal::MetalMotionEstimator motion((__bridge void*)dev);
    xe::ui::metal::MetalFxTemporalScaler scaler((__bridge void*)dev, &motion);

    const std::pair<uint32_t, uint32_t> targets[] = {
        {1280, 720},   // 1x Native Temporal AA
        {2560, 1440},  // 2x Temporal Upscale
        {3840, 2160},  // 3x Temporal Upscale
        {5120, 2880},  // 4x -> clamps cleanly to maxScale
    };
    for (const auto& [req_w, req_h] : targets) {
      void* out_tex = nullptr;
      uint32_t out_w = 0, out_h = 0;
      for (int f = 0; f < 4; ++f) {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        SceneParams sp{in_w, in_h, float(f), 3.0f, 1.0f, 8.0f, -3.0f,
                       0u, 1u, 0.0f, 0.0f, 0u};
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:scene_pso];
        [enc setTexture:color_tex atIndex:0];
        [enc setTexture:depth_tex atIndex:1];
        [enc setBytes:&sp length:sizeof(sp) atIndex:0];
        [enc dispatchThreadgroups:MTLSizeMake((in_w + 15) / 16,
                                              (in_h + 15) / 16, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];

        REQUIRE(scaler.EncodeStep((__bridge void*)cb, (__bridge void*)color_tex,
                                  in_w, in_h, req_w, req_h,
                                  (__bridge void*)depth_tex, true, 0.0f, 0.0f,
                                  f == 0, out_tex, out_w, out_h));
        [cb commit];
        [cb waitUntilCompleted];
        REQUIRE(cb.status == MTLCommandBufferStatusCompleted);
        REQUIRE(out_tex != nullptr);
        CHECK(out_w >= in_w);
        CHECK(out_h >= in_h);
        CHECK(out_w <= req_w);
        CHECK(out_h <= req_h);
      }
      // Duplicate-present cache check.
      void* cached_tex = nullptr;
      uint32_t cached_w = 0, cached_h = 0;
      REQUIRE(scaler.GetCachedOutput(in_w, in_h, req_w, req_h, cached_tex,
                                     cached_w, cached_h));
      CHECK(cached_tex == out_tex);
      CHECK(cached_w == out_w);
      CHECK(cached_h == out_h);
    }
  }
}

TEST_CASE("MetalFxTemporalScaler jitter sign empirically improves reconstruction",
          "[metal][metalfx_jitter]") {
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev || !xe::ui::metal::MetalFxTemporalScaler::IsSupported(
                    (__bridge void*)dev)) {
      WARN("MTLFXTemporalScaler not supported on this device");
      return;
    }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLComputePipelineState> scene_pso = BuildScenePipeline(dev);

    const uint32_t in_w = 640, in_h = 360;
    const uint32_t out_w = 1280, out_h = 720;
    id<MTLTexture> color_tex = MakePrivateTex(
        dev, MTLPixelFormatRGBA8Unorm, in_w, in_h,
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> depth_tex = MakePrivateTex(
        dev, MTLPixelFormatR32Float, in_w, in_h,
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> ref_tex = MakePrivateTex(
        dev, MTLPixelFormatRGBA8Unorm, out_w, out_h,
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> ref_depth = MakePrivateTex(
        dev, MTLPixelFormatR32Float, out_w, out_h,
        MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    // Render 2x native ground-truth reference pattern.
    {
      id<MTLCommandBuffer> cb = [q commandBuffer];
      SceneParams sp{out_w, out_h, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f,
                     0u, 1u, 0.0f, 0.0f, 1u};
      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:scene_pso];
      [enc setTexture:ref_tex atIndex:0];
      [enc setTexture:ref_depth atIndex:1];
      [enc setBytes:&sp length:sizeof(sp) atIndex:0];
      [enc dispatchThreadgroups:MTLSizeMake((out_w + 15) / 16,
                                            (out_h + 15) / 16, 1)
          threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
      [enc endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      REQUIRE(cb.status == MTLCommandBufferStatusCompleted);
    }
    auto ref_px = ReadbackTexture<uint8_t>(dev, q, ref_tex, 4);

    static constexpr float kH2[8] = {
        0.0f, -0.25f, 0.25f, -0.375f, 0.125f, -0.125f, 0.375f, -0.4375f,
    };
    static constexpr float kH3[8] = {
        1.0f / 3.0f - 0.5f, 2.0f / 3.0f - 0.5f, 1.0f / 9.0f - 0.5f,
        4.0f / 9.0f - 0.5f, 7.0f / 9.0f - 0.5f, 2.0f / 9.0f - 0.5f,
        5.0f / 9.0f - 0.5f, 8.0f / 9.0f - 0.5f,
    };

    auto eval_sign = [&](float sign_mul) -> double {
      xe::ui::metal::MetalMotionEstimator motion((__bridge void*)dev);
      motion.SetOpticalFlowEnabled(false);  // Static scene -> exact 0 motion.
      xe::ui::metal::MetalFxTemporalScaler scaler((__bridge void*)dev, &motion);
      void* out_tex = nullptr;
      uint32_t ow = 0, oh = 0;
      for (int f = 0; f < 12; ++f) {
        float jx = kH2[f & 7];
        float jy = kH3[f & 7];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        SceneParams sp{in_w, in_h, 0.0f, 0.0f, 0.0f, 0.0f, 0.0f,
                       0u, 1u, jx, jy, 1u};
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:scene_pso];
        [enc setTexture:color_tex atIndex:0];
        [enc setTexture:depth_tex atIndex:1];
        [enc setBytes:&sp length:sizeof(sp) atIndex:0];
        [enc dispatchThreadgroups:MTLSizeMake((in_w + 15) / 16,
                                              (in_h + 15) / 16, 1)
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [enc endEncoding];
        REQUIRE(scaler.EncodeStep((__bridge void*)cb, (__bridge void*)color_tex,
                                  in_w, in_h, out_w, out_h,
                                  (__bridge void*)depth_tex, true,
                                  jx * sign_mul, jy * sign_mul, f == 0,
                                  out_tex, ow, oh));
        [cb commit];
        [cb waitUntilCompleted];
        REQUIRE(cb.status == MTLCommandBufferStatusCompleted);
      }
      // Convert RGB10A2 or RGBA8 output to normalized RGB via simple readback.
      id<MTLTexture> ot = (__bridge id<MTLTexture>)out_tex;
      auto raw = ReadbackTexture<uint32_t>(dev, q, ot, 1);
      const bool is_10bit = (ot.pixelFormat == MTLPixelFormatRGB10A2Unorm);
      double mse = 0.0;
      size_t count = 0;
      for (uint32_t y = 32; y < out_h - 32; ++y) {
        for (uint32_t x = 32; x < out_w - 32; ++x) {
          size_t idx = size_t(y) * out_w + x;
          uint32_t p = raw[idx];
          double r, g, b;
          if (is_10bit) {
            r = double(p & 0x3FFu) / 1023.0;
            g = double((p >> 10) & 0x3FFu) / 1023.0;
            b = double((p >> 20) & 0x3FFu) / 1023.0;
          } else {
            r = double(p & 0xFFu) / 255.0;
            g = double((p >> 8) & 0xFFu) / 255.0;
            b = double((p >> 16) & 0xFFu) / 255.0;
          }
          double rr = double(ref_px[idx * 4 + 0]) / 255.0;
          double rg = double(ref_px[idx * 4 + 1]) / 255.0;
          double rb = double(ref_px[idx * 4 + 2]) / 255.0;
          mse += (r - rr) * (r - rr) + (g - rg) * (g - rg) +
                 (b - rb) * (b - rb);
          ++count;
        }
      }
      return std::sqrt(mse / double(count * 3));
    };

    double rmse_pos = eval_sign(+1.0f);
    double rmse_neg = eval_sign(-1.0f);
    double rmse_zero = eval_sign(0.0f);
    XELOGI("MetalFxTemporal jitter sign RMSE: +1={:.5f}, -1={:.5f}, 0={:.5f}",
           rmse_pos, rmse_neg, rmse_zero);
    // Lock the empirically verified sign (-1): negated pixel offset aligns
    // shifted geometry back to the unjittered reference grid and beats both
    // the wrong sign (+1) and unjittered (0).
    CHECK(rmse_neg < rmse_pos);
    CHECK(rmse_neg < rmse_zero);
  }
}

// On a Metal 4 queue MetalFX encodes with Metal 4 itself, ordered by its fence:
// no frame here waits for the one before, so a missing wait shows.
TEST_CASE("MetalFX on a Metal 4 queue gives the pictures of a Metal 3 one",
          "[metal][metalfx_temporal][metal4]") {
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev || !xe::ui::metal::Metal4Supported(dev) ||
        !xe::ui::metal::MetalFxTemporalScaler::IsSupported(
            (__bridge void*)dev)) {
      WARN("Metal 4 MetalFX not supported on this device");
      return;
    }
    if (@available(macOS 26.0, *)) {
      id<MTLComputePipelineState> scene_pso = BuildScenePipeline(dev);
      const uint32_t w = 1280, h = 720;
      constexpr int kFrames = 12;
      auto run = [&](id<MTLCommandQueue> q) {
        const MTLTextureUsage usage =
            MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> color =
            MakePrivateTex(dev, MTLPixelFormatRGBA8Unorm, w, h, usage);
        id<MTLTexture> depth =
            MakePrivateTex(dev, MTLPixelFormatR32Float, w, h, usage);
        xe::ui::metal::MetalFxTemporalScaler scaler((__bridge void*)dev,
                                                    nullptr);
        void* scaled = nullptr;
        for (int f = 0; f < kFrames; ++f) {
          id<MTLCommandBuffer> cb = [q commandBuffer];
          SceneParams sp{w,     h,  float(f), 3.0f, 1.0f, 8.0f,
                         -3.0f, 0u, 1u,       0.0f, 0.0f, 0u};
          id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
          [enc setComputePipelineState:scene_pso];
          [enc setTexture:color atIndex:0];
          [enc setTexture:depth atIndex:1];
          [enc setBytes:&sp length:sizeof(sp) atIndex:0];
          [enc dispatchThreadgroups:MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1)
              threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
          [enc endEncoding];
          uint32_t out_w = 0, out_h = 0;
          REQUIRE(scaler.EncodeStep((__bridge void*)cb, (__bridge void*)color,
                                    w, h, 2560, 1440, (__bridge void*)depth,
                                    true, 0.0f, 0.0f, f == 0, scaled, out_w,
                                    out_h));
          [cb commit];
          if (f == kFrames - 1) {
            [cb waitUntilCompleted];
            REQUIRE(cb.status == MTLCommandBufferStatusCompleted);
          }
        }
        REQUIRE(scaled);
        return ReadbackTexture<uint32_t>(dev, q,
                                         (__bridge id<MTLTexture>)scaled, 1);
      };
      auto differing = [](const std::vector<uint32_t>& a,
                          const std::vector<uint32_t>& b) {
        REQUIRE(a.size() == b.size());
        size_t count = 0;
        for (size_t i = 0; i < a.size(); ++i) {
          count += a[i] != b[i];
        }
        return count;
      };
      const std::vector<uint32_t> metal3 = run([dev newCommandQueue]);
      id<MTLCommandQueue> queue4 = xe::ui::metal::NewMetal4Queue(dev);
      REQUIRE(queue4 != nil);
      REQUIRE(xe::ui::metal::Metal4FxCompiler([queue4 commandBuffer]) != nil);
      for (int i = 0; i < 4; ++i) {
        CHECK(differing(metal3, run(queue4)) == 0);
      }
    }
  }
}
