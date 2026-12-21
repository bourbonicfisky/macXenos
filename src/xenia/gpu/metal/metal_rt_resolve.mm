/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_render_target_cache.h"
#include "xenia/gpu/metal/metal_rt_internal.h"
#include "xenia/gpu/metal/metal_xenos_sample_positions.h"

#import <Metal/Metal.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <set>
#include <span>
#include <vector>

#include "xenia/base/logging.h"
#include "xenia/base/memory.h"
#include "xenia/gpu/edram_layout.h"
#include "xenia/gpu/metal/metal_command_processor.h"
#include "xenia/gpu/metal/metal_encode_stream.h"
#include "xenia/gpu/metal/metal_env_flags.h"
#include "xenia/gpu/metal/metal_strip_parent.h"
#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace metal {

bool MetalRenderTargetCache::ResolveSpanTouchesCurrentAttachments(
    uint32_t edram_base, uint32_t row_length_used, uint32_t rows,
    uint32_t pitch_tiles) const {
  resolve_touch_rectangles_scratch_.clear();
  GetResolveCopyRectanglesToDump(edram_base, row_length_used, rows, pitch_tiles,
                                 resolve_touch_rectangles_scratch_);
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  for (const ResolveCopyDumpRectangle& rect : resolve_touch_rectangles_scratch_) {
    if (!rect.render_target) {
      continue;
    }
    for (uint32_t i = 0; i <= xenos::kMaxColorRenderTargets; ++i) {
      if (accumulated[i] == rect.render_target) {
        return true;
      }
    }
  }
  return false;
}

void MetalRenderTargetCache::ResolvePresentableMsaaCopy(void* command_buffer) {
  MetalRenderTarget* rt = presentable_color_rt_;
  if (!command_buffer || !rt || rt->sample_count() <= 1 ||
      !rt->msaa_texture() || rt->texture() != presentable_color_target_) {
    return;
  }
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = (__bridge id<MTLTexture>)rt->msaa_texture();
  pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStoreAndMultisampleResolve;
  pass.colorAttachments[0].resolveTexture = (__bridge id<MTLTexture>)rt->texture();
  id<MTLRenderCommandEncoder> encoder =
      [(__bridge id<MTLCommandBuffer>)command_buffer
          renderCommandEncoderWithDescriptor:
              metal::MetalApplyXenosSamplePositions(pass)];
  encoder.label = @"rtcache:present-msaa-resolve";
  [encoder endEncoding];
}

void* MetalRenderTargetCache::GetResolveSourceTexture(
    uint32_t edram_base, uint32_t row_length_used, uint32_t rows,
    uint32_t pitch_tiles, bool is_depth, uint64_t* pixel_format_out) {
  resolve_dump_rectangles_.clear();
  GetResolveCopyRectanglesToDump(edram_base, row_length_used, rows, pitch_tiles,
                                 resolve_dump_rectangles_);
  // Ownership forensics (rides XE_METAL_PROBE_RESOLVE, any value): the span
  // and EVERY owner rect, not just the dominant — the transferless 2x->1x
  // ownership flip hides in this list.
  if (GetMetalEnvFlags().probe_resolve) {
    XELOGW(
        "MetalOwners @draw {}: span base={} rowlen={} rows={} pitch={} depth={}",
        command_processor_.trace_draw_index(), edram_base, row_length_used,
        rows, pitch_tiles, is_depth);
    for (const ResolveCopyDumpRectangle& rect : resolve_dump_rectangles_) {
      auto* rt = static_cast<MetalRenderTarget*>(rect.render_target);
      XELOGW("MetalOwners   rows[{}+{}] owner={}", rect.row_first, rect.rows,
             rt ? rt->key().GetDebugName().c_str() : "(null)");
    }
  }
  // The span can be owned piecewise; pick the DOMINANT owner (most tiles) —
  // e.g. a 64-tile quarter-scene resolve whose first 4 tiles belong to a tiny
  // R32Float exposure RT must not take its snapshot format from the sliver.
  MetalRenderTarget* best = nullptr;
  uint32_t best_tiles = 0;
  for (const ResolveCopyDumpRectangle& rect : resolve_dump_rectangles_) {
    auto* rt = static_cast<MetalRenderTarget*>(rect.render_target);
    if (!rt || rt->key().is_depth != uint32_t(is_depth)) {
      continue;
    }
    uint32_t tiles = rect.rows * row_length_used;
    if (tiles > best_tiles) {
      best_tiles = tiles;
      best = rt;
    }
  }
  if (!best) {
    return nullptr;
  }
  if (pixel_format_out) {
    *pixel_format_out = best->pixel_format();
  }
  return best->texture();
}

bool MetalRenderTargetCache::ResolveDepthToSnapshot(
    const void* command_buffer, uint32_t span_base, uint32_t row_length_used,
    uint32_t rows, uint32_t span_pitch, uint32_t span_msaa_samples,
    bool is_float24, void* dest_snapshot, uint32_t width, uint32_t height,
    uint32_t dest_y_offset) {
  if (!command_buffer || !dest_snapshot) {
    return false;
  }
  // The span can be owned PIECEWISE by several render targets; convert each
  // owner's rectangle from its texture.
  resolve_dump_rectangles_.clear();
  GetResolveCopyRectanglesToDump(span_base, row_length_used, rows, span_pitch,
                                 resolve_dump_rectangles_);
  if (resolve_dump_rectangles_.empty()) {
    return false;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!resolve_c2f_pipeline_) {
    NSString* src = @R"METAL(
      #include <metal_stdlib>
      using namespace metal;
      struct Params {
        uint src_base; uint src_pitch; uint span_base; uint span_pitch;
        uint y_offset; uint is_float24; uint shifts; uint pad1;
      };
      // shifts: src_x | src_y<<4 | span_x<<8 | span_y<<12 (sample->pixel).
      static uint2 xe_span_sample(uint2 dp, uint y_offset, uint shifts) {
        return uint2(dp.x << ((shifts >> 8) & 15u),
                     (dp.y - y_offset) << ((shifts >> 12) & 15u));
      }
      static uint2 xe_src_pixel(uint sl, uint src_pitch, uint2 ds,
                                uint shifts) {
        uint2 ss = uint2((sl % src_pitch) * 80u + (ds.x % 80u),
                         (sl / src_pitch) * 16u + (ds.y % 16u));
        return uint2(ss.x >> (shifts & 15u), ss.y >> ((shifts >> 4) & 15u));
      }
      struct VOut { float4 pos [[position]]; };
      vertex VOut xe_c2f_vs(uint vid [[vertex_id]]) {
        VOut o;
        float2 t = float2(float((vid << 1) & 2), float(vid & 2));
        o.pos = float4(t * 2.0 - 1.0, 0.0, 1.0);
        return o;
      }
      static float xe_f20e4_to_f32(uint f24) {
        f24 &= 0xFFFFFFu;
        if (f24 == 0u) return 0.0;
        uint mantissa = f24 & 0xFFFFFu;
        uint exponent = f24 >> 20;
        if (exponent == 0u) {
          uint lzcnt = clz(mantissa) - (32u - 21u);
          exponent = uint(1 - int(lzcnt));
          mantissa = (mantissa << lzcnt) & 0xFFFFFu;
        }
        return as_type<float>(((exponent + 112u) << 23) | (mantissa << 3));
      }
      fragment float xe_c2f_fs(VOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               constant Params& p [[buffer(0)]]) {
        uint2 dp = uint2(in.pos.xy);
        uint2 ds = xe_span_sample(dp, p.y_offset, p.shifts);
        uint tile = p.span_base + (ds.y / 16u) * p.span_pitch + (ds.x / 80u);
        uint sl = tile - p.src_base;
        // Depth EDRAM 40-column swap: the word for this span sample is in
        // the other 40-column half of the tile.
        uint2 dsw = uint2((ds.x / 80u) * 80u +
                              ((ds.x % 80u) < 40u ? (ds.x % 80u) + 40u
                                                  : (ds.x % 80u) - 40u),
                          ds.y);
        uint2 sp = xe_src_pixel(sl, p.src_pitch, dsw, p.shifts);
        float4 c = src.read(sp, 0);
        uint bits = uint(round(c.b * 255.0)) | (uint(round(c.g * 255.0)) << 8) |
                    (uint(round(c.r * 255.0)) << 16) |
                    (uint(round(c.a * 255.0)) << 24);
        uint d24 = bits >> 8;
        // Canonical unorm24 decode (see XeUNorm24To32).
        return p.is_float24 != 0u
                   ? xe_f20e4_to_f32(d24)
                   : float(d24 + (d24 >> 23)) * (1.0 / 16777216.0);
      }
      fragment float xe_d2f_fs(VOut in [[stage_in]],
                               depth2d<float> src [[texture(0)]],
                               constant Params& p [[buffer(0)]]) {
        uint2 dp = uint2(in.pos.xy);
        uint2 ds = xe_span_sample(dp, p.y_offset, p.shifts);
        uint tile = p.span_base + (ds.y / 16u) * p.span_pitch + (ds.x / 80u);
        uint sl = tile - p.src_base;
        uint2 sp = xe_src_pixel(sl, p.src_pitch, ds, p.shifts);
        float host_depth = src.read(sp);
        // The depth attachment stores the full float24 guest [0,2) domain in
        // host [0,1]. Resolve snapshots are guest-visible numeric textures, so
        // undo that attachment encoding just like the canonical resolve path.
        return p.is_float24 != 0u ? host_depth * 2.0f : host_depth;
      }
    )METAL";
    NSError* err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil
                                                error:&err];
    if (!lib) {
      XELOGE("MetalRenderTargetCache: resolve library failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return false;
    }
    auto make_pipeline = [&](NSString* fs_name) -> void* {
      MTLRenderPipelineDescriptor* d =
          [[MTLRenderPipelineDescriptor alloc] init];
      d.vertexFunction = [lib newFunctionWithName:@"xe_c2f_vs"];
      d.fragmentFunction = [lib newFunctionWithName:fs_name];
      d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
      NSError* perr = nil;
      id<MTLRenderPipelineState> ps =
          [device newRenderPipelineStateWithDescriptor:d error:&perr];
      if (!ps) {
        XELOGE("MetalRenderTargetCache: resolve pipeline {} failed: {}",
               fs_name.UTF8String,
               perr ? perr.localizedDescription.UTF8String : "?");
        return nullptr;
      }
      return (__bridge_retained void*)ps;
    };
    resolve_c2f_pipeline_ = make_pipeline(@"xe_c2f_fs");
    resolve_d2f_pipeline_ = make_pipeline(@"xe_d2f_fs");
  }
  if (!resolve_c2f_pipeline_ || !resolve_d2f_pipeline_) {
    return false;
  }
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = (__bridge id<MTLTexture>)dest_snapshot;
  pass.colorAttachments[0].slice = 0;
  pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc =
      [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  enc.label = @"rtcache:resolve-depth-snapshot";
  bool any = false;
  for (const ResolveCopyDumpRectangle& rect : resolve_dump_rectangles_) {
    auto* owner = static_cast<MetalRenderTarget*>(rect.render_target);
    if (!owner) {
      continue;
    }
    bool owner_is_depth = owner->key().is_depth != 0;
    if (!owner_is_depth && owner->pixel_format() != kColorFormat) {
      continue;  // Raw-bits decode only understands 32bpp color for now.
    }
    // The rect's tile rows within the span -> destination pixel rows (span
    // sample rows >> span y-shift).
    uint32_t oxs, oys, pxs, pys;
    GetMsaaShifts(uint32_t(owner->key().msaa_samples), oxs, oys);
    // Owner shifts govern both sides (aliased single-sample textures; see the
    // color resolve).
    pxs = oxs;
    pys = oys;
    (void)span_msaa_samples;
    uint32_t y0 = (rect.row_first * 16) >> pys;
    if (y0 >= height) {
      continue;
    }
    uint32_t h = std::min((rect.rows * 16) >> pys, height - y0);
    struct Params {
      uint32_t src_base, src_pitch, span_base, span_pitch;
      uint32_t y_offset, is_float24, shifts, pad1;
    } params{owner->key().base_tiles, owner->key().GetPitchTiles(),
             span_base,               span_pitch,
             dest_y_offset,           uint32_t(is_float24),
             oxs | (oys << 4) | (pxs << 8) | (pys << 12), 0};
    [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)(
                                    owner_is_depth ? resolve_d2f_pipeline_
                                                   : resolve_c2f_pipeline_)];
    MTLViewport vp{0.0, double(dest_y_offset + y0), double(width), double(h),
                   0.0, 1.0};
    [enc setViewport:vp];
    // Viewports don't clip (the fullscreen triangle overflows 2x); scissor
    // does — without it each rect would stomp the rows below it.
    id<MTLTexture> dest_tex = (__bridge id<MTLTexture>)dest_snapshot;
    uint32_t sy = std::min<uint32_t>(dest_y_offset + y0,
                                     uint32_t(dest_tex.height));
    uint32_t sh =
        std::min<uint32_t>(h, uint32_t(dest_tex.height) - sy);
    if (!sh) {
      continue;
    }
    [enc setScissorRect:MTLScissorRect{0, sy,
                                       std::min<NSUInteger>(width,
                                                            dest_tex.width),
                                       sh}];
    [enc setFragmentTexture:(__bridge id<MTLTexture>)owner->texture()
                    atIndex:0];
    [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    any = true;
    static uint32_t s_logs = 0;
    if (s_logs++ < 16) {
      XELOGI(
          "MetalRenderTargetCache: depth resolve rect rows[{}+{}] from {}",
          rect.row_first, rect.rows, owner->key().GetDebugName());
    }
  }
  [enc endEncoding];
  return any;
}

bool MetalRenderTargetCache::ResolveColorToSnapshot(
    const void* command_buffer, uint32_t span_base, uint32_t row_length_used,
    uint32_t rows, uint32_t span_pitch, uint32_t span_msaa_samples,
    void* dest_snapshot, uint64_t dest_pixel_format, uint32_t width,
    uint32_t height, uint32_t dest_y_offset, float exp_bias_scale,
    uint32_t dest_int_bits) {
  if (!command_buffer || !dest_snapshot) {
    return false;
  }
  resolve_dump_rectangles_.clear();
  GetResolveCopyRectanglesToDump(span_base, row_length_used, rows, span_pitch,
                                 resolve_dump_rectangles_);
  if (resolve_dump_rectangles_.empty()) {
    return false;
  }
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLTexture> dest_tex = (__bridge id<MTLTexture>)dest_snapshot;
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  // One sampling pass per owner rect instead of per-tile blits: hundreds of
  // copyFromTexture calls each created a driver texture view — the #2 cost
  // center in gameplay profiles (after the shared-memory memcmp).
  if (!resolve_copy_library_) {
    NSString* src = @R"METAL(
      #include <metal_stdlib>
      using namespace metal;
      struct Params {
        uint src_base; uint src_pitch; uint span_base; uint span_pitch;
        uint start_tiles; uint end_tiles; uint y_offset; uint shifts;
        uint tile_w; float exp_bias_scale; uint dest_int_bits; uint pad3;
      };
      struct VOut { float4 pos [[position]]; };
      vertex VOut xe_rcp_vs(uint vid [[vertex_id]]) {
        VOut o;
        float2 t = float2(float((vid << 1) & 2), float(vid & 2));
        o.pos = float4(t * 2.0 - 1.0, 0.0, 1.0);
        return o;
      }
      // shifts: dst_x | dst_y<<4 | src_x<<8 | src_y<<12 (sample->pixel).
      fragment float4 xe_rcp_fs(VOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                constant Params& p [[buffer(0)]]) {
        uint2 dp = uint2(in.pos.xy);
        uint2 ds = uint2(dp.x << (p.shifts & 15u),
                         (dp.y - p.y_offset) << ((p.shifts >> 4) & 15u));
        uint col = ds.x / p.tile_w;
        // Past the span's tile row width: would alias into the NEXT tile row.
        if (col >= p.span_pitch) {
          discard_fragment();
        }
        uint tile = p.span_base + (ds.y / 16u) * p.span_pitch + col;
        if (tile < p.start_tiles || tile >= p.end_tiles) {
          discard_fragment();
        }
        uint sl = tile - p.src_base;
        uint2 ss = uint2((sl % p.src_pitch) * p.tile_w + (ds.x % p.tile_w),
                         (sl / p.src_pitch) * 16u + (ds.y % 16u));
        uint2 sp = uint2(ss.x >> ((p.shifts >> 8) & 15u),
                         ss.y >> ((p.shifts >> 12) & 15u));
        // Owner texture bounds (partial edge tiles).
        if (sp.x >= src.get_width() || sp.y >= src.get_height()) {
          discard_fragment();
        }
        float4 v = src.read(sp, 0) * p.exp_bias_scale;
        // Integer-number-format destination in a float snapshot: see
        // CanonicalResolveParams::dest_int_bits.
        if (p.dest_int_bits != 0u) {
          uint4 bits =
              (uint4(p.dest_int_bits) >> uint4(0u, 8u, 16u, 24u)) & 0xFFu;
          v /= max(exp2(float4(bits)) - 1.0, 1.0);
        }
        return v;
      }
    )METAL";
    NSError* err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil
                                                error:&err];
    if (!lib) {
      XELOGE("MetalRenderTargetCache: resolve-copy library failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return false;
    }
    resolve_copy_library_ = (__bridge_retained void*)lib;
  }
  id<MTLRenderPipelineState> pipeline = nil;
  {
    auto it = resolve_copy_pipelines_.find(dest_pixel_format);
    if (it == resolve_copy_pipelines_.end()) {
      id<MTLLibrary> lib = (__bridge id<MTLLibrary>)resolve_copy_library_;
      NSError* err = nil;
      MTLRenderPipelineDescriptor* d =
          [[MTLRenderPipelineDescriptor alloc] init];
      d.vertexFunction = [lib newFunctionWithName:@"xe_rcp_vs"];
      d.fragmentFunction = [lib newFunctionWithName:@"xe_rcp_fs"];
      d.colorAttachments[0].pixelFormat = (MTLPixelFormat)dest_pixel_format;
      id<MTLRenderPipelineState> ps =
          [device newRenderPipelineStateWithDescriptor:d error:&err];
      if (!ps) {
        XELOGE("MetalRenderTargetCache: resolve-copy pipeline {} failed: {}",
               dest_pixel_format,
               err ? err.localizedDescription.UTF8String : "?");
      }
      it = resolve_copy_pipelines_
               .emplace(dest_pixel_format,
                        ps ? (__bridge_retained void*)ps : nullptr)
               .first;
    }
    pipeline = (__bridge id<MTLRenderPipelineState>)it->second;
  }
  if (!pipeline) {
    return false;
  }
  bool any = false;
  for (const ResolveCopyDumpRectangle& rect : resolve_dump_rectangles_) {
    auto* owner = static_cast<MetalRenderTarget*>(rect.render_target);
    if (!owner || owner->key().is_depth) {
      continue;
    }
    // Metal performs the numeric color conversion when the sampled float4 is
    // written to the destination attachment. These are the host containers
    // used by Xenos color RTs and resolve destinations; in particular, Red
    // Dead resolves RGBA16F HDR EDRAM into its RGBA8 frontbuffer here.
    auto numeric_color_format = [](uint64_t format) {
      return format == kColorFormat ||
             format == uint64_t(MTLPixelFormatR32Float) ||
             format == uint64_t(MTLPixelFormatRG16Float) ||
             format == uint64_t(MTLPixelFormatRGBA16Float) ||
             format == uint64_t(MTLPixelFormatRGB10A2Unorm);
    };
    if (!numeric_color_format(owner->pixel_format()) ||
        !numeric_color_format(dest_pixel_format)) {
      static uint32_t s_skip_convert_logs = 0;
      if (s_skip_convert_logs++ < 8) {
        XELOGW(
            "MetalRenderTargetCache: SKIP color resolve owner fmt {} -> dest "
            "fmt {} (unsupported conversion)",
            owner->pixel_format(), dest_pixel_format);
      }
      continue;
    }
    uint32_t owner_base = owner->key().base_tiles;
    uint32_t owner_pitch = owner->key().GetPitchTiles();
    uint32_t tile_w = owner->key().Is64bpp() ? 40 : 80;
    // Owner shifts govern BOTH sides of the mapping: our textures are aliased
    // single-sample, so an MSAA surface already stores one texel per resolved
    // pixel — a guest 2x->1x resolve is a 1:1 pixel copy in our model. (The
    // declared span msaa can differ from the owner's; the physical layout is
    // the owner's.)
    uint32_t oxs, oys;
    GetMsaaShifts(uint32_t(owner->key().msaa_samples), oxs, oys);
    (void)span_msaa_samples;
    static uint32_t s_owner_logs = 0;
    if (s_owner_logs++ < 12) {
      XELOGI("MetalRenderTargetCache: color resolve owner {} rt={:X} rows[{}+{}]",
             owner->key().GetDebugName(), uintptr_t(owner->texture()),
             rect.row_first, rect.rows);
    }
    struct Params {
      uint32_t src_base, src_pitch, span_base, span_pitch;
      uint32_t start_tiles, end_tiles, y_offset, shifts;
      uint32_t tile_w;
      float exp_bias_scale;
      uint32_t dest_int_bits, pad3;
    } params{owner_base,
             owner_pitch,
             span_base,
             span_pitch,
             span_base + rect.row_first * span_pitch,
             span_base + (rect.row_first + rect.rows) * span_pitch,
             dest_y_offset,
             oxs | (oys << 4) | (oxs << 8) | (oys << 12),
             tile_w,
             exp_bias_scale,
             dest_int_bits,
             0};
    MTLRenderPassDescriptor* pass =
        [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = dest_tex;
    pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc =
        [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
    enc.label = @"rtcache:resolve-color-snapshot";
    [enc setRenderPipelineState:pipeline];
    // Scissor to this rect's destination rows (the tile-range discard handles
    // exact bounds; the scissor keeps other strips/padding untouched).
    uint32_t sy0 = dest_y_offset + ((rect.row_first * 16) >> oys);
    uint32_t sy1 = dest_y_offset + (((rect.row_first + rect.rows) * 16) >> oys);
    sy0 = std::min<uint32_t>(sy0, uint32_t(dest_tex.height));
    sy1 = std::min<uint32_t>(sy1, uint32_t(dest_tex.height));
    if (sy1 <= sy0) {
      [enc endEncoding];
      continue;
    }
    MTLScissorRect scissor;
    scissor.x = 0;
    scissor.width = dest_tex.width;
    scissor.y = sy0;
    scissor.height = sy1 - sy0;
    [enc setScissorRect:scissor];
    [enc setFragmentTexture:(__bridge id<MTLTexture>)owner->texture()
                    atIndex:0];
    [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    any = true;
  }
  return any;
}

bool MetalRenderTargetCache::TrySwapDirectColorResolveSnapshot(
    const void* command_buffer, uint32_t dest_base, uint32_t format,
    uint32_t source_x, uint32_t source_y, uint32_t sample_select,
    bool dest_swap, bool raw_copy, uint64_t dest_pixel_format, uint32_t width,
    uint32_t height, float exp_bias_scale, uint32_t dest_int_bits,
    bool fill_half_pixel_offset, void** snap_in_out) {
  static const int s_swap_override = [] {
    const char* v = std::getenv("XE_METAL_RESOLVE_SWAP_ZERO_COPY");
    if (!v || !v[0]) return -1;
    return (v[0] == '0' && !v[1]) ? 0 : 1;
  }();
  static const bool s_swap_swizzle = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RESOLVE_SWAP_SWIZZLE"), true);
  static const bool s_direct_resolve_blit_float = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_RESOLVE_BLIT_FLOAT"), true);
  static const bool s_direct_resolve_blit_hpo = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_RESOLVE_BLIT_HPO"), true);
  const uint32_t sx = draw_resolution_scale_x();
  const uint32_t sy = draw_resolution_scale_y();
  const bool enabled =
      s_swap_override >= 0 ? (s_swap_override != 0) : (sx > 1 || sy > 1);
  // Note: raw_copy == ResolveInfo::IsColorRawCopySafe() is TRUE when the
  // destination is bitwise identical to EDRAM (the ideal case for zero-copy
  // swap); it only alters shader behavior on R32Float + dest_swap (red-only).
  const bool dest_red_only_raw =
      raw_copy && dest_swap &&
      dest_pixel_format == uint64_t(MTLPixelFormatR32Float);
  if (!enabled || !snap_in_out || !*snap_in_out || !direct_color_source_ ||
      !direct_color_same_layout_ || direct_color_ms_ || dest_red_only_raw ||
      (dest_swap && !s_swap_swizzle) || exp_bias_scale != 1.0f ||
      dest_int_bits != 0u || source_x != 0u || source_y != 0u) {
    return false;
  }
  const xenos::ColorRenderTargetFormat storage_format =
      xenos::GetStorageColorFormat(xenos::ColorRenderTargetFormat(format));
  if (storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA) {
    // k_8_8_8_8_GAMMA resolves decode PWL gamma -> linear and cannot raw-swap.
    return false;
  }
  const bool swap_swizzle_fmt_ok =
      (storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8 &&
       dest_pixel_format == uint64_t(MTLPixelFormatRGBA8Unorm)) ||
      (storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10 &&
       dest_pixel_format == uint64_t(MTLPixelFormatRGB10A2Unorm));
  if (dest_swap && !swap_swizzle_fmt_ok) {
    return false;
  }
  const bool swap_fmt_ok =
      storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8 ||
      storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10 ||
      storage_format == xenos::ColorRenderTargetFormat::k_32_FLOAT ||
      storage_format == xenos::ColorRenderTargetFormat::k_32_32_FLOAT ||
      (s_direct_resolve_blit_float &&
       (storage_format == xenos::ColorRenderTargetFormat::k_16_16_FLOAT ||
        storage_format ==
            xenos::ColorRenderTargetFormat::k_16_16_16_16_FLOAT));
  if (direct_color_source_info_.rt_format != uint32_t(storage_format) ||
      !swap_fmt_ok) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(direct_color_source_);
  uint32_t fill_hpo = 0u;
  if (ResolveFillHpoEnabled() && (sx > 1 || sy > 1)) {
    if (fill_half_pixel_offset) {
      fill_hpo |= 3u;
    }
    if (PackFillHpoEnabled()) {
      fill_hpo |= target->half_pixel_offset_fill_axes();
    }
  }
  if ((fill_hpo & ~3u) != 0u ||
      (fill_hpo != 0u && (!s_direct_resolve_blit_hpo || !command_buffer))) {
    return false;
  }
  const uint32_t effective_sample_select =
      target->key().msaa_samples == xenos::MsaaSamples::k1X ? 0u
      : (IsHostMsaaDemoted(target->key().msaa_samples) ? 0u : sample_select);
  if (effective_sample_select != 0u) {
    return false;
  }
  const uint64_t snap_key =
      (uint64_t(dest_base) << 1) |
      uint64_t(dest_pixel_format == uint64_t(MTLPixelFormatR32Float) ? 1 : 0);
  if (snapshot_strip_heights_.find(snap_key) != snapshot_strip_heights_.end()) {
    return false;
  }
  auto sit = resolve_snapshots_.find(snap_key);
  if (sit == resolve_snapshots_.end() || sit->second.texture != *snap_in_out) {
    return false;
  }
  id<MTLTexture> src_tex = (__bridge id<MTLTexture>)target->texture();
  id<MTLTexture> dst_tex = (__bridge id<MTLTexture>)sit->second.texture;
  const NSUInteger w_px = NSUInteger(width) * sx;
  const NSUInteger h_px = NSUInteger(height) * sy;
  if (!src_tex || !dst_tex || src_tex == dst_tex ||
      src_tex.pixelFormat != dst_tex.pixelFormat ||
      src_tex.usage != dst_tex.usage ||
      src_tex.sampleCount != 1 || dst_tex.sampleCount != 1 ||
      src_tex.width != w_px || src_tex.height != h_px ||
      dst_tex.width != w_px || dst_tex.height != h_px) {
    return false;
  }
  if (!target->array_view()) {
    id<MTLTexture> av = [src_tex
        newTextureViewWithPixelFormat:src_tex.pixelFormat
                          textureType:MTLTextureType2DArray
                               levels:NSMakeRange(0, 1)
                               slices:NSMakeRange(0, 1)];
    if (!av) {
      return false;
    }
    target->set_array_view((__bridge_retained void*)av);
  }
  if (!sit->second.view_2d) {
    id<MTLTexture> v2d = [dst_tex
        newTextureViewWithPixelFormat:dst_tex.pixelFormat
                          textureType:MTLTextureType2D
                               levels:NSMakeRange(0, 1)
                               slices:NSMakeRange(0, 1)];
    if (!v2d) {
      return false;
    }
    sit->second.view_2d = (__bridge_retained void*)v2d;
  }
  if (snapshot_retire_callback_) {
    snapshot_retire_callback_(sit->second.texture);
    if (sit->second.bgra_view) {
      snapshot_retire_callback_(sit->second.bgra_view);
    }
  }
  if (sit->second.bgra_view) {
    deferred_texture_releases_.emplace_back(
        MetalCommandProcessor::S7TagsOff()
            ? 0
            : command_processor_.CurrentEncodingSubmission(),
        sit->second.bgra_view);
    sit->second.bgra_view = nullptr;
  }
  void* old_snap_tex = sit->second.texture;
  void* old_target_tex = target->texture();
  target->SwapTexturePair(sit->second.view_2d, sit->second.texture);
  if (old_snap_tex != sit->second.texture) {
    snapshot_key_by_texture_.erase(old_snap_tex);
    snapshot_key_by_texture_[sit->second.texture] = snap_key;
  }
  if (presentable_color_rt_ == target ||
      presentable_color_target_ == old_target_tex) {
    presentable_color_target_ = target->texture();
  }
  if (fill_hpo != 0u) {
    const NSUInteger skip_x = (fill_hpo & 1u) != 0u ? (sx >> 1u) : 0u;
    const NSUInteger skip_y = (fill_hpo & 2u) != 0u ? (sy >> 1u) : 0u;
    if ((skip_x > 0u || skip_y > 0u) && skip_x < w_px && skip_y < h_px) {
      // Fill origin subpixels [0, scale>>1) from (skip_x, skip_y) using
      // strictly disjoint read and write rects in one blit encoder.
      id<MTLTexture> swapped_tex = (__bridge id<MTLTexture>)sit->second.texture;
      id<MTLCommandBuffer> cmd = (__bridge id<MTLCommandBuffer>)command_buffer;
      id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
      blit.label = @"rtcache:direct-color-swap-hpo-edge-blit";
      for (NSUInteger c = 0; c < skip_x; ++c) {
        [blit copyFromTexture:swapped_tex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(skip_x, skip_y, 0)
                   sourceSize:MTLSizeMake(1, h_px - skip_y, 1)
                    toTexture:swapped_tex
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(c, skip_y, 0)];
      }
      for (NSUInteger r = 0; r < skip_y; ++r) {
        [blit copyFromTexture:swapped_tex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(skip_x, skip_y, 0)
                   sourceSize:MTLSizeMake(w_px - skip_x, 1, 1)
                    toTexture:swapped_tex
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(skip_x, r, 0)];
      }
      for (NSUInteger r = 0; r < skip_y; ++r) {
        for (NSUInteger c = 0; c < skip_x; ++c) {
          [blit copyFromTexture:swapped_tex
                    sourceSlice:0
                    sourceLevel:0
                   sourceOrigin:MTLOriginMake(skip_x, skip_y, 0)
                     sourceSize:MTLSizeMake(1, 1, 1)
                      toTexture:swapped_tex
               destinationSlice:0
               destinationLevel:0
              destinationOrigin:MTLOriginMake(c, r, 0)];
        }
      }
      [blit endEncoding];
    }
  }
  sit->second.active_bgra_swizzle = dest_swap;
  if (dest_swap) {
    void* bgra = EnsureSnapshotBgraView(sit->second);
    if (!bgra) {
      sit->second.active_bgra_swizzle = false;
      *snap_in_out = sit->second.texture;
      return false;
    }
    *snap_in_out = bgra;
  } else {
    *snap_in_out = sit->second.texture;
  }
  static uint64_t s_swap_hits = 0;
  ++s_swap_hits;
  if (s_swap_hits <= 8 || (s_swap_hits & 1023) == 0) {
    XELOGI("MetalResolveZeroCopySwap: hits={} latest={:08X} {}x{} fmt={}",
           s_swap_hits, dest_base, width, height, uint32_t(storage_format));
  }
  return true;
}

bool MetalRenderTargetCache::ResolveCanonicalToSnapshot(
    const void* command_buffer, bool is_depth, uint32_t base_tiles,
    uint32_t pitch_tiles, uint32_t msaa_samples, uint32_t format,
    bool is_64bpp, uint32_t source_x, uint32_t source_y,
    uint32_t sample_select, bool dest_swap, bool raw_copy,
    void* dest_snapshot,
    uint64_t dest_pixel_format, uint32_t width, uint32_t height,
    uint32_t dest_y_offset, float exp_bias_scale,
    uint32_t dest_x_offset, uint32_t dest_int_bits,
    uint32_t depth_pass_direction, bool fill_half_pixel_offset) {
  xenos::ColorRenderTargetFormat storage_format =
      is_depth
          ? xenos::ColorRenderTargetFormat::k_8_8_8_8
          : xenos::GetStorageColorFormat(
                xenos::ColorRenderTargetFormat(format));
  if (!sample_edram_raster_enabled_ || !canonical_edram_ || !command_buffer ||
      !dest_snapshot || !width || !height ||
      (!is_depth && !IsCanonicalColorFormatSupported(storage_format)) ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  const uint64_t pipeline_key =
      dest_pixel_format | (uint64_t(is_depth) << 63u);
  auto found = canonical_resolve_pipelines_.find(pipeline_key);
  if (found == canonical_resolve_pipelines_.end()) {
    id<MTLLibrary> library =
        (__bridge id<MTLLibrary>)canonical_materialize_library_;
    MTLRenderPipelineDescriptor* descriptor =
        [[MTLRenderPipelineDescriptor alloc] init];
    descriptor.vertexFunction = [library newFunctionWithName:@"xe_color_vs"];
    descriptor.fragmentFunction = [library
        newFunctionWithName:is_depth ? @"resolve_canonical_depth_fs"
                                     : @"resolve_canonical_color_fs"];
    descriptor.colorAttachments[0].pixelFormat =
        (MTLPixelFormat)dest_pixel_format;
    NSError* error = nil;
    id<MTLRenderPipelineState> pipeline =
        [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (!pipeline) {
      XELOGE(
          "MetalRenderTargetCache: canonical {} resolve pipeline {} failed: "
          "{}",
          is_depth ? "depth" : "color", dest_pixel_format,
          error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    found = canonical_resolve_pipelines_
                .emplace(pipeline_key, (__bridge_retained void*)pipeline)
                .first;
  }
  id<MTLTexture> destination = (__bridge id<MTLTexture>)dest_snapshot;
  // The snapshot texture is at the draw resolution scale; the resolve's
  // offsets and extents are guest pixels.
  const uint32_t sx = draw_resolution_scale_x(), sy = draw_resolution_scale_y();
  const uint32_t guest_dest_width = uint32_t(destination.width) / sx;
  const uint32_t guest_dest_height = uint32_t(destination.height) / sy;
  if (dest_y_offset >= guest_dest_height || dest_x_offset >= guest_dest_width) {
    return false;
  }
  uint32_t clipped_width =
      std::min<uint32_t>(width, guest_dest_width - dest_x_offset);
  uint32_t clipped_height =
      std::min<uint32_t>(height, guest_dest_height - dest_y_offset);
  if (!clipped_width || !clipped_height) {
    return false;
  }
  EdramSurfaceParams surface{
      base_tiles, pitch_tiles, msaa_samples,
      is_depth
          ? (format == uint32_t(xenos::DepthRenderTargetFormat::kD24FS8) ? 2u
                                                                        : 1u)
          : 0u,
      uint32_t(!is_depth && is_64bpp),
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  uint32_t fill_hpo = 0u;
  if (ResolveFillHpoEnabled() && (sx > 1 || sy > 1)) {
    if (fill_half_pixel_offset) {
      fill_hpo |= 3u;
    }
    const auto* direct_rt = static_cast<const MetalRenderTarget*>(
        is_depth ? direct_depth_source_ : direct_color_source_);
    if (direct_rt && PackFillHpoEnabled()) {
      fill_hpo |= direct_rt->half_pixel_offset_fill_axes();
    }
  }
  uint32_t effective_sample_select = sample_select;
  const bool demoted_direct_color =
      !is_depth && direct_color_source_ && direct_color_same_layout_ &&
      !direct_color_ms_ && msaa_samples != uint32_t(xenos::MsaaSamples::k1X);
  const bool demoted_direct_depth =
      is_depth && direct_depth_source_ && !direct_depth_ms_ &&
      msaa_samples != uint32_t(xenos::MsaaSamples::k1X);
  if (demoted_direct_color || demoted_direct_depth) {
    if (msaa_samples >= uint32_t(xenos::MsaaSamples::k4X)) {
      effective_sample_select = 0u;
    } else if (effective_sample_select == 1u || effective_sample_select == 4u) {
      effective_sample_select = 0u;
    } else if (effective_sample_select == 3u || effective_sample_select == 5u) {
      effective_sample_select = 2u;
    }
  }
  struct ResolveParams {
    EdramSurfaceParams surface;
    uint32_t source_x, source_y, dest_y, sample_select;
    uint32_t color_format;
    uint32_t dest_swap;
    uint32_t dest_red_only;
    float exp_bias_scale;
    uint32_t width, height;
    uint32_t dest_format, dest_bpp_log2, dest_endian, raw_copy;
    // Scatter fields (unused by the snapshot fragment path) and the integer
    // destination widths; the MSL struct is shared with the packed path.
    uint32_t scatter_enable;
    uint32_t dest_base, dest_pitch_aligned;
    uint32_t dest_offset_x, dest_offset_y, dest_extent_bytes;
    uint32_t dest_number;
    uint32_t dest_int_bits;
    uint32_t depth_pass_direction;
    uint32_t fill_half_pixel_offset;
  } params{surface,
           // A destination x offset (an assembled column) shifts the shader's
           // destination->source mapping and bound; the scissor excludes the
           // columns left of it. The subtraction wraps; the shader's
           // source_x + dest.x wraps back.
           source_x - dest_x_offset, source_y, dest_y_offset,
           effective_sample_select,
           uint32_t(storage_format), uint32_t(dest_swap),
           uint32_t(!is_depth && raw_copy &&
                    dest_pixel_format == uint64_t(MTLPixelFormatR32Float)),
           exp_bias_scale, dest_x_offset + clipped_width, clipped_height, 0u,
           0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u, dest_int_bits,
           (is_depth && !demoted_direct_depth) ? depth_pass_direction : 0u,
           fill_hpo};
  static_assert(sizeof(ResolveParams) == 30u * sizeof(uint32_t));
  // Match the guest-memory writer's quantization, including half-way cases.
  const auto& env = GetMetalEnvFlags();
  if (env.scaled_packed_color && (sx > 1 || sy > 1) && !is_depth &&
      dest_pixel_format == uint64_t(MTLPixelFormatRGB10A2Unorm)) {
    params.dest_format = uint32_t(xenos::ColorFormat::k_2_10_10_10);
  }
  if (env.resolve_log && width >= 512) {
    XELOGW("MetalCanonicalResolve {}x{} depth={} format={} storage_format={} "
           "raw_copy={} dest_swap={} dest_pixel_format={} msaa={} base_tiles={}",
           width, height, is_depth, format, uint32_t(storage_format), raw_copy,
           dest_swap, dest_pixel_format, msaa_samples, base_tiles);
  }
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  // Hardware VRS (MTLRasterizationRateMap) direct color/depth resolve fast path:
  // decode physical VRS coordinates straight into the linear 2x/3x snapshot
  // texture using Metal's built-in rasterization_rate_map_decoder.
  if (!is_depth && direct_color_source_) {
    auto* vrs_rt = static_cast<MetalRenderTarget*>(direct_color_source_);
    if (vrs_rt->active_vrs_map()) {
      id<MTLTexture> src_tex = (__bridge id<MTLTexture>)vrs_rt->texture();
      const bool fmt_compat =
          src_tex &&
          (src_tex.pixelFormat == destination.pixelFormat ||
           (src_tex.pixelFormat == MTLPixelFormatBGRA8Unorm &&
            destination.pixelFormat == MTLPixelFormatRGBA8Unorm) ||
           (src_tex.pixelFormat == MTLPixelFormatRGBA8Unorm &&
            destination.pixelFormat == MTLPixelFormatBGRA8Unorm));
      const bool vrs_dest_fmt_ok =
          params.dest_format == 0u ||
          (params.dest_format == uint32_t(xenos::ColorFormat::k_2_10_10_10) &&
           storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10);
      const bool vrs_fmt_supported =
          storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8 ||
          storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10 ||
          storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT ||
          storage_format == xenos::ColorRenderTargetFormat::k_16_16_FLOAT ||
          storage_format ==
              xenos::ColorRenderTargetFormat::k_16_16_16_16_FLOAT ||
          storage_format == xenos::ColorRenderTargetFormat::k_32_FLOAT ||
          storage_format == xenos::ColorRenderTargetFormat::k_32_32_FLOAT;
      const bool vrs_common_ok =
          direct_color_same_layout_ && !direct_color_ms_ &&
          (fill_hpo & ~3u) == 0u && dest_int_bits == 0u &&
          effective_sample_select == 0u && vrs_dest_fmt_ok &&
          !params.dest_red_only && vrs_fmt_supported &&
          direct_color_source_info_.rt_format == uint32_t(storage_format) &&
          fmt_compat &&
          destination.textureType == MTLTextureType2DArray &&
          EnsureVrsPipelines();
      const bool vrs_compute_ok =
          vrs_common_ok && (destination.usage & MTLTextureUsageShaderWrite);
      const bool vrs_fragment_ok =
          !vrs_compute_ok && vrs_common_ok &&
          GetMetalEnvFlags().vrs_fragment_resolve &&
          (destination.usage & MTLTextureUsageRenderTarget);
      if (vrs_compute_ok || vrs_fragment_ok) {
        const uint32_t src_x_px = source_x * sx;
        const uint32_t src_y_px = source_y * sy;
        const uint32_t dst_x_px = dest_x_offset * sx;
        const uint32_t dst_y_px = dest_y_offset * sy;
        const uint32_t w_px = clipped_width * sx;
        const uint32_t h_px = clipped_height * sy;
        if (src_tex && src_tex.sampleCount == 1 &&
            destination.sampleCount == 1 &&
            dst_x_px + w_px <= destination.width &&
            dst_y_px + h_px <= destination.height) {
          const uint32_t vrs_flags =
              (dest_swap ? 1u : 0u) |
              (storage_format ==
                       xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT
                   ? 2u
                   : 0u);
          const uint32_t hpo_min_x = (fill_hpo & 1u) ? (sx >> 1u) : 0u;
          const uint32_t hpo_min_y = (fill_hpo & 2u) ? (sy >> 1u) : 0u;
          struct VrsResolveParams {
            uint32_t src_x, src_y, dst_x, dst_y, w, h, logical_w, logical_h;
            uint32_t flags;
            float exp_bias_scale;
            uint32_t hpo_min_x, hpo_min_y;
          } vp{src_x_px, src_y_px, dst_x_px, dst_y_px, w_px, h_px,
               vrs_rt->vrs_logical_width(), vrs_rt->vrs_logical_height(),
               vrs_flags, exp_bias_scale, hpo_min_x, hpo_min_y};
          if (vrs_compute_ok) {
            id<MTLComputePipelineState> cs =
                (__bridge id<MTLComputePipelineState>)
                    vrs_resolve_color_cs_pipeline_;
            id<MTLComputeCommandEncoder> compute =
                [command computeCommandEncoder];
            compute.label = @"rtcache:vrs-direct-color-resolve-cs";
            [compute setComputePipelineState:cs];
            [compute setTexture:destination atIndex:0];
            [compute setTexture:src_tex atIndex:1];
            [compute setBuffer:(__bridge id<MTLBuffer>)vrs_rt->active_vrs_params()
                        offset:0
                       atIndex:0];
            [compute setBytes:&vp length:sizeof(vp) atIndex:1];
            const NSUInteger tw = cs.threadExecutionWidth;
            const NSUInteger th =
                std::max<NSUInteger>(1, cs.maxTotalThreadsPerThreadgroup / tw);
            [compute dispatchThreads:MTLSizeMake(w_px, h_px, 1)
                threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
            [compute endEncoding];
            return true;
          }
          // Direct fragment-shader VRS resolve into a compressed scaled
          // snapshot (which omits MTLTextureUsageShaderWrite so Apple GPU
          // lossless texture compression stays active).
          void* fs_pso = GetOrCreateVrsResolveColorFsPipeline(
              uint64_t(destination.pixelFormat));
          if (fs_pso) {
            const bool full_cover =
                dst_x_px == 0u && dst_y_px == 0u &&
                w_px == destination.width && h_px == destination.height;
            MTLRenderPassDescriptor* rpd =
                [MTLRenderPassDescriptor renderPassDescriptor];
            rpd.colorAttachments[0].texture = destination;
            rpd.colorAttachments[0].slice = 0;
            rpd.colorAttachments[0].level = 0;
            rpd.colorAttachments[0].loadAction =
                full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc =
                [command renderCommandEncoderWithDescriptor:rpd];
            enc.label = @"rtcache:vrs-direct-color-resolve-fs";
            MTLViewport viewport = {double(dst_x_px), double(dst_y_px),
                                    double(w_px),     double(h_px),
                                    0.0,              1.0};
            [enc setViewport:viewport];
            MTLScissorRect scissor = {dst_x_px, dst_y_px, w_px, h_px};
            [enc setScissorRect:scissor];
            [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                            fs_pso];
            [enc setFragmentTexture:src_tex atIndex:0];
            [enc setFragmentBuffer:(__bridge id<MTLBuffer>)
                                       vrs_rt->active_vrs_params()
                            offset:0
                           atIndex:0];
            [enc setFragmentBytes:&vp length:sizeof(vp) atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle
                    vertexStart:0
                    vertexCount:3];
            [enc endEncoding];
            return true;
          }
        }
      }
      ExpandVrsRenderTarget(command_buffer, vrs_rt);
    }
  } else if (is_depth && direct_depth_source_) {
    auto* vrs_rt = static_cast<MetalRenderTarget*>(direct_depth_source_);
    if (vrs_rt->active_vrs_map()) {
      id<MTLTexture> src_tex = (__bridge id<MTLTexture>)vrs_rt->texture();
      if (!direct_depth_ms_ && (fill_hpo & ~3u) == 0u &&
          effective_sample_select == 0u && src_tex && src_tex.sampleCount == 1 &&
          destination.sampleCount == 1 &&
          (destination.usage & MTLTextureUsageRenderTarget) &&
          EnsureVrsPipelines()) {
        const uint32_t src_x_px = source_x * sx;
        const uint32_t src_y_px = source_y * sy;
        const uint32_t dst_x_px = dest_x_offset * sx;
        const uint32_t dst_y_px = dest_y_offset * sy;
        const uint32_t w_px = clipped_width * sx;
        const uint32_t h_px = clipped_height * sy;
        void* fs_pso = GetOrCreateVrsResolveDepthFsPipeline(
            uint64_t(destination.pixelFormat));
        if (fs_pso && dst_x_px + w_px <= destination.width &&
            dst_y_px + h_px <= destination.height) {
          const uint32_t vrs_flags = (surface.is_depth == 2u) ? 4u : 0u;
          const uint32_t hpo_min_x = (fill_hpo & 1u) ? (sx >> 1u) : 0u;
          const uint32_t hpo_min_y = (fill_hpo & 2u) ? (sy >> 1u) : 0u;
          struct VrsResolveParams {
            uint32_t src_x, src_y, dst_x, dst_y, w, h, logical_w, logical_h;
            uint32_t flags;
            float exp_bias_scale;
            uint32_t hpo_min_x, hpo_min_y;
          } vp{src_x_px, src_y_px, dst_x_px, dst_y_px, w_px, h_px,
               vrs_rt->vrs_logical_width(), vrs_rt->vrs_logical_height(),
               vrs_flags, 1.0f, hpo_min_x, hpo_min_y};
          const bool full_cover =
              dst_x_px == 0u && dst_y_px == 0u &&
              w_px == destination.width && h_px == destination.height;
          MTLRenderPassDescriptor* rpd =
              [MTLRenderPassDescriptor renderPassDescriptor];
          rpd.colorAttachments[0].texture = destination;
          rpd.colorAttachments[0].slice = 0;
          rpd.colorAttachments[0].level = 0;
          rpd.colorAttachments[0].loadAction =
              full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
          rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
          id<MTLRenderCommandEncoder> enc =
              [command renderCommandEncoderWithDescriptor:rpd];
          enc.label = @"rtcache:vrs-direct-depth-resolve-fs";
          MTLViewport viewport = {double(dst_x_px), double(dst_y_px),
                                  double(w_px),     double(h_px),
                                  0.0,              1.0};
          [enc setViewport:viewport];
          MTLScissorRect scissor = {dst_x_px, dst_y_px, w_px, h_px};
          [enc setScissorRect:scissor];
          [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                          fs_pso];
          [enc setFragmentTexture:src_tex atIndex:0];
          [enc setFragmentBuffer:(__bridge id<MTLBuffer>)
                                     vrs_rt->active_vrs_params()
                          offset:0
                         atIndex:0];
          [enc setFragmentBytes:&vp length:sizeof(vp) atIndex:1];
          [enc drawPrimitives:MTLPrimitiveTypeTriangle
                  vertexStart:0
                  vertexCount:3];
          [enc endEncoding];
          return true;
        }
      }
      ExpandVrsRenderTarget(command_buffer, vrs_rt);
    }
  }
  // 1:1 DMA blit fast path for non-MSAA same-format direct color resolves with
  // no bias/integer-scale/HPO-fill: bypasses fragment/compute ALU entirely.
  // Supports dest_swap on RGBA8Unorm via a hardware BGRA swizzle view
  // (XE_METAL_RESOLVE_SWAP_SWIZZLE=0 rolls back). XE_METAL_DIRECT_RESOLVE_BLIT=0
  // rolls back the blit path.
  static const bool s_direct_resolve_blit = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_RESOLVE_BLIT"), true);
  static const bool s_direct_resolve_blit_float = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_RESOLVE_BLIT_FLOAT"), true);
  static const bool s_direct_resolve_blit_hpo = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_RESOLVE_BLIT_HPO"), true);
  static const bool s_swap_swizzle = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RESOLVE_SWAP_SWIZZLE"), true);
  Snapshot* snap_entry = nullptr;
  {
    auto kit = snapshot_key_by_texture_.find(dest_snapshot);
    if (kit != snapshot_key_by_texture_.end()) {
      auto sit = resolve_snapshots_.find(kit->second);
      if (sit != resolve_snapshots_.end() &&
          sit->second.texture == dest_snapshot) {
        snap_entry = &sit->second;
      }
    }
  }
  const bool full_snapshot_cover =
      dest_x_offset == 0u && dest_y_offset == 0u &&
      clipped_width == guest_dest_width && clipped_height == guest_dest_height;
  const bool blit_fmt_ok =
      storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8 ||
      storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10 ||
      storage_format == xenos::ColorRenderTargetFormat::k_32_FLOAT ||
      storage_format == xenos::ColorRenderTargetFormat::k_32_32_FLOAT ||
      (s_direct_resolve_blit_float &&
       (storage_format == xenos::ColorRenderTargetFormat::k_16_16_FLOAT ||
        storage_format ==
            xenos::ColorRenderTargetFormat::k_16_16_16_16_FLOAT));
  const bool blit_swizzle_fmt_ok =
      (storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8 &&
       dest_pixel_format == uint64_t(MTLPixelFormatRGBA8Unorm)) ||
      (storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10 &&
       dest_pixel_format == uint64_t(MTLPixelFormatRGB10A2Unorm));
  const bool blit_swizzle_ok =
      !dest_swap
          ? (!snap_entry || full_snapshot_cover ||
             !snap_entry->active_bgra_swizzle)
          : (s_swap_swizzle && snap_entry != nullptr && blit_swizzle_fmt_ok &&
             (full_snapshot_cover || snap_entry->active_bgra_swizzle));
  const bool blit_hpo_ok =
      fill_hpo == 0u || (s_direct_resolve_blit_hpo && (fill_hpo & ~3u) == 0u);
  const bool blit_dest_fmt_ok =
      params.dest_format == 0u ||
      (params.dest_format == uint32_t(xenos::ColorFormat::k_2_10_10_10) &&
       storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10);
  if (s_direct_resolve_blit && !is_depth && direct_color_source_ &&
      direct_color_same_layout_ && !direct_color_ms_ && blit_swizzle_ok &&
      blit_hpo_ok && exp_bias_scale == 1.0f && dest_int_bits == 0u &&
      effective_sample_select == 0u && blit_dest_fmt_ok &&
      direct_color_source_info_.rt_format == uint32_t(storage_format) &&
      blit_fmt_ok) {
    // Use the RT's original storage texture (not the raw-uint sync view) so
    // float formats (16F/32F) match destination.pixelFormat for hardware DMA.
    auto* direct_rt = static_cast<MetalRenderTarget*>(direct_color_source_);
    id<MTLTexture> src_tex = (__bridge id<MTLTexture>)direct_rt->texture();
    const NSUInteger src_x_px = NSUInteger(source_x) * sx;
    const NSUInteger src_y_px = NSUInteger(source_y) * sy;
    const NSUInteger dst_x_px = NSUInteger(dest_x_offset) * sx;
    const NSUInteger dst_y_px = NSUInteger(dest_y_offset) * sy;
    const NSUInteger w_px = NSUInteger(clipped_width) * sx;
    const NSUInteger h_px = NSUInteger(clipped_height) * sy;
    const NSUInteger hpo_x = NSUInteger(sx >> 1u);
    const NSUInteger hpo_y = NSUInteger(sy >> 1u);
    const NSUInteger skip_x =
        ((fill_hpo & 1u) != 0u && src_x_px < hpo_x) ? (hpo_x - src_x_px) : 0u;
    const NSUInteger skip_y = ((fill_hpo & 2u) != 0u) ? hpo_y : 0u;
    if (src_tex && src_tex.pixelFormat == destination.pixelFormat &&
        src_tex.sampleCount == 1 && destination.sampleCount == 1 &&
        skip_x < w_px && skip_y < h_px &&
        src_x_px + w_px <= src_tex.width &&
        src_y_px + h_px <= src_tex.height &&
        dst_x_px + w_px <= destination.width &&
        dst_y_px + h_px <= destination.height &&
        (!dest_swap || EnsureSnapshotBgraView(*snap_entry) != nullptr)) {
      if (snap_entry && full_snapshot_cover) {
        snap_entry->active_bgra_swizzle = dest_swap;
      }
      id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
      blit.label = @"rtcache:direct-color-resolve-blit";
      [blit copyFromTexture:src_tex
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(src_x_px + skip_x, src_y_px + skip_y,
                                          0)
                 sourceSize:MTLSizeMake(w_px - skip_x, h_px - skip_y, 1)
                  toTexture:destination
           destinationSlice:0
           destinationLevel:0
          destinationOrigin:MTLOriginMake(dst_x_px + skip_x, dst_y_px + skip_y,
                                          0)];
      for (NSUInteger c = 0; c < skip_x; ++c) {
        [blit copyFromTexture:src_tex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(hpo_x, src_y_px + skip_y, 0)
                   sourceSize:MTLSizeMake(1, h_px - skip_y, 1)
                    toTexture:destination
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(dst_x_px + c, dst_y_px + skip_y,
                                            0)];
      }
      for (NSUInteger r = 0; r < skip_y; ++r) {
        [blit copyFromTexture:src_tex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(src_x_px + skip_x,
                                            src_y_px + hpo_y, 0)
                   sourceSize:MTLSizeMake(w_px - skip_x, 1, 1)
                    toTexture:destination
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(dst_x_px + skip_x, dst_y_px + r,
                                            0)];
      }
      for (NSUInteger r = 0; r < skip_y; ++r) {
        for (NSUInteger c = 0; c < skip_x; ++c) {
          [blit copyFromTexture:src_tex
                    sourceSlice:0
                    sourceLevel:0
                   sourceOrigin:MTLOriginMake(hpo_x, src_y_px + hpo_y, 0)
                     sourceSize:MTLSizeMake(1, 1, 1)
                      toTexture:destination
               destinationSlice:0
               destinationLevel:0
              destinationOrigin:MTLOriginMake(dst_x_px + c, dst_y_px + r, 0)];
        }
      }
      [blit endEncoding];
      return true;
    }
  }
  // Shader fallback (compute or fragment): reconcile active_bgra_swizzle so
  // partial updates onto a swizzled backing texture stay channel-consistent.
  if (snap_entry) {
    if (full_snapshot_cover) {
      snap_entry->active_bgra_swizzle = false;
    } else if (snap_entry->active_bgra_swizzle && !is_depth &&
               !params.dest_red_only) {
      params.dest_swap = params.dest_swap ? 0u : 1u;
    }
  }
  if (destination.usage & MTLTextureUsageShaderWrite) {
    void*& cs_slot = is_depth ? canonical_depth_snapshot_cs_pipeline_
                              : canonical_color_snapshot_cs_pipeline_;
    if (!cs_slot) {
      id<MTLLibrary> library =
          (__bridge id<MTLLibrary>)canonical_materialize_library_;
      id<MTLFunction> function = [library
          newFunctionWithName:is_depth ? @"resolve_canonical_depth_cs"
                                       : @"resolve_canonical_color_cs"];
      NSError* error = nil;
      id<MTLComputePipelineState> cs =
          function ? [device newComputePipelineStateWithFunction:function
                                                           error:&error]
                   : nil;
      if (cs) {
        cs_slot = (__bridge_retained void*)cs;
      } else {
        XELOGE("MetalRenderTargetCache: snapshot compute pipeline failed: {}",
               error ? error.localizedDescription.UTF8String : "?");
      }
    }
    if (cs_slot) {
      // The MSL parameter block is the full 27-word CanonicalResolveParams;
      // the snapshot path uses its first 20 words.
      struct {
        ResolveParams params;
        uint32_t scatter_unused[7];
      } padded{params, {}};
      const uint32_t origin[2] = {dest_x_offset * sx, dest_y_offset * sy};
      const bool direct_color = !is_depth && direct_color_source_;
      const bool direct_depth = is_depth && direct_depth_source_;
      id<MTLComputeCommandEncoder> compute = [command computeCommandEncoder];
      compute.label = direct_color ? @"rtcache:direct-color-resolve-cs"
                      : direct_depth ? @"rtcache:direct-depth-resolve-cs"
                      : is_depth     ? @"rtcache:canonical-depth-resolve-cs"
                                     : @"rtcache:canonical-color-resolve-cs";
      id<MTLComputePipelineState> cs =
          (__bridge id<MTLComputePipelineState>)(
              direct_color
                  ? direct_color_cs_pipelines_[direct_color_variant_]
                  : (direct_depth
                         ? direct_depth_cs_pipelines_[direct_depth_ms_ ? 1 : 0]
                         : cs_slot));
      [compute setComputePipelineState:cs];
      if (direct_color) {
        [compute setTexture:(__bridge id<MTLTexture>)direct_color_texture_
                    atIndex:1];
        [compute setBytes:&direct_color_source_info_
                   length:sizeof(direct_color_source_info_)
                  atIndex:3];
      } else if (direct_depth) {
        [compute setTexture:(__bridge id<MTLTexture>)direct_depth_texture_
                    atIndex:1];
      } else {
        [compute setBuffer:(__bridge id<MTLBuffer>)canonical_edram_
                    offset:0
                   atIndex:0];
      }
      [compute setBytes:&padded length:sizeof(padded) atIndex:1];
      [compute setBytes:origin length:sizeof(origin) atIndex:2];
      [compute setTexture:destination atIndex:0];
      MTLSize threads = MTLSizeMake(clipped_width * sx, clipped_height * sy, 1);
      NSUInteger tw = cs.threadExecutionWidth;
      NSUInteger th = std::max<NSUInteger>(
          1, cs.maxTotalThreadsPerThreadgroup / tw);
      [compute dispatchThreads:threads
          threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
      [compute endEncoding];
      return true;
    }
  }
  static const bool s_resolve_fast_fs = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RESOLVE_FAST_FS"), true);
  const bool direct_color = !is_depth && direct_color_source_;
  const bool direct_depth = is_depth && direct_depth_source_;
  if (direct_color || direct_depth) {
    id<MTLRenderPipelineState> direct_fs_pipeline = nil;
    uint32_t fs_variant = direct_color_variant_;
    bool using_fast_fs = false;
    if (direct_color) {
      if (s_resolve_fast_fs && direct_color_same_layout_ &&
          (fill_hpo & ~3u) == 0u && dest_int_bits == 0u && blit_dest_fmt_ok &&
          !params.dest_red_only &&
          direct_color_source_info_.rt_format == uint32_t(storage_format)) {
        if ((direct_color_variant_ == 0u || direct_color_variant_ == 2u) &&
            effective_sample_select == 0u) {
          if (storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8 ||
              storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10) {
            fs_variant = (exp_bias_scale == 1.0f) ? 8u : 10u;
            using_fast_fs = true;
          } else if (storage_format ==
                     xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT) {
            fs_variant = 11u;
            using_fast_fs = true;
          } else if (storage_format ==
                         xenos::ColorRenderTargetFormat::k_16_16 ||
                     storage_format ==
                         xenos::ColorRenderTargetFormat::k_16_16_16_16) {
            fs_variant = 12u;
            using_fast_fs = true;
          }
        } else if (direct_color_variant_ == 1u &&
                   msaa_samples == uint32_t(xenos::MsaaSamples::k2X) &&
                   effective_sample_select == 4u) {
          if (storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8 ||
              storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10) {
            fs_variant = 13u;
            using_fast_fs = true;
          } else if (storage_format ==
                     xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT) {
            fs_variant = 14u;
            using_fast_fs = true;
          }
        } else if (direct_color_variant_ == 1u &&
                   msaa_samples == uint32_t(xenos::MsaaSamples::k4X) &&
                   effective_sample_select == 6u) {
          if (exp_bias_scale == 1.0f &&
              storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8) {
            fs_variant = 9u;
            using_fast_fs = true;
          } else if (storage_format ==
                     xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT) {
            fs_variant = 15u;
            using_fast_fs = true;
          }
        }
      }
      const uint64_t fs_key =
          (uint64_t(fs_variant) << 32u) | dest_pixel_format;
      auto fit = direct_color_fs_pipelines_.find(fs_key);
      if (fit == direct_color_fs_pipelines_.end()) {
        static constexpr const char* kDirectFsNames[16] = {
            "resolve_direct_color_fs_1x",
            "resolve_direct_color_fs_ms",
            "resolve_direct_color_fs_64_1x",
            "resolve_direct_color_fs_64_ms",
            "resolve_direct_color_fs_raw_1x",
            "resolve_direct_color_fs_raw_ms",
            "resolve_direct_color_fs_64_raw_1x",
            "resolve_direct_color_fs_64_raw_ms",
            "resolve_direct_color_fast_1x_fs",
            "resolve_direct_color_fast_4x_8888_fs",
            "resolve_direct_color_fast_1x_bias_fs",
            "resolve_direct_color_fast_1x_7e3_fs",
            "resolve_direct_color_fast_1x_fixed16_fs",
            "resolve_direct_color_fast_2x_fs",
            "resolve_direct_color_fast_2x_7e3_fs",
            "resolve_direct_color_fast_4x_7e3_fs",
        };
        id<MTLLibrary> library =
            (__bridge id<MTLLibrary>)canonical_materialize_library_;
        MTLRenderPipelineDescriptor* desc =
            [[MTLRenderPipelineDescriptor alloc] init];
        desc.vertexFunction = [library newFunctionWithName:@"xe_color_vs"];
        desc.fragmentFunction = [library
            newFunctionWithName:[NSString
                                    stringWithUTF8String:
                                        kDirectFsNames[fs_variant]]];
        desc.colorAttachments[0].pixelFormat =
            (MTLPixelFormat)dest_pixel_format;
        NSError* error = nil;
        id<MTLRenderPipelineState> pso =
            [device newRenderPipelineStateWithDescriptor:desc error:&error];
        if (!pso) {
          XELOGE("MetalRenderTargetCache: direct color FS pipeline {} failed: "
                 "{}",
                 kDirectFsNames[fs_variant],
                 error ? error.localizedDescription.UTF8String : "?");
          return false;
        }
        fit = direct_color_fs_pipelines_
                  .emplace(fs_key, (__bridge_retained void*)pso)
                  .first;
      }
      direct_fs_pipeline = (__bridge id<MTLRenderPipelineState>)fit->second;
    } else {
      static const bool s_resolve_fast_depth = ParseMetalEnvironmentFlag(
          std::getenv("XE_METAL_RESOLVE_FAST_DEPTH"), true);
      const uint32_t depth_variant =
          direct_depth_ms_
              ? 1u
              : ((s_resolve_fast_depth && (fill_hpo & ~3u) == 0u &&
                  effective_sample_select == 0u)
                     ? 2u
                     : 0u);
      const uint64_t fs_key =
          (uint64_t(depth_variant) << 32u) | dest_pixel_format;
      auto fit = direct_depth_fs_pipelines_.find(fs_key);
      if (fit == direct_depth_fs_pipelines_.end()) {
        static constexpr const char* kDepthFsNames[3] = {
            "resolve_direct_depth_fs_1x",
            "resolve_direct_depth_fs_ms",
            "resolve_direct_depth_fast_1x_fs",
        };
        const char* fn = kDepthFsNames[depth_variant];
        id<MTLLibrary> library =
            (__bridge id<MTLLibrary>)canonical_materialize_library_;
        MTLRenderPipelineDescriptor* desc =
            [[MTLRenderPipelineDescriptor alloc] init];
        desc.vertexFunction = [library newFunctionWithName:@"xe_color_vs"];
        desc.fragmentFunction =
            [library newFunctionWithName:[NSString stringWithUTF8String:fn]];
        desc.colorAttachments[0].pixelFormat =
            (MTLPixelFormat)dest_pixel_format;
        NSError* error = nil;
        id<MTLRenderPipelineState> pso =
            [device newRenderPipelineStateWithDescriptor:desc error:&error];
        if (!pso) {
          XELOGE("MetalRenderTargetCache: direct depth FS pipeline {} failed: "
                 "{}",
                 fn, error ? error.localizedDescription.UTF8String : "?");
          return false;
        }
        fit = direct_depth_fs_pipelines_
                  .emplace(fs_key, (__bridge_retained void*)pso)
                  .first;
      }
      direct_fs_pipeline = (__bridge id<MTLRenderPipelineState>)fit->second;
    }
    MTLRenderPassDescriptor* pass =
        [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = destination;
    pass.colorAttachments[0].loadAction =
        full_snapshot_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [command
        renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(
                                               pass)];
    encoder.label = direct_color ? @"rtcache:direct-color-resolve-fs"
                                 : @"rtcache:direct-depth-resolve-fs";
    [encoder setRenderPipelineState:direct_fs_pipeline];
    if (s_resolve_fast_fs) {
      [encoder setViewport:MTLViewport{double(dest_x_offset * sx),
                                       double(dest_y_offset * sy),
                                       double(clipped_width * sx),
                                       double(clipped_height * sy), 0.0, 1.0}];
    }
    [encoder setScissorRect:MTLScissorRect{dest_x_offset * sx,
                                           dest_y_offset * sy,
                                           clipped_width * sx,
                                           clipped_height * sy}];
    if (direct_color) {
      [encoder setFragmentTexture:(__bridge id<MTLTexture>)direct_color_texture_
                          atIndex:1];
      if (!using_fast_fs) {
        [encoder setFragmentBytes:&direct_color_source_info_
                           length:sizeof(direct_color_source_info_)
                          atIndex:3];
      }
    } else {
      [encoder setFragmentTexture:(__bridge id<MTLTexture>)direct_depth_texture_
                          atIndex:1];
    }
    [encoder setFragmentBytes:&params length:sizeof(params) atIndex:1];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle
                vertexStart:0
                vertexCount:3];
    [encoder endEncoding];
    return true;
  }
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = destination;
  pass.colorAttachments[0].loadAction =
      full_snapshot_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> encoder =
      [command renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  encoder.label = is_depth ? @"rtcache:canonical-depth-resolve"
                           : @"rtcache:canonical-color-resolve";
  [encoder setRenderPipelineState:
               (__bridge id<MTLRenderPipelineState>)found->second];
  if (s_resolve_fast_fs) {
    [encoder setViewport:MTLViewport{double(dest_x_offset * sx),
                                     double(dest_y_offset * sy),
                                     double(clipped_width * sx),
                                     double(clipped_height * sy), 0.0, 1.0}];
  }
  [encoder setScissorRect:MTLScissorRect{dest_x_offset * sx, dest_y_offset * sy,
                                         clipped_width * sx,
                                         clipped_height * sy}];
  [encoder setFragmentBuffer:(__bridge id<MTLBuffer>)canonical_edram_
                       offset:0
                     atIndex:0];
  [encoder setFragmentBytes:&params length:sizeof(params) atIndex:1];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [encoder endEncoding];
  return true;
}

bool MetalRenderTargetCache::ResolveCanonicalDepthRawRgba8ToSnapshot(
    const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
    uint32_t msaa_samples, uint32_t format, uint32_t source_x,
    uint32_t source_y, uint32_t sample_select, void* dest_snapshot,
    uint32_t width, uint32_t height, uint32_t dest_y_offset,
    uint32_t dest_x_offset, bool fill_half_pixel_offset) {
  if (!sample_edram_raster_enabled_ || !canonical_edram_ || !command_buffer ||
      !dest_snapshot || !width || !height ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  id<MTLTexture> destination = (__bridge id<MTLTexture>)dest_snapshot;
  if (!(destination.usage & MTLTextureUsageShaderWrite)) {
    return false;
  }
  const uint32_t sx = draw_resolution_scale_x(), sy = draw_resolution_scale_y();
  const uint32_t guest_dest_width = uint32_t(destination.width) / sx;
  const uint32_t guest_dest_height = uint32_t(destination.height) / sy;
  if (dest_y_offset >= guest_dest_height || dest_x_offset >= guest_dest_width) {
    return false;
  }
  const uint32_t clipped_width =
      std::min<uint32_t>(width, guest_dest_width - dest_x_offset);
  const uint32_t clipped_height =
      std::min<uint32_t>(height, guest_dest_height - dest_y_offset);
  if (!clipped_width || !clipped_height) {
    return false;
  }
  EdramSurfaceParams surface{
      base_tiles, pitch_tiles, msaa_samples,
      format == uint32_t(xenos::DepthRenderTargetFormat::kD24FS8) ? 2u : 1u,
      0u, canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  uint32_t fill_hpo = 0u;
  if (ResolveFillHpoEnabled() && (sx > 1 || sy > 1)) {
    if (fill_half_pixel_offset) {
      fill_hpo |= 3u;
    }
    const auto* direct_rt =
        static_cast<const MetalRenderTarget*>(direct_depth_source_);
    if (direct_rt && PackFillHpoEnabled()) {
      fill_hpo |= direct_rt->half_pixel_offset_fill_axes();
    }
  }
  struct ResolveParams {
    EdramSurfaceParams surface;
    uint32_t source_x, source_y, dest_y, sample_select;
    uint32_t color_format;
    uint32_t dest_swap;
    uint32_t dest_red_only;
    float exp_bias_scale;
    uint32_t width, height;
    uint32_t dest_format, dest_bpp_log2, dest_endian, raw_copy;
    uint32_t scatter_enable;
    uint32_t dest_base, dest_pitch_aligned;
    uint32_t dest_offset_x, dest_offset_y, dest_extent_bytes;
    uint32_t dest_number;
    uint32_t dest_int_bits;
    uint32_t depth_pass_direction;
    uint32_t fill_half_pixel_offset;
  } params{surface,
           source_x - dest_x_offset,
           source_y,
           dest_y_offset,
           sample_select,
           uint32_t(xenos::ColorRenderTargetFormat::k_8_8_8_8),
           0u,
           0u,
           1.0f,
           dest_x_offset + clipped_width,
           clipped_height,
           0u,
           0u,
           0u,
           0u,
           0u,
           0u,
           0u,
           0u,
           0u,
           0u,
           0u,
           0u,
           0u,
           fill_hpo};
  static_assert(sizeof(ResolveParams) == 30u * sizeof(uint32_t));
  struct {
    ResolveParams params;
    uint32_t scatter_unused[7];
  } padded{params, {}};
  const bool direct_depth = direct_depth_source_ != nullptr;
  id<MTLTexture> direct_stencil = nil;
  void* pipeline_ptr = nullptr;
  if (direct_depth) {
    direct_stencil = (__bridge id<MTLTexture>)EnsureDirectDepthStencilView();
    if (!direct_stencil) {
      return false;
    }
    const uint32_t idx = direct_depth_ms_ ? 1u : 0u;
    if (!EnsureResolveForwardPipeline(
            direct_depth_raw_rgba8_cs_pipelines_[idx],
            direct_depth_ms_ ? "resolve_direct_depth_raw_rgba8_cs_ms"
                             : "resolve_direct_depth_raw_rgba8_cs_1x")) {
      return false;
    }
    pipeline_ptr = direct_depth_raw_rgba8_cs_pipelines_[idx];
  } else {
    if (!EnsureResolveForwardPipeline(
            canonical_depth_raw_rgba8_cs_pipeline_,
            "resolve_canonical_depth_raw_rgba8_cs")) {
      return false;
    }
    pipeline_ptr = canonical_depth_raw_rgba8_cs_pipeline_;
  }
  const uint32_t origin[2] = {dest_x_offset * sx, dest_y_offset * sy};
  id<MTLCommandBuffer> command = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLComputeCommandEncoder> compute = [command computeCommandEncoder];
  compute.label = direct_depth ? @"rtcache:direct-depth-raw-rgba8-cs"
                               : @"rtcache:canonical-depth-raw-rgba8-cs";
  id<MTLComputePipelineState> cs =
      (__bridge id<MTLComputePipelineState>)pipeline_ptr;
  [compute setComputePipelineState:cs];
  if (direct_depth) {
    [compute setTexture:(__bridge id<MTLTexture>)direct_depth_texture_
                atIndex:1];
    [compute setTexture:direct_stencil atIndex:2];
  } else {
    [compute setBuffer:(__bridge id<MTLBuffer>)canonical_edram_
                offset:0
               atIndex:0];
  }
  [compute setBytes:&padded length:sizeof(padded) atIndex:1];
  [compute setBytes:origin length:sizeof(origin) atIndex:2];
  [compute setTexture:destination atIndex:0];
  MTLSize threads = MTLSizeMake(clipped_width * sx, clipped_height * sy, 1);
  NSUInteger tw = cs.threadExecutionWidth;
  NSUInteger th =
      std::max<NSUInteger>(1, cs.maxTotalThreadsPerThreadgroup / tw);
  [compute dispatchThreads:threads
      threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
  [compute endEncoding];
  return true;
}

bool MetalRenderTargetCache::EnsureResolveForwardPipeline(void*& slot,
                                                          const char* name) {
  if (slot) {
    return true;
  }
  id<MTLLibrary> library =
      (__bridge id<MTLLibrary>)canonical_materialize_library_;
  id<MTLFunction> function =
      [library newFunctionWithName:[NSString stringWithUTF8String:name]];
  NSError* error = nil;
  id<MTLComputePipelineState> pipeline =
      function ? [(__bridge id<MTLDevice>)device_
                     newComputePipelineStateWithFunction:function
                                                   error:&error]
               : nil;
  if (!pipeline) {
    XELOGE("MetalRenderTargetCache: resolve forward pipeline {} failed: {}",
           name, error ? error.localizedDescription.UTF8String : "?");
    return false;
  }
  slot = (__bridge_retained void*)pipeline;
  return true;
}

void MetalRenderTargetCache::BindResolveForward(void* encoder,
                                                ResolveForward& forward) {
  id<MTLComputeCommandEncoder> compute =
      (__bridge id<MTLComputeCommandEncoder>)encoder;
  const uint32_t params[5] = {forward.kind, forward.endian, forward.width,
                              forward.height, forward.origin_y};
  [compute setTexture:(__bridge id<MTLTexture>)forward.texture atIndex:2];
  [compute setBytes:params length:sizeof(params) atIndex:5];
  forward.encoded = true;
}

bool MetalRenderTargetCache::ResolveCanonicalDepthToBuffer(
    const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
    uint32_t msaa_samples, uint32_t format, uint32_t source_x,
    uint32_t source_y, uint32_t sample_select, void* destination_buffer,
    uint32_t width, uint32_t height, uint32_t dest_endian,
    const CanonicalScatterDest* scatter, ResolveForward* forward) {
  if (!sample_edram_raster_enabled_ || !canonical_edram_ || !command_buffer ||
      !destination_buffer || !width || !height ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!canonical_depth_raw_resolve_pipeline_) {
    id<MTLLibrary> library =
        (__bridge id<MTLLibrary>)canonical_materialize_library_;
    id<MTLFunction> function =
        [library newFunctionWithName:@"resolve_canonical_depth_raw"];
    NSError* error = nil;
    id<MTLComputePipelineState> pipeline =
        [device newComputePipelineStateWithFunction:function error:&error];
    if (!pipeline) {
      XELOGE(
          "MetalRenderTargetCache: canonical raw depth resolve pipeline "
          "failed: {}",
          error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    canonical_depth_raw_resolve_pipeline_ =
        (__bridge_retained void*)pipeline;
  }
  EdramSurfaceParams surface{
      base_tiles, pitch_tiles, msaa_samples,
      format == uint32_t(xenos::DepthRenderTargetFormat::kD24FS8) ? 2u : 1u,
      0u, canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct ResolveParams {
    EdramSurfaceParams surface;
    uint32_t source_x, source_y, dest_y, sample_select;
    uint32_t color_format;
    uint32_t dest_swap;
    uint32_t dest_red_only;
    float exp_bias_scale;
    uint32_t width, height;
    uint32_t dest_format, dest_bpp_log2, dest_endian, raw_copy;
    uint32_t scatter_enable;
    uint32_t dest_base, dest_pitch_aligned;
    uint32_t dest_offset_x, dest_offset_y, dest_extent_bytes;
    uint32_t dest_number;
    uint32_t dest_int_bits;
    uint32_t depth_pass_direction;
    uint32_t fill_half_pixel_offset;
  } params{surface,
           source_x,
           source_y,
           0u,
           sample_select,
           0u,
           0u,
           0u,
           1.0f,
           width,
           height,
           0u,
           2u,
           dest_endian,
           1u,
           scatter
               ? (scatter->is_3d
                      ? (2u |
                         (((scatter->height_aligned >> 5u) & 0x3FFFu) << 2u) |
                         ((scatter->slice & 0xFFFFu) << 16u))
                      : 1u)
               : 0u,
           scatter ? scatter->dest_base : 0u,
           scatter ? scatter->dest_pitch_aligned : 0u,
           scatter ? scatter->dest_offset_x : 0u,
           scatter ? scatter->dest_offset_y : 0u,
           scatter ? scatter->dest_extent_bytes : 0u,
           0u,
           0u,
           0u,
           0u};
  static_assert(sizeof(ResolveParams) == 30u * sizeof(uint32_t));
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  const bool direct = direct_depth_source_ != nullptr;
  if (direct &&
      static_cast<MetalRenderTarget*>(direct_depth_source_)->active_vrs_map()) {
    ExpandVrsRenderTarget(command_buffer,
                          static_cast<RenderTarget*>(direct_depth_source_));
  }
  id<MTLTexture> direct_stencil = nil;
  if (direct) {
    direct_stencil = (__bridge id<MTLTexture>)EnsureDirectDepthStencilView();
    if (!direct_stencil) {
      return false;
    }
  }
  id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
  encoder.label = direct
                      ? (scatter ? @"rtcache:direct-depth-raw-scatter"
                                 : @"rtcache:direct-depth-raw-resolve")
                      : (scatter ? @"rtcache:canonical-depth-raw-scatter"
                                 : @"rtcache:canonical-depth-raw-resolve");
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)(
          direct ? direct_depth_raw_pipelines_[direct_depth_ms_ ? 1 : 0]
                 : canonical_depth_raw_resolve_pipeline_);
  if (scatter && forward) {
    void*& fwd_slot =
        direct ? direct_depth_raw_fwd_pipelines_[direct_depth_ms_ ? 1 : 0]
               : canonical_depth_raw_fwd_pipeline_;
    const char* fwd_name =
        direct ? (direct_depth_ms_ ? "resolve_direct_depth_raw_fwd_ms"
                                   : "resolve_direct_depth_raw_fwd_1x")
               : "resolve_canonical_depth_raw_fwd";
    if (EnsureResolveForwardPipeline(fwd_slot, fwd_name)) {
      pipeline = (__bridge id<MTLComputePipelineState>)fwd_slot;
      BindResolveForward((__bridge void*)encoder, *forward);
    }
  }
  [encoder setComputePipelineState:pipeline];
  if (direct) {
    [encoder setTexture:(__bridge id<MTLTexture>)direct_depth_texture_
                atIndex:0];
    [encoder setTexture:direct_stencil atIndex:1];
  } else {
    [encoder setBuffer:(__bridge id<MTLBuffer>)canonical_edram_
                offset:0
               atIndex:0];
  }
  [encoder setBuffer:(__bridge id<MTLBuffer>)destination_buffer
              offset:0
             atIndex:1];
  [encoder setBytes:&params length:sizeof(params) atIndex:2];
  MTLSize threads = MTLSizeMake(8, 8, 1);
  MTLSize groups = MTLSizeMake((width + 7u) / 8u, (height + 7u) / 8u, 1);
  [encoder dispatchThreadgroups:groups threadsPerThreadgroup:threads];
  [encoder endEncoding];
  return true;
}

bool MetalRenderTargetCache::ResolveCanonicalColorToBuffer(
    const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
    uint32_t msaa_samples, uint32_t format, bool is_64bpp,
    uint32_t source_x, uint32_t source_y, uint32_t sample_select,
    bool dest_swap, float exp_bias_scale, uint32_t dest_format,
    uint32_t dest_bpp_log2, uint32_t dest_endian, bool raw_copy,
    void* destination_buffer, uint32_t width, uint32_t height,
    const CanonicalScatterDest* scatter, uint32_t dest_number,
    ResolveForward* forward) {
  xenos::ColorRenderTargetFormat storage_format =
      xenos::GetStorageColorFormat(xenos::ColorRenderTargetFormat(format));
  if (!sample_edram_raster_enabled_ || !canonical_edram_ || !command_buffer ||
      !destination_buffer || !width || !height || dest_bpp_log2 > 4u ||
      !IsCanonicalColorFormatSupported(storage_format) ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!canonical_color_packed_resolve_pipeline_) {
    id<MTLLibrary> library =
        (__bridge id<MTLLibrary>)canonical_materialize_library_;
    id<MTLFunction> function =
        [library newFunctionWithName:@"resolve_canonical_color_packed"];
    NSError* error = nil;
    id<MTLComputePipelineState> pipeline =
        [device newComputePipelineStateWithFunction:function error:&error];
    if (!pipeline) {
      XELOGE(
          "MetalRenderTargetCache: canonical packed color resolve pipeline "
          "failed: {}",
          error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    canonical_color_packed_resolve_pipeline_ =
        (__bridge_retained void*)pipeline;
  }
  EdramSurfaceParams surface{
      base_tiles, pitch_tiles, msaa_samples, 0u, uint32_t(is_64bpp),
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct ResolveParams {
    EdramSurfaceParams surface;
    uint32_t source_x, source_y, dest_y, sample_select;
    uint32_t color_format;
    uint32_t dest_swap;
    uint32_t dest_red_only;
    float exp_bias_scale;
    uint32_t width, height;
    uint32_t dest_format, dest_bpp_log2, dest_endian, raw_copy;
    // Stage B tiled scatter; all zero unless the caller opts in, in which case
    // the dispatch writes guest-tiled into the shared buffer instead of
    // linearly into a staging buffer.
    uint32_t scatter_enable;
    uint32_t dest_base, dest_pitch_aligned;
    uint32_t dest_offset_x, dest_offset_y, dest_extent_bytes;
    uint32_t dest_number;
    uint32_t dest_int_bits;
    uint32_t depth_pass_direction;
    uint32_t fill_half_pixel_offset;
  } params{surface,
           source_x,
           source_y,
           0u,
           (direct_color_source_ && direct_color_same_layout_ &&
            !direct_color_ms_ &&
            msaa_samples >= uint32_t(xenos::MsaaSamples::k4X))
               ? 0u
               : sample_select,
           uint32_t(storage_format),
           uint32_t(dest_swap),
           uint32_t(dest_bpp_log2 == 0u),
           exp_bias_scale,
           width,
           height,
           dest_format,
           dest_bpp_log2,
           dest_endian,
           uint32_t(raw_copy),
           scatter
               ? (scatter->is_3d
                      ? (2u |
                         (((scatter->height_aligned >> 5u) & 0x3FFFu) << 2u) |
                         ((scatter->slice & 0xFFFFu) << 16u))
                      : 1u)
               : 0u,
           scatter ? scatter->dest_base : 0u,
           scatter ? scatter->dest_pitch_aligned : 0u,
           scatter ? scatter->dest_offset_x : 0u,
           scatter ? scatter->dest_offset_y : 0u,
           scatter ? scatter->dest_extent_bytes : 0u,
           dest_number,
           0u,
           0u,
           0u};
  static_assert(sizeof(ResolveParams) == 30u * sizeof(uint32_t));
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  const bool direct = direct_color_source_ != nullptr;
  if (direct &&
      static_cast<MetalRenderTarget*>(direct_color_source_)->active_vrs_map()) {
    ExpandVrsRenderTarget(command_buffer,
                          static_cast<RenderTarget*>(direct_color_source_));
  }
  id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
  encoder.label = direct ? @"rtcache:direct-color-packed-resolve"
                         : @"rtcache:canonical-color-packed-resolve";
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)(
          direct ? direct_color_packed_pipelines_[direct_color_variant_]
                 : canonical_color_packed_resolve_pipeline_);
  if (scatter && forward && (dest_bpp_log2 == 2u || dest_bpp_log2 == 3u)) {
    static constexpr const char* kDirectFwdNames[8] = {
        "resolve_direct_color_packed_fwd_1x",
        "resolve_direct_color_packed_fwd_ms",
        "resolve_direct_color_packed_fwd_64_1x",
        "resolve_direct_color_packed_fwd_64_ms",
        "resolve_direct_color_packed_fwd_raw_1x",
        "resolve_direct_color_packed_fwd_raw_ms",
        "resolve_direct_color_packed_fwd_64_raw_1x",
        "resolve_direct_color_packed_fwd_64_raw_ms",
    };
    void*& fwd_slot =
        direct ? direct_color_packed_fwd_pipelines_[direct_color_variant_]
               : canonical_color_packed_fwd_pipeline_;
    if (EnsureResolveForwardPipeline(
            fwd_slot, direct ? kDirectFwdNames[direct_color_variant_]
                             : "resolve_canonical_color_packed_fwd")) {
      pipeline = (__bridge id<MTLComputePipelineState>)fwd_slot;
      BindResolveForward((__bridge void*)encoder, *forward);
    }
  }
  [encoder setComputePipelineState:pipeline];
  if (direct) {
    [encoder setTexture:(__bridge id<MTLTexture>)direct_color_texture_
                atIndex:0];
    [encoder setBytes:&direct_color_source_info_
               length:sizeof(direct_color_source_info_)
              atIndex:3];
  } else {
    [encoder setBuffer:(__bridge id<MTLBuffer>)canonical_edram_
                offset:0
               atIndex:0];
  }
  [encoder setBuffer:(__bridge id<MTLBuffer>)destination_buffer
              offset:0
             atIndex:1];
  [encoder setBytes:&params length:sizeof(params) atIndex:2];
  MTLSize threads = MTLSizeMake(8, 8, 1);
  MTLSize groups = MTLSizeMake((width + 7u) / 8u, (height + 7u) / 8u, 1);
  [encoder dispatchThreadgroups:groups threadsPerThreadgroup:threads];
  [encoder endEncoding];
  return true;
}

bool MetalRenderTargetCache::PerformCanonicalResolveClear(
    const void* command_buffer, uint32_t span_base,
    uint32_t row_length_used, uint32_t rows, uint32_t span_pitch,
    uint32_t base_tiles, uint32_t surface_pitch_tiles,
    uint32_t msaa_samples, bool is_depth, bool is_64bpp,
    uint32_t source_x, uint32_t source_y, uint32_t width, uint32_t height,
    uint32_t clear_lo, uint32_t clear_hi) {
  if (!sample_edram_raster_enabled_ || !canonical_edram_ || !command_buffer ||
      !width || !height || !row_length_used || !rows ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  if (HasAnyPendingPassLoad() && !FlushAllPendingPassLoads(command_buffer)) {
    return false;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!canonical_resolve_clear_pipeline_) {
    id<MTLLibrary> library =
        (__bridge id<MTLLibrary>)canonical_materialize_library_;
    id<MTLFunction> function =
        [library newFunctionWithName:@"resolve_canonical_clear"];
    NSError* error = nil;
    id<MTLComputePipelineState> pipeline =
        [device newComputePipelineStateWithFunction:function error:&error];
    if (!pipeline) {
      XELOGE("MetalRenderTargetCache: canonical resolve clear pipeline "
             "failed: {}",
             error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    canonical_resolve_clear_pipeline_ = (__bridge_retained void*)pipeline;
  }
  // When the clear rectangle covers whole tiles matching the span exactly,
  // resolve_canonical_clear overwrites every word of every span tile, so
  // packing dirty attachments beforehand moves bytes that are immediately
  // discarded. XE_METAL_RESOLVE_CLEAR_SKIP_PACK=0 restores the pre-clear pack.
  const bool s_skip_whole_pack = GetMetalEnvFlags().resolve_clear_skip_pack;
  const uint32_t clear_tile_w =
      (is_64bpp ? (xenos::kEdramTileWidthSamples >> 1u)
                : xenos::kEdramTileWidthSamples) >>
      uint32_t(msaa_samples >= uint32_t(xenos::MsaaSamples::k4X));
  const uint32_t clear_tile_h =
      xenos::kEdramTileHeightSamples >>
      uint32_t(msaa_samples >= uint32_t(xenos::MsaaSamples::k2X));
  const bool overwrites_all_span_tiles =
      s_skip_whole_pack && clear_tile_w && clear_tile_h &&
      (source_x % clear_tile_w) == 0 && (width % clear_tile_w) == 0 &&
      (source_y % clear_tile_h) == 0 && (height % clear_tile_h) == 0 &&
      (width / clear_tile_w) == row_length_used &&
      (height / clear_tile_h) == rows &&
      span_pitch == surface_pitch_tiles &&
      span_base == ((base_tiles + (source_y / clear_tile_h) * surface_pitch_tiles +
                     (source_x / clear_tile_w)) &
                    (xenos::kEdramTileCount - 1u));
  // Lazy whole-tile canonical clear (XE_METAL_LAZY_CANONICAL_CLEAR=0 rolls
  // back): when every word of every span tile is overwritten uniformly with
  // (clear_lo, eff_hi), defer writing canonical_edram_. If the next draw
  // consumes the tiles via ClearLoad / overwrite-skip, the canonical clear
  // kernel never runs at all; any canonical reader flushes them first via
  // clear_canonical_tiles_range.
  const bool s_lazy_clear = GetMetalEnvFlags().lazy_canonical_clear;
  const bool defer_lazy_clear = s_lazy_clear && overwrites_all_span_tiles;
  if (!overwrites_all_span_tiles &&
      !PrepareCanonicalEdramForResolve(span_base, row_length_used, rows,
                                       span_pitch)) {
    return false;
  }
  if (defer_lazy_clear) {
    ++pack_census_.lazy_clears_deferred;
  } else {
    EdramSurfaceParams surface{
        base_tiles, surface_pitch_tiles, msaa_samples, uint32_t(is_depth),
        uint32_t(!is_depth && is_64bpp),
        canonical_edram_size() / uint32_t(sizeof(uint32_t))};
    struct ClearParams {
      EdramSurfaceParams surface;
      uint32_t source_x, source_y, width, height, clear_lo, clear_hi;
    } params{surface, source_x, source_y, width, height, clear_lo, clear_hi};
    static_assert(sizeof(ClearParams) == 12u * sizeof(uint32_t));
    id<MTLCommandBuffer> command =
        (__bridge id<MTLCommandBuffer>)command_buffer;
    id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
    encoder.label = is_depth ? @"rtcache:canonical-resolve-clear-depth"
                             : @"rtcache:canonical-resolve-clear-color";
    id<MTLComputePipelineState> pipeline =
        (__bridge id<MTLComputePipelineState>)canonical_resolve_clear_pipeline_;
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:(__bridge id<MTLBuffer>)canonical_edram_
                offset:0
               atIndex:0];
    [encoder setBytes:&params length:sizeof(params) atIndex:1];
    // The kernel clears every host pixel of the guest rectangle at the draw
    // resolution scale.
    uint32_t host_width = width * draw_resolution_scale_x();
    uint32_t host_height = height * draw_resolution_scale_y();
    MTLSize threads = MTLSizeMake(8, 8, 1);
    MTLSize groups = MTLSizeMake((host_width + 7u) / 8u,
                                 (host_height + 7u) / 8u, 1u << msaa_samples);
    [encoder dispatchThreadgroups:groups threadsPerThreadgroup:threads];
    [encoder endEncoding];
  }
  // SynchronizeCanonical intentionally keeps the attachment it packed as a
  // clean cache. The clear is a new canonical producer, so invalidate every
  // cached attachment over the exact (possibly wrapped) resolve rows. Without
  // this, reusing that attachment may skip materialization and expose its
  // pre-clear contents.
  if (MetalCommandProcessor::PassCensusEnabled()) {
    ++pack_census_.clears;
    pack_census_.clear_tiles += uint64_t(row_length_used) * rows;
    // Whole tiles: the guest rectangle starts and ends on tile edges (80x16
    // samples; 8 pixel rows per tile with MSAA), so no tile keeps pre-clear
    // samples and the pre-clear pack moved bytes the clear overwrote.
    const uint32_t tile_h = msaa_samples ? 8u : 16u;
    const uint32_t tile_w = msaa_samples >= 2 ? 40u : 80u;
    if (!(source_x % tile_w) && !(width % tile_w) && !(source_y % tile_h) &&
        !(height % tile_h)) {
      ++pack_census_.clears_whole_tiles;
    }
    for (uint32_t row = 0; row < rows; ++row) {
      for (uint32_t i = 0; i < row_length_used; ++i) {
        census_clear_tiles_[(span_base + row * span_pitch + i) &
                            (xenos::kEdramTileCount - 1u)] = 1;
      }
    }
  }
  {
    // Whole-tile clears leave every covered tile uniformly (clear_lo,
    // eff_hi) in canonical; a partial clear leaves mixed content.
    const uint32_t tile_h = msaa_samples ? 8u : 16u;
    const uint32_t tile_w =
        (is_64bpp ? (xenos::kEdramTileWidthSamples >> 1u)
                  : xenos::kEdramTileWidthSamples) >>
        uint32_t(msaa_samples >= 2u);
    const uint32_t eff_hi = (!is_depth && is_64bpp) ? clear_hi : clear_lo;
    // Whole tile rows from x = 0 reaching into the last tile column of the
    // span: the surface's own pixels are then uniform. A surface narrower
    // than its pitch (FEAR: 768 px over 10 tiles = 800) leaves the pitch
    // padding of the last column untouched by the clear; those bytes belong
    // to no pixel of this surface and are published neither by its resolves
    // nor read by its draws, so a clear load that also clears them is still
    // the surface the guest sees. A clear that starts past x = 0, skips tile
    // columns or covers partial rows leaves mixed content.
    const bool whole_tiles =
        defer_lazy_clear ||
        (source_x == 0 && !(source_y % tile_h) && !(height % tile_h) &&
         width + tile_w > row_length_used * tile_w);
    for (uint32_t row = 0; row < rows; ++row) {
      uint32_t start =
          (span_base + row * span_pitch) & (xenos::kEdramTileCount - 1u);
      uint32_t first_length =
          std::min(row_length_used, xenos::kEdramTileCount - start);
      SetTileClear(start, start + first_length, whole_tiles, clear_lo, eff_hi,
                   defer_lazy_clear);
      if (is_depth) {
        const bool clear_stencil_nz = (clear_lo & 0xFFu) != 0u;
        if (whole_tiles) {
          SetTileStencilNonZero(start, start + first_length, clear_stencil_nz);
        } else if (clear_stencil_nz) {
          SetTileStencilNonZero(start, start + first_length, true);
        }
      } else {
        SetTileStencilNonZero(start, start + first_length, true);
      }
      if (first_length < row_length_used) {
        SetTileClear(0u, row_length_used - first_length, whole_tiles, clear_lo,
                     eff_hi, defer_lazy_clear);
        if (is_depth) {
          const bool clear_stencil_nz = (clear_lo & 0xFFu) != 0u;
          if (whole_tiles) {
            SetTileStencilNonZero(0u, row_length_used - first_length,
                                  clear_stencil_nz);
          } else if (clear_stencil_nz) {
            SetTileStencilNonZero(0u, row_length_used - first_length, true);
          }
        } else {
          SetTileStencilNonZero(0u, row_length_used - first_length, true);
        }
      }
    }
  }
  for (uint32_t row = 0; row < rows; ++row) {
    uint32_t start =
        (span_base + row * span_pitch) & (xenos::kEdramTileCount - 1u);
    uint32_t first_length =
        std::min(row_length_used, xenos::kEdramTileCount - start);
    canonical_authority_.MarkCanonical(start, start + first_length,
                                       ++canonical_authority_order_);
    if (first_length < row_length_used) {
      canonical_authority_.MarkCanonical(0u, row_length_used - first_length,
                                         ++canonical_authority_order_);
    }
  }
  return true;
}

void MetalRenderTargetCache::SetTileClear(uint32_t start_tiles,
                                          uint32_t end_tiles, bool uniform,
                                          uint32_t lo, uint32_t hi,
                                          bool canonical_dirty) {
  if (end_tiles <= start_tiles) {
    return;
  }
  const uint32_t length =
      std::min(end_tiles - start_tiles, uint32_t(xenos::kEdramTileCount));
  for (uint32_t i = 0; i < length; ++i) {
    tile_clear_[(start_tiles + i) & (xenos::kEdramTileCount - 1u)] =
        TileClear{lo, hi, uint8_t(uniform ? 1u : 0u),
                  uint8_t(canonical_dirty ? 1u : 0u)};
  }
}

void MetalRenderTargetCache::SetTileStencilNonZero(uint32_t start_tiles,
                                                   uint32_t end_tiles,
                                                   bool may_be_nonzero) {
  if (end_tiles <= start_tiles) {
    return;
  }
  const uint32_t length =
      std::min(end_tiles - start_tiles, uint32_t(xenos::kEdramTileCount));
  const uint8_t value = may_be_nonzero ? 1u : 0u;
  for (uint32_t i = 0; i < length; ++i) {
    tile_stencil_nonzero_[(start_tiles + i) & (xenos::kEdramTileCount - 1u)] =
        value;
  }
}

bool MetalRenderTargetCache::SpanMayHaveNonZeroStencil(
    uint32_t span_base, uint32_t row_length_used, uint32_t rows,
    uint32_t span_pitch) const {
  if (!row_length_used || !rows) {
    return false;
  }
  const uint32_t capped_row =
      std::min(row_length_used, uint32_t(xenos::kEdramTileCount));
  for (uint32_t row = 0; row < rows; ++row) {
    const uint32_t row_start =
        (span_base + row * span_pitch) & (xenos::kEdramTileCount - 1u);
    for (uint32_t i = 0; i < capped_row; ++i) {
      if (tile_stencil_nonzero_[(row_start + i) &
                                (xenos::kEdramTileCount - 1u)]) {
        return true;
      }
    }
  }
  return false;
}

bool MetalRenderTargetCache::HasLazyCanonicalClears(uint32_t start_tiles,
                                                    uint32_t end_tiles) const {
  if (end_tiles <= start_tiles) {
    return false;
  }
  const uint32_t length =
      std::min(end_tiles - start_tiles, uint32_t(xenos::kEdramTileCount));
  for (uint32_t i = 0; i < length; ++i) {
    if (tile_clear_[(start_tiles + i) & (xenos::kEdramTileCount - 1u)]
            .canonical_dirty) {
      return true;
    }
  }
  return false;
}

bool MetalRenderTargetCache::FlushLazyCanonicalClears(
    const void* command_buffer, uint32_t start_tiles, uint32_t end_tiles) {
  if (end_tiles <= start_tiles) {
    return true;
  }
  const uint32_t total_len =
      std::min(end_tiles - start_tiles, uint32_t(xenos::kEdramTileCount));
  const uint32_t wrapped_start = start_tiles & (xenos::kEdramTileCount - 1u);
  const uint32_t first_len =
      std::min(total_len, uint32_t(xenos::kEdramTileCount) - wrapped_start);
  if (first_len < total_len) {
    return FlushLazyCanonicalClears(command_buffer, wrapped_start,
                                    wrapped_start + first_len) &&
           FlushLazyCanonicalClears(command_buffer, 0u, total_len - first_len);
  }
  start_tiles = wrapped_start;
  end_tiles = wrapped_start + first_len;
  if (!HasLazyCanonicalClears(start_tiles, end_tiles)) {
    return true;
  }
  if (!command_buffer || !canonical_edram_ ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  if (!canonical_clear_tiles_pipeline_) {
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
    id<MTLLibrary> library =
        (__bridge id<MTLLibrary>)canonical_materialize_library_;
    id<MTLFunction> function =
        [library newFunctionWithName:@"clear_canonical_tiles_range"];
    NSError* error = nil;
    id<MTLComputePipelineState> pipeline =
        function ? [device newComputePipelineStateWithFunction:function
                                                         error:&error]
                 : nil;
    if (!pipeline) {
      XELOGE("MetalRenderTargetCache: clear_canonical_tiles_range pipeline "
             "failed: {}",
             error ? error.localizedDescription.UTF8String : "no function");
      return false;
    }
    canonical_clear_tiles_pipeline_ = (__bridge_retained void*)pipeline;
  }
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)canonical_clear_tiles_pipeline_;
  id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
  encoder.label = @"rtcache:flush-lazy-canonical-clears";
  [encoder setComputePipelineState:pipeline];
  [encoder setBuffer:(__bridge id<MTLBuffer>)canonical_edram_
              offset:0
             atIndex:0];
  const uint32_t words_per_tile =
      edram_tile_width_samples() * edram_tile_height_samples();
  const uint32_t total_words =
      canonical_edram_size() / uint32_t(sizeof(uint32_t));
  const NSUInteger threads =
      std::min<NSUInteger>(pipeline.maxTotalThreadsPerThreadgroup, 256u);
  uint32_t t = start_tiles;
  while (t < end_tiles) {
    if (!tile_clear_[t].canonical_dirty) {
      ++t;
      continue;
    }
    const uint32_t lo = tile_clear_[t].lo;
    const uint32_t hi = tile_clear_[t].hi;
    const uint32_t run_start = t;
    while (t < end_tiles && tile_clear_[t].canonical_dirty &&
           tile_clear_[t].lo == lo && tile_clear_[t].hi == hi) {
      tile_clear_[t].canonical_dirty = 0;
      ++t;
    }
    const uint32_t tile_count = t - run_start;
    struct ClearTilesRangeParams {
      uint32_t start_tile;
      uint32_t tile_count;
      uint32_t clear_lo;
      uint32_t clear_hi;
      uint32_t words;
    } params{run_start, tile_count, lo, hi, total_words};
    [encoder setBytes:&params length:sizeof(params) atIndex:1];
    const uint32_t total_pairs = (tile_count * words_per_tile) >> 1u;
    [encoder dispatchThreads:MTLSizeMake(total_pairs, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(threads, 1, 1)];
    ++pack_census_.lazy_clears_flushed;
  }
  [encoder endEncoding];
  return true;
}

bool MetalRenderTargetCache::AttachmentHasTilesOutside(
    MetalEdramAuthorityTracker::AttachmentId attachment, uint32_t rt_base_tiles,
    uint32_t rt_tex_end_tiles, uint32_t start_tiles, uint32_t end_tiles) const {
  if (!attachment || rt_tex_end_tiles <= rt_base_tiles) {
    return false;
  }
  rt_tex_end_tiles =
      std::min(rt_tex_end_tiles, uint32_t(xenos::kEdramTileCount));
  auto owned_by_attachment = [&](uint32_t t) {
    const auto& state = canonical_authority_.tile(t);
    if (state.location == MetalEdramAuthorityTracker::Location::kAttachment) {
      return state.authority_attachment == attachment;
    }
    if (state.location == MetalEdramAuthorityTracker::Location::kCanonical) {
      return state.clean_attachment == attachment;
    }
    return false;
  };
  for (uint32_t t = rt_base_tiles; t < start_tiles && t < rt_tex_end_tiles;
       ++t) {
    if (owned_by_attachment(t)) {
      return true;
    }
  }
  for (uint32_t t = std::max(rt_base_tiles, end_tiles); t < rt_tex_end_tiles;
       ++t) {
    if (owned_by_attachment(t)) {
      return true;
    }
  }
  return false;
}

namespace {
// Mirrors xe_gamma_byte_to_linear (metal_edram_msl.h) in float, evaluated
// with the division and with a reciprocal multiply; a byte whose 16-bit
// unorm quantization differs between the two is not reproducible.
bool GammaByteTo16(uint32_t byte, uint32_t* out) {
  const float b = float(byte);
  float num, den;
  if (b < 64.0f) {
    num = b + 0.5f;
    den = 1023.0f;
  } else if (b < 96.0f) {
    num = b - 31.5f;
    den = 511.5f;
  } else if (b < 192.0f) {
    num = b - 63.5f;
    den = 255.75f;
  } else {
    num = b - 127.5f;
    den = 127.875f;
  }
  const float v1 = num / den;
  const float v2 = num * (1.0f / den);
  auto quantize = [](float v) {
    v = std::min(std::max(v, 0.0f), 1.0f);
    return uint32_t(std::lrint(double(v) * 65535.0));
  };
  const uint32_t q1 = quantize(v1), q2 = quantize(v2);
  if (q1 != q2) {
    return false;
  }
  // Also guard a half-way case where the GPU's own rounding could tip.
  const double exact = double(v1) * 65535.0;
  if (std::fabs(exact - std::floor(exact) - 0.5) < 1e-3) {
    return false;
  }
  *out = q1;
  return true;
}
// Mirrors xe_f20e4_to_f32.
float F20E4ToF32(uint32_t f24) {
  f24 &= 0xFFFFFFu;
  if (f24 == 0u) {
    return 0.0f;
  }
  uint32_t mantissa = f24 & 0xFFFFFu;
  uint32_t exponent = f24 >> 20;
  if (exponent == 0u) {
    uint32_t lz = uint32_t(__builtin_clz(mantissa)) - 11u;
    exponent = 1u - lz;
    mantissa = (mantissa << lz) & 0xFFFFFu;
  }
  const uint32_t bits = ((exponent + 112u) << 23) | (mantissa << 3);
  float f;
  std::memcpy(&f, &bits, sizeof(f));
  return f;
}
// Mirrors xe_7e3_to_f32 (metal_edram_msl.h). Every 7e3 value is exact in IEEE
// float16 and float32.
float F7E3ToF32(uint32_t value) {
  value &= 0x3FFu;
  if (value == 0u) {
    return 0.0f;
  }
  uint32_t mantissa = value & 0x7Fu;
  uint32_t exponent = value >> 7u;
  if (exponent == 0u) {
    uint32_t lz = uint32_t(__builtin_clz(mantissa)) - 24u;
    exponent = 1u - lz;
    mantissa = (mantissa << lz) & 0x7Fu;
  }
  const uint32_t bits = ((exponent + 124u) << 23u) | (mantissa << 16u);
  float f;
  std::memcpy(&f, &bits, sizeof(f));
  return f;
}
// Finite IEEE float16 (excluding exponent 31 and -0.0) -> exact float32.
bool F16FiniteToF32(uint32_t h, float* out) {
  h &= 0xFFFFu;
  if ((h & 0x7C00u) == 0x7C00u || h == 0x8000u) {
    return false;
  }
  if (h == 0u) {
    *out = 0.0f;
    return true;
  }
  const uint32_t sign = (h & 0x8000u) << 16u;
  uint32_t exp = (h >> 10u) & 0x1Fu;
  uint32_t mant = h & 0x3FFu;
  if (exp == 0u) {
    uint32_t lz = uint32_t(__builtin_clz(mant)) - 21u;
    exp = 1u - lz;
    mant = (mant << lz) & 0x3FFu;
  }
  const uint32_t bits = sign | ((exp + 112u) << 23u) | (mant << 13u);
  std::memcpy(out, &bits, sizeof(bits));
  return true;
}
bool F32FiniteNonNegZero(uint32_t bits, float* out) {
  if ((bits & 0x7F800000u) == 0x7F800000u || bits == 0x80000000u) {
    return false;
  }
  std::memcpy(out, &bits, sizeof(bits));
  return true;
}
}  // namespace

bool MetalRenderTargetCache::ComputeClearLoadValue(const RenderTargetKey& key,
                                                   uint32_t lo, uint32_t hi,
                                                   PendingClearLoad* out) {
  if (key.is_depth) {
    const uint32_t d24 = lo >> 8;
    float depth;
    if (key.GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8) {
      depth = F20E4ToF32(d24) * 0.5f;
    } else {
      // xe_unorm24_to_f32: a power-of-two scale, exact on both sides.
      depth = float(d24 + (d24 >> 23)) * (1.0f / 16777216.0f);
    }
    out->depth = double(depth);
    out->stencil = lo & 0xFFu;
    return true;
  }
  switch (key.GetColorFormat()) {
    case xenos::ColorRenderTargetFormat::k_8_8_8_8: {
      // xe_unpack_8888 into RGBA8Unorm: byte / 255, exact.
      for (uint32_t c = 0; c < 4; ++c) {
        out->color[c] = double((lo >> (8u * c)) & 0xFFu) / 255.0;
      }
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA: {
      // xe_unpack_color32_working_gamma into RGBA16Unorm.
      for (uint32_t c = 0; c < 3; ++c) {
        uint32_t q;
        if (!GammaByteTo16((lo >> (8u * c)) & 0xFFu, &q)) {
          return false;
        }
        out->color[c] = double(q) / 65535.0;
      }
      out->color[3] = double(lo >> 24) / 255.0;
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_2_10_10_10:
    case xenos::ColorRenderTargetFormat::k_2_10_10_10_AS_10_10_10_10: {
      out->color[0] = double(lo & 0x3FFu) / 1023.0;
      out->color[1] = double((lo >> 10u) & 0x3FFu) / 1023.0;
      out->color[2] = double((lo >> 20u) & 0x3FFu) / 1023.0;
      out->color[3] = double(lo >> 30u) / 3.0;
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT:
    case xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT_AS_16_16_16_16: {
      out->color[0] = double(F7E3ToF32(lo));
      out->color[1] = double(F7E3ToF32(lo >> 10u));
      out->color[2] = double(F7E3ToF32(lo >> 20u));
      out->color[3] = double(float(lo >> 30u) / 3.0f);
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_16_16: {
      out->color[0] =
          double(float(int16_t(lo & 0xFFFFu)) * (1.0f / 1024.0f));
      out->color[1] = double(float(int16_t(lo >> 16u)) * (1.0f / 1024.0f));
      out->color[2] = 0.0;
      out->color[3] = 1.0;
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_16_16_16_16: {
      out->color[0] =
          double(float(int16_t(lo & 0xFFFFu)) * (1.0f / 1024.0f));
      out->color[1] = double(float(int16_t(lo >> 16u)) * (1.0f / 1024.0f));
      out->color[2] =
          double(float(int16_t(hi & 0xFFFFu)) * (1.0f / 1024.0f));
      out->color[3] = double(float(int16_t(hi >> 16u)) * (1.0f / 1024.0f));
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_16_16_FLOAT: {
      float r, g;
      if (!F16FiniteToF32(lo, &r) || !F16FiniteToF32(lo >> 16u, &g)) {
        return false;
      }
      out->color[0] = double(r);
      out->color[1] = double(g);
      out->color[2] = 0.0;
      out->color[3] = 0.0;
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_16_16_16_16_FLOAT: {
      float r, g, b, a;
      if (!F16FiniteToF32(lo, &r) || !F16FiniteToF32(lo >> 16u, &g) ||
          !F16FiniteToF32(hi, &b) || !F16FiniteToF32(hi >> 16u, &a)) {
        return false;
      }
      out->color[0] = double(r);
      out->color[1] = double(g);
      out->color[2] = double(b);
      out->color[3] = double(a);
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_32_FLOAT: {
      float r;
      if (!F32FiniteNonNegZero(lo, &r)) {
        return false;
      }
      out->color[0] = double(r);
      out->color[1] = 0.0;
      out->color[2] = 0.0;
      out->color[3] = 0.0;
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_32_32_FLOAT: {
      float r, g;
      if (!F32FiniteNonNegZero(lo, &r) || !F32FiniteNonNegZero(hi, &g)) {
        return false;
      }
      out->color[0] = double(r);
      out->color[1] = double(g);
      out->color[2] = 0.0;
      out->color[3] = 0.0;
      return true;
    }
    default:
      return false;
  }
}

bool MetalRenderTargetCache::HasPendingClearLoad(uint32_t color_index) const {
  return color_index < xenos::kMaxColorRenderTargets &&
         pending_clear_load_[color_index + 1u].valid;
}

bool MetalRenderTargetCache::HasPendingDepthClearLoad() const {
  return pending_clear_load_[0].valid;
}

bool MetalRenderTargetCache::TakePendingClearLoad(uint32_t color_index,
                                                  double clear_color[4],
                                                  bool* is_overwrite_out,
                                                  bool* preserve_outside_out) {
  if (color_index >= xenos::kMaxColorRenderTargets) {
    return false;
  }
  PendingClearLoad& pending = pending_clear_load_[color_index + 1u];
  if (!pending.valid) {
    return false;
  }
  RenderTarget* const* used = last_update_used_render_targets();
  if (GetCanonicalAttachmentId(used[color_index + 1u]) != pending.attachment) {
    // Not the attachment the deferral was made for: never clear it.
    return false;
  }
  for (uint32_t c = 0; c < 4; ++c) {
    clear_color[c] = pending.color[c];
  }
  if (is_overwrite_out) {
    *is_overwrite_out = pending.is_overwrite;
  }
  if (preserve_outside_out) {
    *preserve_outside_out = pending.preserve_outside;
  }
  if (pending.is_overwrite && pending.end_tiles > pending.start_tiles) {
    // Skipped packs + materializes: this attachment becomes sole authority.
    canonical_authority_.MarkAttachment(pending.attachment, pending.start_tiles,
                                        pending.end_tiles,
                                        ++canonical_authority_order_);
    SetTileClear(pending.start_tiles, pending.end_tiles, false, 0, 0);
  } else {
    static_cast<MetalRenderTarget*>(used[color_index + 1u])
        ->set_half_pixel_offset_fill_axes(0);
  }
  for (const auto& operation : pending.operations) {
    if (operation.kind ==
        MetalEdramAuthorityTracker::SyncKind::kMaterializeFromCanonical) {
      pack_census_.clear_load_tiles +=
          operation.end_tiles - operation.start_tiles;
    }
  }
  ++pack_census_.clear_loads;
  pending.valid = false;
  pending.is_overwrite = false;
  pending.preserve_outside = false;
  pending.operations.clear();
  return true;
}

bool MetalRenderTargetCache::TakePendingDepthClearLoad(
    double* clear_depth, uint32_t* clear_stencil, bool* is_overwrite_out,
    bool* clear_stencil_zero_out, bool* preserve_outside_out) {
  PendingClearLoad& pending = pending_clear_load_[0];
  if (!pending.valid) {
    return false;
  }
  RenderTarget* const* used = last_update_used_render_targets();
  if (GetCanonicalAttachmentId(used[0]) != pending.attachment) {
    return false;
  }
  *clear_depth = pending.depth;
  *clear_stencil = pending.stencil;
  if (is_overwrite_out) {
    *is_overwrite_out = pending.is_overwrite;
  }
  if (clear_stencil_zero_out) {
    *clear_stencil_zero_out = pending.clear_stencil_zero;
  }
  if (preserve_outside_out) {
    *preserve_outside_out = pending.preserve_outside;
  }
  if (pending.is_overwrite && pending.end_tiles > pending.start_tiles) {
    canonical_authority_.MarkAttachment(pending.attachment, pending.start_tiles,
                                        pending.end_tiles,
                                        ++canonical_authority_order_);
    SetTileClear(pending.start_tiles, pending.end_tiles, false, 0, 0);
  } else {
    static_cast<MetalRenderTarget*>(used[0])
        ->set_half_pixel_offset_fill_axes(0);
  }
  // The pass opens on this clear: a pack since the deferral may have cached
  // the stencil it replaces.
  InvalidateMsaaStencilCache(
      static_cast<MetalRenderTarget*>(used[0])->msaa_texture(),
      kMsaaStencilClearLoad);
  for (const auto& operation : pending.operations) {
    if (operation.kind ==
        MetalEdramAuthorityTracker::SyncKind::kMaterializeFromCanonical) {
      pack_census_.clear_load_tiles +=
          operation.end_tiles - operation.start_tiles;
    }
  }
  ++pack_census_.clear_loads;
  pending.valid = false;
  pending.is_overwrite = false;
  pending.preserve_outside = false;
  pending.operations.clear();
  return true;
}

bool MetalRenderTargetCache::FlushPendingClearLoad(uint32_t slot,
                                                   const void* command_buffer) {
  PendingClearLoad& pending = pending_clear_load_[slot];
  if (!pending.valid) {
    return true;
  }
  pending.valid = false;
  ++pack_census_.clear_load_flushes;
  bool ok = command_buffer != nullptr;
  for (const auto& operation : pending.operations) {
    if (!ok || !EncodeCanonicalAuthorityOperation(command_buffer, operation)) {
      ok = false;
      break;
    }
  }
  pending.operations.clear();
  if (!ok) {
    XELOGE(
        "MetalRenderTargetCache: deferred materialize for attachment {:016X} "
        "could not be encoded; forgetting authority",
        pending.attachment);
    canonical_authority_.ResetUnknown();
    ResetTileClears();
    ResetTileClears();
  }
  return ok;
}

bool MetalRenderTargetCache::FlushPendingClearLoads(const void* command_buffer,
                                                    uint32_t bound_color_mask,
                                                    bool depth_bound) {
  bool ok = true;
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    if (pending_clear_load_[i + 1u].valid && !(bound_color_mask & (1u << i))) {
      ok = FlushPendingClearLoad(i + 1u, command_buffer) && ok;
    }
  }
  if (pending_clear_load_[0].valid && !depth_bound) {
    ok = FlushPendingClearLoad(0, command_buffer) && ok;
  }
  return ok;
}

bool MetalRenderTargetCache::HasAnyPendingPassLoad() const {
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    if (pending_clear_load_[slot].valid || pending_in_pass_mat_[slot].valid) {
      return true;
    }
  }
  return false;
}

bool MetalRenderTargetCache::HasPendingDepthPassLoad() const {
  return pending_clear_load_[0].valid || pending_in_pass_mat_[0].valid;
}

bool MetalRenderTargetCache::PerformAttachmentColorResolveClear(
    const void* command_buffer, uint32_t span_base, uint32_t row_length_used,
    uint32_t rows, uint32_t span_pitch, uint32_t base_tiles,
    uint32_t surface_pitch_tiles, uint32_t msaa_samples, bool is_64bpp,
    uint32_t source_x, uint32_t source_y, uint32_t width, uint32_t height,
    uint32_t clear_lo, uint32_t clear_hi) {
  if (!sample_edram_raster_enabled_ || !command_buffer ||
      !width || !height || !row_length_used || !rows ||
      span_base >= xenos::kEdramTileCount ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  if (HasAnyPendingPassLoad() && !FlushAllPendingPassLoads(command_buffer)) {
    return false;
  }
  // Engagement census, logged at powers of two.
  static uint64_t s_attempts = 0, s_taken = 0;
  ++s_attempts;
  // The canonical clear wraps at the end of EDRAM; the attachment does not.
  for (uint32_t row = 0; row < rows; ++row) {
    if (uint64_t(span_base) + uint64_t(row) * span_pitch + row_length_used >
        xenos::kEdramTileCount) {
      return false;
    }
  }
  // The attachment holding the newest value of the first tile must hold the
  // newest value of every span tile, so that clearing the rectangle in it
  // leaves it the exact authority for the whole span.
  auto newest = [&](uint32_t t) -> MetalEdramAuthorityTracker::AttachmentId {
    const MetalEdramAuthorityTracker::TileState& state =
        canonical_authority_.tile(t);
    if (state.location == MetalEdramAuthorityTracker::Location::kAttachment) {
      return state.authority_attachment;
    }
    if (state.location == MetalEdramAuthorityTracker::Location::kCanonical) {
      return state.clean_attachment;
    }
    return 0;
  };
  const MetalEdramAuthorityTracker::AttachmentId attachment = newest(span_base);
  if (!attachment) {
    return false;
  }
  for (uint32_t row = 0; row < rows; ++row) {
    const uint32_t row_start = span_base + row * span_pitch;
    for (uint32_t t = row_start; t < row_start + row_length_used; ++t) {
      if (newest(t) != attachment) {
        return false;
      }
    }
  }
  RenderTarget* render_target = FindCanonicalAttachment(attachment);
  if (!render_target) {
    return false;
  }
  const RenderTargetKey& key = render_target->key();
  const xenos::ColorRenderTargetFormat color_format = key.GetColorFormat();
  if (key.is_depth || key.base_tiles != base_tiles ||
      key.GetPitchTiles() != surface_pitch_tiles ||
      uint32_t(key.msaa_samples) != msaa_samples ||
      key.Is64bpp() != is_64bpp ||
      IsCanonicalColorRawViewFormat(color_format) ||
      !IsCanonicalColorFormatSupported(color_format)) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  const bool ms = target->msaa_texture() != nullptr;
  id<MTLTexture> texture = ms ? (__bridge id<MTLTexture>)target->msaa_texture()
                              : (__bridge id<MTLTexture>)target->texture();
  if (!texture) {
    return false;
  }
  // Host pixels the canonical clear writes: the guest rectangle at the draw
  // resolution scale, in the surface's (= the attachment's) pixel space.
  const uint32_t x0 = source_x * draw_resolution_scale_x();
  const uint32_t y0 = source_y * draw_resolution_scale_y();
  const uint32_t w = width * draw_resolution_scale_x();
  const uint32_t h = height * draw_resolution_scale_y();
  if (uint64_t(x0) + w > texture.width || uint64_t(y0) + h > texture.height) {
    return false;
  }
  // Compressible / MSAA whole-tile attachment clear deferral
  // (XE_METAL_ATTACHMENT_CLEAR_LOAD=0 rolls back): when the attachment has no
  // ShaderWrite (compressible 1x or MSAA) and this clear covers whole tiles of
  // the entire owned span with a ClearLoad-exact value, falling back to
  // PerformCanonicalResolveClear records a zero-GPU-cost lazy clear so the
  // next draw pass opens with MTLLoadActionClear instead of running a separate
  // Load+Draw+Store clear pass.
  const auto& env = GetMetalEnvFlags();
  const bool s_attachment_clear_load = env.attachment_clear_load;
  const bool s_lazy_clear_for_att = env.lazy_canonical_clear;
  const bool s_skip_whole_pack_for_att = env.resolve_clear_skip_pack;
  PendingClearLoad clear_load_val;
  const bool clear_load_exact =
      ComputeClearLoadValue(key, clear_lo, clear_hi, &clear_load_val);
  if (s_attachment_clear_load && s_lazy_clear_for_att &&
      s_skip_whole_pack_for_att && clear_load_exact &&
      (ms || !(texture.usage & MTLTextureUsageShaderWrite)) &&
      row_length_used == span_pitch && span_pitch == surface_pitch_tiles) {
    const uint32_t clear_tile_w =
        (is_64bpp ? (xenos::kEdramTileWidthSamples >> 1u)
                  : xenos::kEdramTileWidthSamples) >>
        uint32_t(msaa_samples >= uint32_t(xenos::MsaaSamples::k4X));
    const uint32_t clear_tile_h =
        xenos::kEdramTileHeightSamples >>
        uint32_t(msaa_samples >= uint32_t(xenos::MsaaSamples::k2X));
    const uint32_t span_end = span_base + rows * span_pitch;
    const uint32_t tile_h_host = clear_tile_h * draw_resolution_scale_y();
    const uint32_t tex_tile_rows =
        tile_h_host ? (uint32_t(texture.height) + tile_h_host - 1u) / tile_h_host
                    : 0u;
    const uint32_t rt_tex_end = std::min<uint32_t>(
        base_tiles + tex_tile_rows * surface_pitch_tiles,
        xenos::kEdramTileCount);
    const bool whole_span =
        clear_tile_w && clear_tile_h && (source_x % clear_tile_w) == 0 &&
        (width % clear_tile_w) == 0 && (source_y % clear_tile_h) == 0 &&
        (height % clear_tile_h) == 0 &&
        (width / clear_tile_w) == row_length_used &&
        (height / clear_tile_h) == rows &&
        span_base == ((base_tiles +
                       (source_y / clear_tile_h) * surface_pitch_tiles +
                       (source_x / clear_tile_w)) &
                      (xenos::kEdramTileCount - 1u)) &&
        !AttachmentHasTilesOutside(attachment, base_tiles, rt_tex_end,
                                   span_base, span_end);
    if (whole_span) {
      ++pack_census_.attachment_clears_deferred;
      return false;
    }
  }
  const uint32_t clear[4] = {clear_lo, clear_hi, uint32_t(color_format),
                             uint32_t(is_64bpp)};
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  auto mark_cleared = [&]() {
    if (MetalCommandProcessor::PassCensusEnabled()) {
      ++pack_census_.attachment_clears;
    }
    target->UpdateHalfPixelOffsetFillAxes(x0 == 0, y0 == 0,
                                          /*d3d_zero_hpo=*/false,
                                          /*clears_origin=*/true);
    for (uint32_t row = 0; row < rows; ++row) {
      const uint32_t start = span_base + row * span_pitch;
      canonical_authority_.MarkAttachment(attachment, start,
                                          start + row_length_used,
                                          ++canonical_authority_order_);
      SetTileClear(start, start + row_length_used, false, 0, 0);
      SetTileStencilNonZero(start, start + row_length_used, true);
    }
    ++s_taken;
    if ((s_taken & (s_taken - 1)) == 0) {
      XELOGI("MetalAttachmentClear: taken={} of attempts={} (latest base={} "
             "pitch={} msaa={} fmt={} {}x{})",
             s_taken, s_attempts, base_tiles, surface_pitch_tiles,
             msaa_samples, uint32_t(color_format), width, height);
    }
  };
  // Single-sample attachments: write only the rectangle from compute instead
  // of opening a render pass that loads and stores the whole (EDRAM-height)
  // attachment. XE_METAL_ATTACHMENT_CLEAR_CS=0 keeps the render pass.
  const bool full_tex_clear =
      x0 == 0 && y0 == 0 && w == texture.width && h == texture.height;
  // Hardware VRS (XE_METAL_VRS >= 2): enter VRS on a full/near-full tile clear
  // (e.g. USF4 544x720 on 560x720 pitch=7) via 0-draw MTLLoadActionClear, or
  // preserve VRS state across sub-rect clears (e.g. USF4 192x720 strip 2) via
  // scissored render-pass clear with the target's active rasterizationRateMap.
  const uint32_t vrs_mode = ParseMetalVrsMode();
  const uint32_t sx = draw_resolution_scale_x();
  const uint32_t sy = draw_resolution_scale_y();
  if (vrs_mode >= 2u && !ms && (sx >= 2u || sy >= 2u) && clear_load_exact &&
      x0 == 0 && y0 == 0 && w >= (texture.width * 3u) / 4u &&
      h == texture.height && row_length_used == span_pitch &&
      (texture.width / std::max<uint32_t>(sx, 1u)) >= 320u) {
    id<MTLDevice> dev = (__bridge id<MTLDevice>)device_;
    const bool allow_f32 = dev && dev.supports32BitFloatFiltering;
    if (IsVrsSupportedColorFormat(texture.pixelFormat, allow_f32)) {
      const VrsMapEntry* entry = GetOrCreateVrsMap(
          uint32_t(texture.width), uint32_t(texture.height), vrs_mode);
      if (entry && entry->rate_map && entry->param_buffer &&
          texture.width >= entry->phys_w && texture.height >= entry->phys_h) {
        MTLRenderPassDescriptor* pass =
            [MTLRenderPassDescriptor renderPassDescriptor];
        pass.rasterizationRateMap =
            (__bridge id<MTLRasterizationRateMap>)entry->rate_map;
        pass.colorAttachments[0].texture = texture;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(
            clear_load_val.color[0], clear_load_val.color[1],
            clear_load_val.color[2], clear_load_val.color[3]);
        id<MTLRenderCommandEncoder> encoder =
            [command renderCommandEncoderWithDescriptor:pass];
        encoder.label = @"rtcache:attachment-resolve-clear-color-vrs-load";
        [encoder endEncoding];
        target->set_active_vrs(entry->rate_map, entry->param_buffer,
                               uint32_t(texture.width),
                               uint32_t(texture.height));
        mark_cleared();
        return true;
      }
    }
  }
  bool keep_vrs_clear = false;
  if (target->active_vrs_map()) {
    if (full_tex_clear) {
      target->clear_active_vrs();
    } else if (!ms && target->vrs_logical_width() == texture.width &&
               target->vrs_logical_height() == texture.height) {
      keep_vrs_clear = true;
    } else {
      ExpandVrsRenderTarget(command_buffer, target);
    }
  }
  static const bool s_compute = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_ATTACHMENT_CLEAR_CS"), true);
  if (!keep_vrs_clear && s_compute && !ms &&
      (texture.usage & MTLTextureUsageShaderWrite)) {
    if (!attachment_clear_cs_pipeline_) {
      id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
      id<MTLLibrary> library =
          (__bridge id<MTLLibrary>)canonical_materialize_library_;
      id<MTLFunction> function =
          [library newFunctionWithName:@"clear_color_attachment_cs"];
      NSError* error = nil;
      id<MTLComputePipelineState> pipeline =
          function ? [device newComputePipelineStateWithFunction:function
                                                           error:&error]
                   : nil;
      if (!pipeline) {
        XELOGE("MetalRenderTargetCache: attachment clear compute pipeline "
               "failed: {}",
               error ? error.localizedDescription.UTF8String : "no function");
        return false;
      }
      attachment_clear_cs_pipeline_ = (__bridge_retained void*)pipeline;
    }
    id<MTLComputePipelineState> pipeline =
        (__bridge id<MTLComputePipelineState>)attachment_clear_cs_pipeline_;
    const uint32_t rect[4] = {x0, y0, w, h};
    id<MTLComputeCommandEncoder> compute = [command computeCommandEncoder];
    compute.label = @"rtcache:attachment-resolve-clear-color-cs";
    [compute setComputePipelineState:pipeline];
    [compute setTexture:texture atIndex:0];
    [compute setBytes:clear length:sizeof(clear) atIndex:0];
    [compute setBytes:rect length:sizeof(rect) atIndex:1];
    const NSUInteger tw = pipeline.threadExecutionWidth;
    const NSUInteger th =
        std::max<NSUInteger>(1, pipeline.maxTotalThreadsPerThreadgroup / tw);
    [compute dispatchThreads:MTLSizeMake(w, h, 1)
        threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    [compute endEncoding];
    mark_cleared();
    return true;
  }
  // Full-texture clear with an exact ClearLoad value: open with
  // MTLLoadActionClear and no draw (eliminates the full-texture DRAM Load).
  // Note: Apple Silicon Metal MTLLoadActionClear clears the entire texture
  // regardless of renderTargetWidth/Height, so require exact texture dimensions.
  if (x0 == 0 && y0 == 0 && w == texture.width && h == texture.height &&
      clear_load_exact) {
    MTLRenderPassDescriptor* pass =
        [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(
        clear_load_val.color[0], clear_load_val.color[1],
        clear_load_val.color[2], clear_load_val.color[3]);
    id<MTLRenderCommandEncoder> encoder = [command
        renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(
                                               pass)];
    encoder.label = @"rtcache:attachment-resolve-clear-color-load";
    [encoder endEncoding];
    mark_cleared();
    return true;
  }
  const uint64_t pipeline_key =
      uint64_t(texture.pixelFormat) | (uint64_t(texture.sampleCount) << 32u);
  void*& pipeline_slot = attachment_clear_pipelines_[pipeline_key];
  if (!pipeline_slot) {
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
    id<MTLLibrary> library =
        (__bridge id<MTLLibrary>)canonical_materialize_library_;
    MTLRenderPipelineDescriptor* descriptor =
        [[MTLRenderPipelineDescriptor alloc] init];
    descriptor.vertexFunction = [library newFunctionWithName:@"xe_color_vs"];
    descriptor.fragmentFunction =
        [library newFunctionWithName:@"clear_color_attachment_fs"];
    descriptor.colorAttachments[0].pixelFormat = texture.pixelFormat;
    descriptor.rasterSampleCount = texture.sampleCount;
    NSError* error = nil;
    id<MTLRenderPipelineState> pipeline =
        [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (!pipeline) {
      XELOGE("MetalRenderTargetCache: attachment clear pipeline failed for "
             "format {} x{}: {}",
             uint32_t(texture.pixelFormat), uint32_t(texture.sampleCount),
             error ? error.localizedDescription.UTF8String : "?");
      attachment_clear_pipelines_.erase(pipeline_key);
      return false;
    }
    pipeline_slot = (__bridge_retained void*)pipeline;
  }
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  if (keep_vrs_clear && target->active_vrs_map()) {
    pass.rasterizationRateMap =
        (__bridge id<MTLRasterizationRateMap>)target->active_vrs_map();
  } else {
    pass.renderTargetWidth = texture.width;
    pass.renderTargetHeight = std::min<NSUInteger>(texture.height, y0 + h);
  }
  pass.colorAttachments[0].texture = texture;
  pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> encoder = [command
      renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(
                                             pass)];
  encoder.label = @"rtcache:attachment-resolve-clear-color";
  [encoder setScissorRect:MTLScissorRect{x0, y0, w, h}];
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      pipeline_slot];
  [encoder setFragmentBytes:clear length:sizeof(clear) atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [encoder endEncoding];
  mark_cleared();
  return true;
}

bool MetalRenderTargetCache::PerformAttachmentDepthResolveClear(
    const void* command_buffer, uint32_t span_base, uint32_t row_length_used,
    uint32_t rows, uint32_t span_pitch, uint32_t base_tiles,
    uint32_t surface_pitch_tiles, uint32_t msaa_samples, uint32_t depth_format,
    uint32_t source_x, uint32_t source_y, uint32_t width, uint32_t height,
    uint32_t clear_val) {
  static const bool s_enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_ATTACHMENT_DEPTH_CLEAR"), true);
  if (!s_enabled || !sample_edram_raster_enabled_ || !command_buffer ||
      !width || !height || !row_length_used || !rows ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  if (HasAnyPendingPassLoad() && !FlushAllPendingPassLoads(command_buffer)) {
    return false;
  }
  if (uint64_t(span_base) + uint64_t(rows - 1) * span_pitch + row_length_used >
      xenos::kEdramTileCount) {
    return false;
  }
  auto newest = [&](uint32_t t) -> MetalEdramAuthorityTracker::AttachmentId {
    const auto& state = canonical_authority_.tile(t);
    if (state.location == MetalEdramAuthorityTracker::Location::kAttachment) {
      return state.authority_attachment;
    }
    if (state.location == MetalEdramAuthorityTracker::Location::kCanonical) {
      return state.clean_attachment;
    }
    return 0;
  };
  const MetalEdramAuthorityTracker::AttachmentId attachment = newest(span_base);
  if (!attachment) {
    return false;
  }
  for (uint32_t row = 0; row < rows; ++row) {
    const uint32_t row_start = span_base + row * span_pitch;
    for (uint32_t t = row_start; t < row_start + row_length_used; ++t) {
      if (newest(t) != attachment) {
        return false;
      }
    }
  }
  RenderTarget* render_target = FindCanonicalAttachment(attachment);
  if (!render_target) {
    return false;
  }
  const RenderTargetKey& key = render_target->key();
  if (!key.is_depth || key.base_tiles != base_tiles ||
      key.GetPitchTiles() != surface_pitch_tiles ||
      uint32_t(key.msaa_samples) != msaa_samples ||
      uint32_t(key.GetDepthFormat()) != depth_format) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  const bool ms = target->msaa_texture() != nullptr;
  id<MTLTexture> texture = ms ? (__bridge id<MTLTexture>)target->msaa_texture()
                              : (__bridge id<MTLTexture>)target->texture();
  if (!texture) {
    return false;
  }
  const uint32_t x0 = source_x * draw_resolution_scale_x();
  const uint32_t y0 = source_y * draw_resolution_scale_y();
  const uint32_t w = width * draw_resolution_scale_x();
  const uint32_t h = height * draw_resolution_scale_y();
  if (uint64_t(x0) + w > texture.width || uint64_t(y0) + h > texture.height) {
    return false;
  }
  PendingClearLoad clear_load_val;
  if (!ComputeClearLoadValue(key, clear_val, clear_val, &clear_load_val)) {
    return false;
  }
  // When the clear covers whole tiles of the entire owned span, fall back to
  // PerformCanonicalResolveClear so lazy clear deferral turns it into a
  // zero-GPU-cost MTLLoadActionClear on the next draw pass.
  const auto& env = GetMetalEnvFlags();
  const bool s_attachment_clear_load = env.attachment_clear_load;
  const bool s_lazy_clear_for_att = env.lazy_canonical_clear;
  const bool s_skip_whole_pack_for_att = env.resolve_clear_skip_pack;
  if (s_attachment_clear_load && s_lazy_clear_for_att &&
      s_skip_whole_pack_for_att &&
      row_length_used == span_pitch && span_pitch == surface_pitch_tiles) {
    const uint32_t clear_tile_w =
        xenos::kEdramTileWidthSamples >>
        uint32_t(msaa_samples >= uint32_t(xenos::MsaaSamples::k4X));
    const uint32_t clear_tile_h =
        xenos::kEdramTileHeightSamples >>
        uint32_t(msaa_samples >= uint32_t(xenos::MsaaSamples::k2X));
    const uint32_t span_end = span_base + rows * span_pitch;
    const uint32_t tile_h_host = clear_tile_h * draw_resolution_scale_y();
    const uint32_t tex_tile_rows =
        tile_h_host ? (uint32_t(texture.height) + tile_h_host - 1u) / tile_h_host
                    : 0u;
    const uint32_t rt_tex_end = std::min<uint32_t>(
        base_tiles + tex_tile_rows * surface_pitch_tiles,
        xenos::kEdramTileCount);
    const bool whole_span =
        clear_tile_w && clear_tile_h && (source_x % clear_tile_w) == 0 &&
        (width % clear_tile_w) == 0 && (source_y % clear_tile_h) == 0 &&
        (height % clear_tile_h) == 0 &&
        (width / clear_tile_w) == row_length_used &&
        (height / clear_tile_h) == rows &&
        span_base == ((base_tiles +
                       (source_y / clear_tile_h) * surface_pitch_tiles +
                       (source_x / clear_tile_w)) &
                      (xenos::kEdramTileCount - 1u)) &&
        !AttachmentHasTilesOutside(attachment, base_tiles, rt_tex_end,
                                   span_base, span_end);
    if (whole_span) {
      ++pack_census_.attachment_clears_deferred;
      return false;
    }
  }
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  auto mark_cleared = [&]() {
    if (ms) {
      InvalidateMsaaStencilCache(target->msaa_texture(),
                                 kMsaaStencilResolveClear);
    }
    if (MetalCommandProcessor::PassCensusEnabled()) {
      ++pack_census_.attachment_clears;
    }
    const uint32_t clear_tile_w =
        xenos::kEdramTileWidthSamples >>
        uint32_t(msaa_samples >= uint32_t(xenos::MsaaSamples::k4X));
    const uint32_t clear_tile_h =
        xenos::kEdramTileHeightSamples >>
        uint32_t(msaa_samples >= uint32_t(xenos::MsaaSamples::k2X));
    const bool whole_tiles =
        clear_tile_w && clear_tile_h && source_x == 0 &&
        (source_y % clear_tile_h) == 0 && (height % clear_tile_h) == 0 &&
        width + clear_tile_w > row_length_used * clear_tile_w;
    const bool clear_stencil_nz = (clear_val & 0xFFu) != 0u;
    for (uint32_t row = 0; row < rows; ++row) {
      const uint32_t start = span_base + row * span_pitch;
      canonical_authority_.MarkAttachment(attachment, start,
                                          start + row_length_used,
                                          ++canonical_authority_order_);
      SetTileClear(start, start + row_length_used, false, 0, 0);
      if (whole_tiles) {
        SetTileStencilNonZero(start, start + row_length_used, clear_stencil_nz);
      } else if (clear_stencil_nz) {
        SetTileStencilNonZero(start, start + row_length_used, true);
      }
    }
  };
  const uint32_t vrs_mode = ParseMetalVrsMode();
  const uint32_t sx = draw_resolution_scale_x();
  const uint32_t sy = draw_resolution_scale_y();
  if (vrs_mode >= 2u && !ms && (sx >= 2u || sy >= 2u) && x0 == 0 && y0 == 0 &&
      w >= (texture.width * 3u) / 4u && h == texture.height &&
      row_length_used == span_pitch &&
      (texture.width / std::max<uint32_t>(sx, 1u)) >= 320u) {
    const VrsMapEntry* entry = GetOrCreateVrsMap(
        uint32_t(texture.width), uint32_t(texture.height), vrs_mode);
    if (entry && entry->rate_map && entry->param_buffer &&
        texture.width >= entry->phys_w && texture.height >= entry->phys_h) {
      MTLRenderPassDescriptor* pass =
          [MTLRenderPassDescriptor renderPassDescriptor];
      pass.rasterizationRateMap =
          (__bridge id<MTLRasterizationRateMap>)entry->rate_map;
      pass.depthAttachment.texture = texture;
      pass.depthAttachment.loadAction = MTLLoadActionClear;
      pass.depthAttachment.storeAction = MTLStoreActionStore;
      pass.depthAttachment.clearDepth = clear_load_val.depth;
      pass.stencilAttachment.texture = texture;
      pass.stencilAttachment.loadAction = MTLLoadActionClear;
      pass.stencilAttachment.storeAction = MTLStoreActionStore;
      pass.stencilAttachment.clearStencil = clear_load_val.stencil;
      id<MTLRenderCommandEncoder> encoder =
          [command renderCommandEncoderWithDescriptor:pass];
      encoder.label = @"rtcache:attachment-resolve-clear-depth-vrs-load";
      [encoder endEncoding];
      target->set_active_vrs(entry->rate_map, entry->param_buffer,
                             uint32_t(texture.width),
                             uint32_t(texture.height));
      mark_cleared();
      return true;
    }
  }
  if (x0 == 0 && y0 == 0 && w == texture.width && h == texture.height) {
    target->clear_active_vrs();
    MTLRenderPassDescriptor* pass =
        [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = texture;
    pass.depthAttachment.loadAction = MTLLoadActionClear;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.depthAttachment.clearDepth = clear_load_val.depth;
    pass.stencilAttachment.texture = texture;
    pass.stencilAttachment.loadAction = MTLLoadActionClear;
    pass.stencilAttachment.storeAction = MTLStoreActionStore;
    pass.stencilAttachment.clearStencil = clear_load_val.stencil;
    id<MTLRenderCommandEncoder> encoder = [command
        renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(
                                               pass)];
    encoder.label = @"rtcache:attachment-resolve-clear-depth-load";
    [encoder endEncoding];
    mark_cleared();
    return true;
  }
  bool keep_vrs_clear = false;
  if (target->active_vrs_map()) {
    if (!ms && target->vrs_logical_width() == texture.width &&
        target->vrs_logical_height() == texture.height) {
      keep_vrs_clear = true;
    } else {
      ExpandVrsRenderTarget(command_buffer, target);
    }
  }
  const uint32_t sample_count = uint32_t(texture.sampleCount);
  void*& pipeline_slot = attachment_depth_clear_pipelines_[sample_count];
  if (!pipeline_slot) {
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
    id<MTLLibrary> library =
        (__bridge id<MTLLibrary>)canonical_materialize_library_;
    MTLRenderPipelineDescriptor* descriptor =
        [[MTLRenderPipelineDescriptor alloc] init];
    descriptor.vertexFunction = [library newFunctionWithName:@"xe_color_vs"];
    descriptor.fragmentFunction =
        [library newFunctionWithName:@"clear_depth_attachment_fs"];
    descriptor.depthAttachmentPixelFormat = texture.pixelFormat;
    descriptor.stencilAttachmentPixelFormat = texture.pixelFormat;
    descriptor.rasterSampleCount = sample_count;
    NSError* error = nil;
    id<MTLRenderPipelineState> pipeline =
        [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (!pipeline) {
      XELOGE("MetalRenderTargetCache: depth attachment clear pipeline failed: "
             "{}",
             error ? error.localizedDescription.UTF8String : "?");
      attachment_depth_clear_pipelines_.erase(sample_count);
      return false;
    }
    pipeline_slot = (__bridge_retained void*)pipeline;
  }
  if (!attachment_depth_clear_dss_) {
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
    MTLDepthStencilDescriptor* ds_desc =
        [[MTLDepthStencilDescriptor alloc] init];
    ds_desc.depthCompareFunction = MTLCompareFunctionAlways;
    ds_desc.depthWriteEnabled = YES;
    MTLStencilDescriptor* st_desc = [[MTLStencilDescriptor alloc] init];
    st_desc.stencilCompareFunction = MTLCompareFunctionAlways;
    st_desc.stencilFailureOperation = MTLStencilOperationReplace;
    st_desc.depthFailureOperation = MTLStencilOperationReplace;
    st_desc.depthStencilPassOperation = MTLStencilOperationReplace;
    st_desc.readMask = 0xFFu;
    st_desc.writeMask = 0xFFu;
    ds_desc.frontFaceStencil = st_desc;
    ds_desc.backFaceStencil = st_desc;
    id<MTLDepthStencilState> dss =
        [device newDepthStencilStateWithDescriptor:ds_desc];
    if (!dss) {
      return false;
    }
    attachment_depth_clear_dss_ = (__bridge_retained void*)dss;
  }
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  if (keep_vrs_clear && target->active_vrs_map()) {
    pass.rasterizationRateMap =
        (__bridge id<MTLRasterizationRateMap>)target->active_vrs_map();
  } else {
    pass.renderTargetWidth = texture.width;
    pass.renderTargetHeight = std::min<NSUInteger>(texture.height, y0 + h);
  }
  pass.depthAttachment.texture = texture;
  pass.depthAttachment.loadAction = MTLLoadActionLoad;
  pass.depthAttachment.storeAction = MTLStoreActionStore;
  pass.stencilAttachment.texture = texture;
  pass.stencilAttachment.loadAction = MTLLoadActionLoad;
  pass.stencilAttachment.storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> encoder = [command
      renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(
                                             pass)];
  encoder.label = @"rtcache:attachment-resolve-clear-depth";
  [encoder setScissorRect:MTLScissorRect{x0, y0, w, h}];
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      pipeline_slot];
  [encoder setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                    attachment_depth_clear_dss_];
  [encoder setStencilReferenceValue:clear_load_val.stencil];
  const float clear_depth_f = float(clear_load_val.depth);
  [encoder setFragmentBytes:&clear_depth_f length:sizeof(clear_depth_f)
                    atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [encoder endEncoding];
  mark_cleared();
  return true;
}

void MetalRenderTargetCache::PerformResolveClear(
    const void* command_buffer, uint32_t span_base, uint32_t row_length_used,
    uint32_t rows, uint32_t span_pitch, bool is_depth, uint32_t clear_value) {
  InvalidateMsaaStencilCaches(kMsaaStencilResolveClear);
  // A zero-sized resolve still carries the clear bits (Forza Horizon issues
  // several 0x0 copies a frame). It clears nothing, so it must not take the
  // authority reset below: forgetting every tile's owner there made the next
  // render target materialize stale canonical EDRAM (Forza's banded sky).
  if (!command_buffer || !row_length_used || !rows) {
    return;
  }
  // In canonical mode this function is only the degraded fallback. The legacy
  // rectangle clear may touch multiple attachment owners (and represents wrap
  // in owner-local coordinates), so no single exact authority assignment can
  // be made here. Forget authority before any early return rather than letting
  // a stale clean-attachment claim survive a fallback attempt.
  if (sample_edram_raster_enabled_) {
    canonical_authority_.ResetUnknown();
    ResetTileClears();
  }
  resolve_dump_rectangles_.clear();
  GetResolveCopyRectanglesToDump(span_base, row_length_used, rows, span_pitch,
                                 resolve_dump_rectangles_);
  if (resolve_dump_rectangles_.empty()) {
    return;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!clear_color_pipeline_) {
    NSString* src = @R"METAL(
      #include <metal_stdlib>
      using namespace metal;
      struct ClearParams {
        uint dst_base; uint dst_pitch; uint start_tiles; uint end_tiles;
        uint shifts; uint pad0; uint pad1; uint pad2;
        float4 color;  // or .x = depth.
      };
      struct VOut { float4 pos [[position]]; };
      vertex VOut xe_clear_vs(uint vid [[vertex_id]]) {
        VOut o;
        float2 t = float2(float((vid << 1) & 2), float(vid & 2));
        o.pos = float4(t * 2.0 - 1.0, 0.0, 1.0);
        return o;
      }
      static bool xe_clear_out_of_span(uint2 dp, constant ClearParams& p) {
        uint2 ds = uint2(dp.x << (p.shifts & 15u),
                         dp.y << ((p.shifts >> 4) & 15u));
        uint tile = p.dst_base + (ds.y / 16u) * p.dst_pitch + (ds.x / 80u);
        return tile < p.start_tiles || tile >= p.end_tiles;
      }
      fragment float4 xe_clear_color_fs(VOut in [[stage_in]],
                                        constant ClearParams& p [[buffer(0)]]) {
        if (xe_clear_out_of_span(uint2(in.pos.xy), p)) discard_fragment();
        return p.color;
      }
      struct DepthOut { float depth [[depth(any)]]; };
      fragment DepthOut xe_clear_depth_fs(VOut in [[stage_in]],
                                          constant ClearParams& p
                                          [[buffer(0)]]) {
        if (xe_clear_out_of_span(uint2(in.pos.xy), p)) discard_fragment();
        DepthOut o;
        o.depth = p.color.x;
        return o;
      }
    )METAL";
    NSError* err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil
                                                error:&err];
    if (!lib) {
      XELOGE("MetalRenderTargetCache: clear library failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    {
      MTLRenderPipelineDescriptor* d =
          [[MTLRenderPipelineDescriptor alloc] init];
      d.vertexFunction = [lib newFunctionWithName:@"xe_clear_vs"];
      d.fragmentFunction = [lib newFunctionWithName:@"xe_clear_color_fs"];
      d.colorAttachments[0].pixelFormat = (MTLPixelFormat)kColorFormat;
      NSError* perr = nil;
      id<MTLRenderPipelineState> ps =
          [device newRenderPipelineStateWithDescriptor:d error:&perr];
      if (ps) {
        clear_color_pipeline_ = (__bridge_retained void*)ps;
      }
    }
    {
      MTLRenderPipelineDescriptor* d =
          [[MTLRenderPipelineDescriptor alloc] init];
      d.vertexFunction = [lib newFunctionWithName:@"xe_clear_vs"];
      d.fragmentFunction = [lib newFunctionWithName:@"xe_clear_color_fs"];
      d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Unorm;
      NSError* perr = nil;
      id<MTLRenderPipelineState> ps =
          [device newRenderPipelineStateWithDescriptor:d error:&perr];
      if (ps) {
        clear_gamma_color_pipeline_ = (__bridge_retained void*)ps;
      }
    }
    {
      MTLRenderPipelineDescriptor* d =
          [[MTLRenderPipelineDescriptor alloc] init];
      d.vertexFunction = [lib newFunctionWithName:@"xe_clear_vs"];
      d.fragmentFunction = [lib newFunctionWithName:@"xe_clear_depth_fs"];
      d.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
      d.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
      NSError* perr = nil;
      id<MTLRenderPipelineState> ps =
          [device newRenderPipelineStateWithDescriptor:d error:&perr];
      if (ps) {
        clear_depth_pipeline_ = (__bridge_retained void*)ps;
      }
      MTLDepthStencilDescriptor* ds = [[MTLDepthStencilDescriptor alloc] init];
      ds.depthCompareFunction = MTLCompareFunctionAlways;
      ds.depthWriteEnabled = YES;
      // The guest clear dword is depth24<<8 | stencil: the same rect clear
      // also REPLACEs stencil with the encoder's reference (clear & 0xFF).
      MTLStencilDescriptor* sten = [[MTLStencilDescriptor alloc] init];
      sten.stencilCompareFunction = MTLCompareFunctionAlways;
      sten.depthStencilPassOperation = MTLStencilOperationReplace;
      sten.stencilFailureOperation = MTLStencilOperationReplace;
      sten.depthFailureOperation = MTLStencilOperationReplace;
      sten.writeMask = 0xFF;
      ds.frontFaceStencil = sten;
      ds.backFaceStencil = sten;
      clear_depth_state_ =
          (__bridge_retained void*)[device
              newDepthStencilStateWithDescriptor:ds];
    }
  }
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  for (const ResolveCopyDumpRectangle& rect : resolve_dump_rectangles_) {
    auto* owner = static_cast<MetalRenderTarget*>(rect.render_target);
    if (!owner || owner->key().is_depth != uint32_t(is_depth)) {
      continue;
    }
    uint32_t oxs, oys;
    GetMsaaShifts(uint32_t(owner->key().msaa_samples), oxs, oys);
    struct ClearParams {
      uint32_t dst_base, dst_pitch, start_tiles, end_tiles;
      uint32_t shifts, pad0, pad1, pad2;
      float color[4];
    } params{owner->key().base_tiles,
             owner->key().GetPitchTiles(),
             span_base,
             span_base + rows * span_pitch,
             oxs | (oys << 4),
             0,
             0,
             0,
             {0, 0, 0, 0}};
    if (is_depth) {
      if (!clear_depth_pipeline_ || !clear_depth_state_) {
        return;
      }
      // Raw EDRAM depth word: depth24 in the high bits (unorm24; float24
      // clears are typically 0 or max, both map fine through unorm here).
      uint32_t clear_d24 = clear_value >> 8;
      // Canonical unorm24 decode (see XeUNorm24To32).
      params.color[0] =
          float(clear_d24 + (clear_d24 >> 23)) * (1.0f / 16777216.0f);
      MTLRenderPassDescriptor* pass =
          [MTLRenderPassDescriptor renderPassDescriptor];
      pass.depthAttachment.texture = (__bridge id<MTLTexture>)owner->texture();
      pass.depthAttachment.loadAction = MTLLoadActionLoad;
      pass.depthAttachment.storeAction = MTLStoreActionStore;
      pass.stencilAttachment.texture =
          (__bridge id<MTLTexture>)owner->texture();
      pass.stencilAttachment.loadAction = MTLLoadActionLoad;
      pass.stencilAttachment.storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
      [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      clear_depth_pipeline_];
      enc.label = @"rtcache:resolve-clear-depth";
      [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                    clear_depth_state_];
      [enc setStencilReferenceValue:clear_value & 0xFF];
      [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
    } else {
      const bool gamma_owner =
          owner->pixel_format() == uint64_t(MTLPixelFormatRGBA16Unorm) &&
          owner->key().GetColorFormat() ==
              xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA;
      void* clear_pipeline = gamma_owner ? clear_gamma_color_pipeline_
                                         : clear_color_pipeline_;
      if (!clear_pipeline ||
          (!gamma_owner && owner->pixel_format() != kColorFormat)) {
        continue;
      }
      // Raw 8888 EDRAM word -> canonical logical channels (guest byte0 = .r,
      // RGBA8 storage == guest bytes; matches d2c/c2d/c2f/f2c and the dump).
      params.color[0] = float(clear_value & 0xFF) / 255.0f;          // R
      params.color[1] = float((clear_value >> 8) & 0xFF) / 255.0f;   // G
      params.color[2] = float((clear_value >> 16) & 0xFF) / 255.0f;  // B
      params.color[3] = float(clear_value >> 24) / 255.0f;           // A
      if (gamma_owner) {
        // Match canonical materialization's byte-bin midpoint so RGBA16Unorm
        // quantization followed by canonical PWL packing reproduces the clear
        // dword bit-exactly.
        for (uint32_t channel = 0; channel < 3; ++channel) {
          const float byte = float((clear_value >> (channel * 8u)) & 0xFFu);
          params.color[channel] =
              byte < 64.0f    ? (byte + 0.5f) / 1023.0f
              : byte < 96.0f  ? (byte - 31.5f) / 511.5f
              : byte < 192.0f ? (byte - 63.5f) / 255.75f
                               : (byte - 127.5f) / 127.875f;
        }
      }
      MTLRenderPassDescriptor* pass =
          [MTLRenderPassDescriptor renderPassDescriptor];
      pass.colorAttachments[0].texture =
          (__bridge id<MTLTexture>)owner->texture();
      pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
      pass.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
      [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      clear_pipeline];
      enc.label = @"rtcache:resolve-clear-color";
      [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
    }
    static uint32_t s_logs = 0;
    if (s_logs++ < 12) {
      XELOGI("MetalRenderTargetCache: resolve clear {} = {:08X} into {}",
             is_depth ? "depth" : "color", clear_value,
             owner->key().GetDebugName());
    }
  }
}

void* MetalRenderTargetCache::EnsureResolveSnapshot(
    uint32_t dest_base, uint32_t width, uint32_t height, uint64_t pixel_format,
    bool full_overwrite, uint32_t observed_max_fetch_height,
    const std::function<bool(uint32_t)>& strip_base_was_fetched,
    uint32_t guest_bytes_per_texel) {
  // Some Xenos resolve destinations (for example 4:4:4:4) have no compatible
  // Metal render-target container in the snapshot bridge. Canonical writeback
  // still packs them exactly into guest RAM; fail closed here instead of
  // passing MTLPixelFormatInvalid to Metal and aborting the process.
  if (pixel_format == uint64_t(MTLPixelFormatInvalid)) {
    static uint32_t s_unsupported_snapshot_logs = 0;
    if (s_unsupported_snapshot_logs++ < 8) {
      XELOGW(
          "MetalRenderTargetCache: no snapshot view for resolve {:08X} "
          "{}x{}; using canonical guest-RAM writeback",
          dest_base, width, height);
    }
    return nullptr;
  }
  const uint32_t orig_height = height;
  // Scene-scale resolves (depth AND color, e.g. the 720p albedo) arrive as
  // vertical strips of ONE 720-row buffer sampled full-height from the first
  // strip's base; allocate full-height so the later strip lands inside
  // (FindContainingSnapshot).
  if (width >= 1280 && height < 720) {
    height = 720;
  }
  const uint64_t key =
      (uint64_t(dest_base) << 1) |
      (pixel_format == uint64_t(MTLPixelFormatR32Float) ? 1 : 0);
  // Promote a pending strip-continuation candidate once fetch evidence proves
  // the parent base is sampled taller than its own resolve height and the
  // candidate strip base is not sampled independently.
  auto cand = snapshot_strip_candidates_.find(key);
  if (cand != snapshot_strip_candidates_.end()) {
    if (strip_base_was_fetched &&
        strip_base_was_fetched(cand->second.strip_base)) {
      snapshot_strip_candidates_.erase(cand);
    } else if (cand->second.width == width &&
               cand->second.full_height > height &&
               observed_max_fetch_height > height) {
      auto& strips = snapshot_strip_heights_[key];
      if (strips.first != width || strips.second < cand->second.full_height) {
        strips = {width, cand->second.full_height};
        XELOGI(
            "MetalResolve: strip {:08X} continues {:08X} ({}x{}, fetched {} "
            "rows); allocating {} rows",
            cand->second.strip_base, dest_base, width, height,
            observed_max_fetch_height, cand->second.full_height);
      }
      snapshot_strip_candidates_.erase(cand);
    }
  }
  // Other widths: the height later strips were seen to continue to.
  auto strips = snapshot_strip_heights_.find(key);
  if (strips != snapshot_strip_heights_.end() &&
      strips->second.first == width && strips->second.second > height) {
    height = strips->second.second;
  }
  const bool skip_initial_clear = full_overwrite && height == orig_height;
  return EnsureSnapshotTexture(key, width, height, pixel_format,
                               skip_initial_clear, guest_bytes_per_texel);
}

namespace {
// Guest bytes per texel of a resolve snapshot's rows in guest memory: the
// 64 bpp destinations (16_16_16_16 and its float form) are 8, everything
// else a snapshot is made for is 4.
uint32_t SnapshotGuestBytesPerTexel(uint64_t pixel_format) {
  switch (MTLPixelFormat(pixel_format)) {
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRGBA16Unorm:
    case MTLPixelFormatRGBA16Snorm:
      return 8;
    case MTLPixelFormatR16Float:
    case MTLPixelFormatR16Unorm:
    case MTLPixelFormatRG8Unorm:
      return 2;
    case MTLPixelFormatR8Unorm:
      return 1;
    default:
      return 4;
  }
}
}  // namespace

void MetalRenderTargetCache::NoteSnapshotStripContinuation(
    uint32_t dest_base, uint32_t width, uint32_t height, uint64_t pixel_format,
    bool dest_fetched_directly,
    const std::function<uint32_t(uint32_t)>& parent_max_fetch_height) {
  // A destination that shaders fetch directly as its own texture (e.g.
  // Jeremy McGrath's Offroad's adjacent 1024x1024 shadow cascades at
  // 1E0FD000 and 1E4FD000) must not be absorbed into a preceding snapshot.
  if (dest_fetched_directly) {
    return;
  }
  const uint64_t format_bit =
      pixel_format == uint64_t(MTLPixelFormatR32Float) ? 1 : 0;
  bool have_unfetched_candidate = false;
  uint64_t best_cand_key = 0;
  uint32_t best_cand_base = 0;
  uint32_t best_cand_full_height = 0;
  for (const auto& pair : resolve_snapshots_) {
    const Snapshot& snap = pair.second;
    if ((pair.first & (kAssemblySnapshotKeyFlag | kRawDepthSnapshotKeyFlag)) ||
        (pair.first & 1) != format_bit || !snap.texture ||
        snap.pixel_format != pixel_format || snap.width != width) {
      continue;
    }
    // The same row layout FindContainingSnapshot assumes. The strip
    // starts a whole number of rows into the snapshot, at its end or inside
    // rows a 1280-wide snapshot was only padded to (720): Burnout Paradise's
    // three 1280x640 shadow cascades, sampled as one 1280x1920 texture,
    // put the second at row 640 of the first's 720-row snapshot, where it
    // did not fit and became its own snapshot; the fetch saw 720 rows.
    const uint32_t snap_base = uint32_t(pair.first >> 1);
    const uint32_t snap_bpt =
        snap.guest_bytes_per_texel
            ? snap.guest_bytes_per_texel
            : SnapshotGuestBytesPerTexel(snap.pixel_format);
    const uint64_t row_bytes = uint64_t(snap.width) * snap_bpt;
    if (dest_base <= snap_base || (dest_base - snap_base) % row_bytes) {
      continue;
    }
    const uint64_t row = (dest_base - snap_base) / row_bytes;
    if (row > snap.height || row + height <= snap.height) {
      continue;
    }
    const uint32_t full_height = uint32_t(row) + height;
    if (full_height > 2048) {
      continue;
    }
    if (parent_max_fetch_height) {
      const uint32_t fetched_height = parent_max_fetch_height(snap_base);
      if (fetched_height > snap.height) {
        auto& strips = snapshot_strip_heights_[pair.first];
        if (strips.first != width || strips.second < full_height) {
          strips = {width, full_height};
          XELOGI(
              "MetalResolve: strip {:08X} {}x{} continues the {}x{} snapshot "
              "at {:08X} (fetched {} rows); its next resolve allocates {} rows",
              dest_base, width, height, snap.width, snap.height, snap_base,
              fetched_height, full_height);
        }
        snapshot_strip_candidates_.erase(pair.first);
        return;
      }
      if (fetched_height == 0 &&
          (!have_unfetched_candidate || snap_base < best_cand_base)) {
        have_unfetched_candidate = true;
        best_cand_key = pair.first;
        best_cand_base = snap_base;
        best_cand_full_height = full_height;
      }
      continue;
    }
    auto& strips = snapshot_strip_heights_[pair.first];
    if (strips.first != width || strips.second < full_height) {
      strips = {width, full_height};
      XELOGI(
          "MetalResolve: strip {:08X} {}x{} continues the {}x{} snapshot at "
          "{:08X}; its next resolve allocates {} rows",
          dest_base, width, height, snap.width, snap.height, snap_base,
          full_height);
    }
    return;
  }
  if (have_unfetched_candidate) {
    auto& cand = snapshot_strip_candidates_[best_cand_key];
    if (cand.width != width || cand.full_height < best_cand_full_height) {
      cand = {width, best_cand_full_height, dest_base};
    }
  }
}

void* MetalRenderTargetCache::EnsureAssemblySnapshot(uint32_t base,
                                                     uint32_t width,
                                                     uint32_t height,
                                                     uint64_t pixel_format) {
  if (pixel_format == uint64_t(MTLPixelFormatInvalid)) {
    return nullptr;
  }
  return EnsureSnapshotTexture(
      kAssemblySnapshotKeyFlag | (uint64_t(base) << 1) |
          (pixel_format == uint64_t(MTLPixelFormatR32Float) ? 1 : 0),
      width, height, pixel_format);
}

void* MetalRenderTargetCache::EnsureRawDepthSnapshot(uint32_t base,
                                                     uint32_t width,
                                                     uint32_t height) {
  if (!width || !height) {
    return nullptr;
  }
  return EnsureSnapshotTexture(
      kRawDepthSnapshotKeyFlag | (uint64_t(base) << 1) | 1, width, height,
      uint64_t(MTLPixelFormatRGBA8Unorm));
}

void MetalRenderTargetCache::EndDirectColorResolve() {
  direct_color_source_ = nullptr;
  direct_color_ms_ = false;
  direct_color_same_layout_ = false;
  direct_color_source_info_ = {};
  if (direct_color_texture_owned_ && direct_color_texture_) {
    id<MTLTexture> released =
        (__bridge_transfer id<MTLTexture>)direct_color_texture_;
    (void)released;
  }
  direct_color_texture_ = nullptr;
  direct_color_texture_owned_ = false;
}

bool MetalRenderTargetCache::BeginDirectColorResolve(
    uint32_t base_tiles, uint32_t pitch_tiles, uint32_t msaa_samples,
    uint32_t format, bool is_64bpp, uint32_t span_base,
    uint32_t span_row_length, uint32_t span_rows, uint32_t span_pitch,
    uint32_t source_x, uint32_t source_y, uint32_t width, uint32_t height,
    uint32_t sample_select, const void* snapshot) {
  EndDirectColorResolve();
  if (HasAnyPendingPassLoad()) {
    return false;
  }
  // Default on (reduce-edram-pass-traffic Lever 4);
  // XE_METAL_DIRECT_COLOR_RESOLVE=0 restores the pack-first resolve.
  static const bool s_enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_COLOR_RESOLVE"), true);
  // Extended direct colour resolve (default on;
  // XE_METAL_DIRECT_COLOR_RESOLVE_EXTENDED=0 rolls back): look up the
  // authoritative attachment from canonical_authority_ (even when unbound
  // since its draws) and support 64bpp and raw-view float formats.
  static const bool s_extended = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_COLOR_RESOLVE_EXTENDED"), true);
  // Engagement census, logged at the first 16 and every 1024 attempts.
  static uint64_t s_attempts = 0, s_counts[6] = {};
  auto note = [&](uint32_t reason) {
    ++s_counts[reason];
    if ((++s_attempts & 1023) == 0 || s_attempts <= 16) {
      XELOGI("MetalDirectColorResolve: attempts={} taken={} not-eligible={} "
             "no-attachment={} out-of-texture={} tracker={} pipeline={}",
             s_attempts, s_counts[0], s_counts[1], s_counts[2], s_counts[3],
             s_counts[4], s_counts[5]);
    }
  };
  if (!s_enabled) {
    return false;
  }
  // Draw resolution scaling: the direct kernels read the representative host
  // pixel of each guest pixel (xe_resolve_host_pixel, and every host pixel of
  // it for snapshots) exactly as the canonical ones do, so only the bounds
  // below change. XE_METAL_DIRECT_COLOR_RESOLVE_SCALED=0 keeps scaled resolves
  // on the pack-first path.
  static const bool s_scaled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_COLOR_RESOLVE_SCALED"), true);
  const bool scaled =
      draw_resolution_scale_x() != 1 || draw_resolution_scale_y() != 1;
  auto storage_of = [](uint32_t f) {
    xenos::ColorRenderTargetFormat storage =
        xenos::GetStorageColorFormat(xenos::ColorRenderTargetFormat(f));
    return storage == xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA
               ? xenos::ColorRenderTargetFormat::k_8_8_8_8
               : storage;
  };
  const xenos::ColorRenderTargetFormat resolve_storage = storage_of(format);
  if (!sample_edram_raster_enabled_ || !canonical_edram_ ||
      (!s_extended && is_64bpp) || (scaled && !s_scaled) ||
      !span_row_length || !span_rows || !width || !height ||
      (snapshot && !CompressSnapshotsEnabled() &&
       !(((__bridge id<MTLTexture>)snapshot).usage &
         MTLTextureUsageShaderWrite)) ||
      (!s_extended && IsCanonicalColorRawViewFormat(
                          xenos::ColorRenderTargetFormat(format))) ||
      !IsCanonicalColorFormatSupported(resolve_storage) ||
      !EnsureCanonicalMaterializePipeline()) {
    note(1);
    return false;
  }
  // Cross-layout direct color resolve (default on;
  // XE_METAL_DIRECT_COLOR_RESOLVE_CROSS_LAYOUT=0 rolls back): allow resolving
  // directly from a live color attachment even when base_tiles, pitch_tiles, or
  // msaa_samples differs (e.g. offset-base sub-rect resolves in Crysis 3 / Far
  // Cry 3, and 1x<->4x MSAA hardware-downsample resolves in SR4 / Far Cry 3).
  static const bool s_cross_layout = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_COLOR_RESOLVE_CROSS_LAYOUT"), true);
  RenderTarget* render_target = nullptr;
  RenderTarget* const* used = last_update_used_render_targets();
  auto candidate_matches = [&](RenderTarget* candidate, bool allow_cross) {
    if (!candidate) {
      return false;
    }
    const RenderTargetKey& key = candidate->key();
    if (key.is_depth || key.Is64bpp() != is_64bpp || !key.GetPitchTiles() ||
        !IsCanonicalColorFormatSupported(key.GetColorFormat())) {
      return false;
    }
    const bool same_layout = key.base_tiles == base_tiles &&
                             key.GetPitchTiles() == pitch_tiles &&
                             uint32_t(key.msaa_samples) == msaa_samples;
    if (!same_layout && (!allow_cross || !s_extended || !s_cross_layout)) {
      return false;
    }
    if (!s_extended) {
      return storage_of(uint32_t(key.GetColorFormat())) == resolve_storage &&
             !IsCanonicalColorRawViewFormat(key.GetColorFormat()) &&
             !key.Is64bpp();
    }
    return true;
  };
  if (s_extended && span_base < xenos::kEdramTileCount) {
    const MetalEdramAuthorityTracker::TileState& first_state =
        canonical_authority_.tile(span_base);
    MetalEdramAuthorityTracker::AttachmentId auth_id = 0;
    if (first_state.location ==
        MetalEdramAuthorityTracker::Location::kAttachment) {
      auth_id = first_state.authority_attachment;
    } else if (first_state.location ==
               MetalEdramAuthorityTracker::Location::kCanonical) {
      auth_id = first_state.clean_attachment;
    }
    if (auth_id) {
      RenderTarget* candidate = FindCanonicalAttachment(auth_id);
      if (candidate_matches(candidate, /*allow_cross=*/true)) {
        render_target = candidate;
      }
    }
  }
  if (!render_target) {
    for (uint32_t slot = 1; slot <= xenos::kMaxColorRenderTargets; ++slot) {
      if (candidate_matches(used[slot], /*allow_cross=*/false)) {
        render_target = used[slot];
        break;
      }
    }
  }
  if (!render_target && s_extended && s_cross_layout) {
    for (uint32_t slot = 1; slot <= xenos::kMaxColorRenderTargets; ++slot) {
      if (candidate_matches(used[slot], /*allow_cross=*/true)) {
        render_target = used[slot];
        break;
      }
    }
  }
  if (!render_target) {
    static uint32_t s_mismatch_logs = 0;
    if (s_mismatch_logs++ < 12) {
      std::string bound;
      for (uint32_t slot = 1; slot <= xenos::kMaxColorRenderTargets; ++slot) {
        if (used[slot]) {
          const RenderTargetKey& k = used[slot]->key();
          bound += fmt::format(" [{} base={} pitch={} msaa={} fmt={}]", slot,
                               k.base_tiles, k.GetPitchTiles(),
                               uint32_t(k.msaa_samples),
                               uint32_t(k.GetColorFormat()));
        }
      }
      XELOGI("MetalDirectColorResolve: no attachment for base={} pitch={} "
             "msaa={} fmt={}; bound:{}",
             base_tiles, pitch_tiles, msaa_samples, format, bound);
    }
    note(2);
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  const RenderTargetKey& src_key = target->key();
  const bool same_layout = src_key.base_tiles == base_tiles &&
                           src_key.GetPitchTiles() == pitch_tiles &&
                           uint32_t(src_key.msaa_samples) == msaa_samples;
  const bool ms = src_key.msaa_samples != xenos::MsaaSamples::k1X &&
                  target->msaa_texture() != nullptr;
  id<MTLTexture> storage_texture =
      ms ? (__bridge id<MTLTexture>)target->msaa_texture()
         : (__bridge id<MTLTexture>)target->texture();
  if (!storage_texture ||
      (ms && target->sample_count() != 2u && target->sample_count() != 4u)) {
    note(2);
    return false;
  }
  // Every pixel the resolve's samples read: at 1x (x and y) and 2x (x) a
  // sample index carrying the sub-offset steps to the next pixel.
  uint32_t sample_mask;
  switch (sample_select) {
    case 1:
    case 2:
    case 3:
      sample_mask = 1u << sample_select;
      break;
    case 4:
      sample_mask = 0b0011;
      break;
    case 5:
      sample_mask = 0b1100;
      break;
    case 6:
      sample_mask = 0b1111;
      break;
    default:
      sample_mask = 0b0001;
      break;
  }
  if (same_layout) {
    const uint32_t x_shift =
        msaa_samples >= uint32_t(xenos::MsaaSamples::k4X) ? 1u : 0u;
    const uint32_t y_shift =
        msaa_samples >= uint32_t(xenos::MsaaSamples::k2X) ? 1u : 0u;
    uint32_t x_extra = 0, y_extra = 0;
    for (uint32_t sample = 0; sample < 4; ++sample) {
      if (!(sample_mask & (1u << sample))) {
        continue;
      }
      if (!x_shift) {
        x_extra = std::max(x_extra, (sample >> 1) & 1u);
      }
      if (!y_shift) {
        y_extra = std::max(y_extra, sample & 1u);
      }
    }
    // Host pixels: guest pixels times the draw resolution scale.
    if ((uint64_t(source_x) + width) * draw_resolution_scale_x() + x_extra >
            storage_texture.width ||
        (uint64_t(source_y) + height) * draw_resolution_scale_y() + y_extra >
            storage_texture.height) {
      note(3);
      return false;
    }
  }
  const uint32_t src_pitch = src_key.GetPitchTiles();
  const uint32_t src_x_shift =
      src_key.msaa_samples >= xenos::MsaaSamples::k4X ? 1u : 0u;
  const uint32_t src_y_shift =
      src_key.msaa_samples >= xenos::MsaaSamples::k2X ? 1u : 0u;
  const uint32_t src_tile_w_px =
      (xenos::kEdramTileWidthSamples >> (src_x_shift + (is_64bpp ? 1u : 0u))) *
      draw_resolution_scale_x();
  const uint32_t src_tile_h_px =
      (xenos::kEdramTileHeightSamples >> src_y_shift) *
      draw_resolution_scale_y();
  const MetalEdramAuthorityTracker::AttachmentId attachment =
      GetCanonicalAttachmentId(render_target);
  for (uint32_t row = 0; row < span_rows; ++row) {
    const uint32_t row_start = span_base + row * span_pitch;
    for (uint32_t t = row_start; t < row_start + span_row_length; ++t) {
      if (t >= xenos::kEdramTileCount) {
        note(4);
        return false;
      }
      const MetalEdramAuthorityTracker::TileState& state =
          canonical_authority_.tile(t);
      const bool attachment_newest =
          (state.location ==
               MetalEdramAuthorityTracker::Location::kAttachment &&
           state.authority_attachment == attachment) ||
          (state.location ==
               MetalEdramAuthorityTracker::Location::kCanonical &&
           state.clean_attachment == attachment);
      if (!attachment_newest) {
        note(4);
        return false;
      }
      if (!same_layout) {
        const uint32_t rel_tile =
            (t - src_key.base_tiles) & (xenos::kEdramTileCount - 1u);
        const uint32_t src_tx = rel_tile % src_pitch;
        const uint32_t src_ty = rel_tile / src_pitch;
        if (uint64_t(src_tx + 1u) * src_tile_w_px > storage_texture.width ||
            uint64_t(src_ty + 1u) * src_tile_h_px > storage_texture.height) {
          note(3);
          return false;
        }
      }
    }
  }
  const xenos::ColorRenderTargetFormat rt_color_format =
      render_target->key().GetColorFormat();
  const bool raw_view = IsCanonicalColorRawViewFormat(rt_color_format);
  const uint32_t variant = (uint32_t(raw_view) << 2u) |
                           (uint32_t(render_target->key().Is64bpp()) << 1u) |
                           uint32_t(ms);
  static constexpr const char* kDirectCsNames[8] = {
      "resolve_direct_color_cs_1x",      "resolve_direct_color_cs_ms",
      "resolve_direct_color_cs_64_1x",   "resolve_direct_color_cs_64_ms",
      "resolve_direct_color_cs_raw_1x",  "resolve_direct_color_cs_raw_ms",
      "resolve_direct_color_cs_64_raw_1x",
      "resolve_direct_color_cs_64_raw_ms",
  };
  static constexpr const char* kDirectPackedNames[8] = {
      "resolve_direct_color_packed_1x",
      "resolve_direct_color_packed_ms",
      "resolve_direct_color_packed_64_1x",
      "resolve_direct_color_packed_64_ms",
      "resolve_direct_color_packed_raw_1x",
      "resolve_direct_color_packed_raw_ms",
      "resolve_direct_color_packed_64_raw_1x",
      "resolve_direct_color_packed_64_raw_ms",
  };
  if (!EnsureResolveForwardPipeline(direct_color_cs_pipelines_[variant],
                                    kDirectCsNames[variant]) ||
      !EnsureResolveForwardPipeline(direct_color_packed_pipelines_[variant],
                                    kDirectPackedNames[variant])) {
    note(5);
    return false;
  }
  if (raw_view) {
    id<MTLTexture> sync_view =
        GetCanonicalColorSyncTexture(storage_texture, rt_color_format);
    if (!sync_view) {
      note(2);
      return false;
    }
    direct_color_texture_ = (__bridge_retained void*)sync_view;
    direct_color_texture_owned_ = true;
  } else {
    direct_color_texture_ = (__bridge void*)storage_texture;
    direct_color_texture_owned_ = false;
  }
  direct_color_source_ = target;
  direct_color_ms_ = ms;
  direct_color_same_layout_ = same_layout;
  direct_color_variant_ = variant;
  direct_color_source_info_ = {uint32_t(rt_color_format), src_key.base_tiles,
                               src_pitch, uint32_t(src_key.msaa_samples)};
  if (GetMetalEnvFlags().canonical_sync_log) {
    XELOGW("MetalCanonicalSync direct-resolve fmt={} msaa={} base={} pitch={} "
           "src=(base={} pitch={} msaa={}) "
           "span=[{},+{}x{} step {}] src_xy=({},{}) {}x{} (canonical not packed)",
           direct_color_source_info_.rt_format, msaa_samples, base_tiles,
           pitch_tiles, src_key.base_tiles, src_pitch,
           uint32_t(src_key.msaa_samples), span_base, span_row_length,
           span_rows, span_pitch, source_x, source_y, width, height);
  }
  note(0);
  return true;
}

void MetalRenderTargetCache::EndDirectDepthResolve() {
  direct_depth_source_ = nullptr;
  direct_depth_texture_ = nullptr;
  if (direct_depth_stencil_) {
    id<MTLTexture> released =
        (__bridge_transfer id<MTLTexture>)direct_depth_stencil_;
    (void)released;
    direct_depth_stencil_ = nullptr;
  }
}

void* MetalRenderTargetCache::EnsureDirectDepthStencilView() {
  if (direct_depth_stencil_) {
    return direct_depth_stencil_;
  }
  if (!direct_depth_texture_) {
    return nullptr;
  }
  id<MTLTexture> depth_tex = (__bridge id<MTLTexture>)direct_depth_texture_;
  id<MTLTexture> stencil =
      [depth_tex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
  if (!stencil) {
    return nullptr;
  }
  direct_depth_stencil_ = (__bridge_retained void*)stencil;
  return direct_depth_stencil_;
}

bool MetalRenderTargetCache::BeginDirectDepthResolve(
    uint32_t base_tiles, uint32_t pitch_tiles, uint32_t msaa_samples,
    uint32_t format, uint32_t span_base, uint32_t span_row_length,
    uint32_t span_rows, uint32_t span_pitch, uint32_t source_x,
    uint32_t source_y, uint32_t width, uint32_t height, uint32_t sample_select,
    const void* snapshot) {
  EndDirectDepthResolve();
  if (HasAnyPendingPassLoad()) {
    return false;
  }
  static const bool s_enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_DEPTH_RESOLVE"), true);
  static uint64_t s_attempts = 0, s_counts[6] = {};
  auto note = [&](uint32_t reason) {
    ++s_counts[reason];
    if ((++s_attempts & 1023) == 0 || s_attempts <= 16) {
      XELOGI("MetalDirectDepthResolve: attempts={} taken={} not-eligible={} "
             "no-attachment={} out-of-texture={} tracker={} pipeline={}",
             s_attempts, s_counts[0], s_counts[1], s_counts[2], s_counts[3],
             s_counts[4], s_counts[5]);
    }
  };
  if (!s_enabled) {
    return false;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!sample_edram_raster_enabled_ || !canonical_edram_ || !device ||
      MsaaStencilExtract(device) || sample_select >= 4u || !span_row_length ||
      !span_rows || !width || !height || span_base >= xenos::kEdramTileCount ||
      (snapshot && !CompressSnapshotsEnabled() &&
       !(((__bridge id<MTLTexture>)snapshot).usage &
         MTLTextureUsageShaderWrite)) ||
      !EnsureCanonicalMaterializePipeline()) {
    note(1);
    return false;
  }
  auto newest = [&](uint32_t t) -> MetalEdramAuthorityTracker::AttachmentId {
    const MetalEdramAuthorityTracker::TileState& state =
        canonical_authority_.tile(t);
    if (state.location == MetalEdramAuthorityTracker::Location::kAttachment) {
      return state.authority_attachment;
    }
    if (state.location == MetalEdramAuthorityTracker::Location::kCanonical) {
      return state.clean_attachment;
    }
    return 0;
  };
  const MetalEdramAuthorityTracker::AttachmentId attachment = newest(span_base);
  if (!attachment) {
    note(2);
    return false;
  }
  RenderTarget* render_target = FindCanonicalAttachment(attachment);
  if (!render_target) {
    note(2);
    return false;
  }
  const RenderTargetKey& key = render_target->key();
  if (!key.is_depth || key.base_tiles != base_tiles ||
      key.GetPitchTiles() != pitch_tiles ||
      uint32_t(key.msaa_samples) != msaa_samples ||
      uint32_t(key.GetDepthFormat()) != format) {
    note(2);
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  const bool ms = msaa_samples != uint32_t(xenos::MsaaSamples::k1X) &&
                  target->msaa_texture() != nullptr;
  id<MTLTexture> texture =
      ms ? (__bridge id<MTLTexture>)target->msaa_texture()
         : (__bridge id<MTLTexture>)target->texture();
  const uint32_t expected_ms_samples =
      msaa_samples >= uint32_t(xenos::MsaaSamples::k4X) ? 4u : 2u;
  if (!texture || (ms && target->sample_count() != expected_ms_samples)) {
    note(2);
    return false;
  }
  const uint32_t x_shift =
      msaa_samples >= uint32_t(xenos::MsaaSamples::k4X) ? 1u : 0u;
  const uint32_t y_shift =
      msaa_samples >= uint32_t(xenos::MsaaSamples::k2X) ? 1u : 0u;
  const uint32_t x_extra = x_shift ? 0u : ((sample_select >> 1u) & 1u);
  const uint32_t y_extra = y_shift ? 0u : (sample_select & 1u);
  if ((uint64_t(source_x) + width) * draw_resolution_scale_x() + x_extra >
          texture.width ||
      (uint64_t(source_y) + height) * draw_resolution_scale_y() + y_extra >
          texture.height) {
    note(3);
    return false;
  }
  for (uint32_t row = 0; row < span_rows; ++row) {
    const uint32_t row_start = span_base + row * span_pitch;
    for (uint32_t t = row_start; t < row_start + span_row_length; ++t) {
      if (t >= xenos::kEdramTileCount || newest(t) != attachment) {
        note(4);
        return false;
      }
    }
  }
  if (!EnsureResolveForwardPipeline(
          direct_depth_cs_pipelines_[ms ? 1 : 0],
          ms ? "resolve_direct_depth_cs_ms" : "resolve_direct_depth_cs_1x") ||
      !EnsureResolveForwardPipeline(
          direct_depth_raw_pipelines_[ms ? 1 : 0],
          ms ? "resolve_direct_depth_raw_ms"
             : "resolve_direct_depth_raw_1x")) {
    note(5);
    return false;
  }
  direct_depth_source_ = target;
  direct_depth_texture_ = (__bridge void*)texture;
  direct_depth_ms_ = ms;
  note(0);
  return true;
}

bool MetalRenderTargetCache::ResolveCanonicalColorFused(
    const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
    uint32_t msaa_samples, uint32_t format, bool is_64bpp, uint32_t source_x,
    uint32_t source_y, uint32_t sample_select, bool dest_swap,
    float exp_bias_scale, uint32_t dest_format, uint32_t dest_bpp_log2,
    uint32_t dest_endian, bool raw_copy, void* dest_snapshot,
    uint64_t dest_pixel_format, uint32_t dest_y_offset,
    void* destination_buffer, uint32_t width, uint32_t height,
    const CanonicalScatterDest& scatter, uint32_t dest_number,
    ResolveForward* forward, bool fill_half_pixel_offset) {
  if (!GetMetalEnvFlags().resolve_fused || !sample_edram_raster_enabled_ ||
      !canonical_edram_ || !command_buffer || !dest_snapshot ||
      !destination_buffer || !width || !height || dest_bpp_log2 > 4u ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  id<MTLTexture> snapshot = (__bridge id<MTLTexture>)dest_snapshot;
  if (!(snapshot.usage & MTLTextureUsageShaderWrite)) {
    return false;
  }
  const uint32_t sx = draw_resolution_scale_x();
  const uint32_t sy = draw_resolution_scale_y();
  if (uint64_t(width) * sx > snapshot.width ||
      (uint64_t(dest_y_offset) + height) * sy > snapshot.height) {
    return false;
  }
  // Ensure snapshot and buffer agree on xe_resolve_color_finish() swizzle when
  // dest_swap is set (both non-red-only, or both red-only without A8 special).
  const bool snap_red_only =
      raw_copy && dest_pixel_format == uint64_t(MTLPixelFormatR32Float);
  const bool buf_red_only = dest_bpp_log2 == 0u;
  if (dest_swap && (snap_red_only != buf_red_only ||
                    (buf_red_only && dest_format == 2u))) {
    return false;
  }
  xenos::ColorRenderTargetFormat storage_format =
      xenos::GetStorageColorFormat(xenos::ColorRenderTargetFormat(format));
  if (!IsCanonicalColorFormatSupported(storage_format)) {
    return false;
  }
  const bool direct = direct_color_source_ != nullptr;
  if (direct &&
      static_cast<MetalRenderTarget*>(direct_color_source_)->active_vrs_map()) {
    ExpandVrsRenderTarget(command_buffer,
                          static_cast<RenderTarget*>(direct_color_source_));
  }
  const bool use_forward =
      forward != nullptr && (dest_bpp_log2 == 2u || dest_bpp_log2 == 3u);
  static constexpr const char* kDirectFusedNames[8] = {
      "resolve_direct_color_fused_1x",
      "resolve_direct_color_fused_ms",
      "resolve_direct_color_fused_64_1x",
      "resolve_direct_color_fused_64_ms",
      "resolve_direct_color_fused_raw_1x",
      "resolve_direct_color_fused_raw_ms",
      "resolve_direct_color_fused_64_raw_1x",
      "resolve_direct_color_fused_64_raw_ms",
  };
  static constexpr const char* kDirectFusedFwdNames[8] = {
      "resolve_direct_color_fused_fwd_1x",
      "resolve_direct_color_fused_fwd_ms",
      "resolve_direct_color_fused_fwd_64_1x",
      "resolve_direct_color_fused_fwd_64_ms",
      "resolve_direct_color_fused_fwd_raw_1x",
      "resolve_direct_color_fused_fwd_raw_ms",
      "resolve_direct_color_fused_fwd_64_raw_1x",
      "resolve_direct_color_fused_fwd_64_raw_ms",
  };
  void*& slot =
      direct ? (use_forward
                    ? direct_color_fused_fwd_pipelines_[direct_color_variant_]
                    : direct_color_fused_pipelines_[direct_color_variant_])
             : (use_forward ? canonical_color_fused_fwd_pipeline_
                            : canonical_color_fused_pipeline_);
  const char* name =
      direct ? (use_forward ? kDirectFusedFwdNames[direct_color_variant_]
                            : kDirectFusedNames[direct_color_variant_])
             : (use_forward ? "resolve_canonical_color_fused_fwd"
                            : "resolve_canonical_color_fused");
  if (!EnsureResolveForwardPipeline(slot, name)) {
    return false;
  }
  EdramSurfaceParams surface{
      base_tiles, pitch_tiles, msaa_samples, 0u, uint32_t(is_64bpp),
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  uint32_t fill_hpo = 0u;
  if (ResolveFillHpoEnabled() && (sx > 1 || sy > 1)) {
    if (fill_half_pixel_offset) {
      fill_hpo |= 3u;
    }
    if (direct && PackFillHpoEnabled()) {
      fill_hpo |= static_cast<const MetalRenderTarget*>(direct_color_source_)
                      ->half_pixel_offset_fill_axes();
    }
  }
  struct ResolveParams {
    EdramSurfaceParams surface;
    uint32_t source_x, source_y, dest_y, sample_select;
    uint32_t color_format;
    uint32_t dest_swap;
    uint32_t dest_red_only;
    float exp_bias_scale;
    uint32_t width, height;
    uint32_t dest_format, dest_bpp_log2, dest_endian, raw_copy;
    uint32_t scatter_enable;
    uint32_t dest_base, dest_pitch_aligned;
    uint32_t dest_offset_x, dest_offset_y, dest_extent_bytes;
    uint32_t dest_number;
    uint32_t dest_int_bits;
    uint32_t depth_pass_direction;
    uint32_t fill_half_pixel_offset;
  } params{surface,
           source_x,
           source_y,
           dest_y_offset,
           sample_select,
           uint32_t(storage_format),
           uint32_t(dest_swap),
           uint32_t(buf_red_only),
           exp_bias_scale,
           width,
           height,
           dest_format,
           dest_bpp_log2,
           dest_endian,
           uint32_t(raw_copy),
           1u,
           scatter.dest_base,
           scatter.dest_pitch_aligned,
           scatter.dest_offset_x,
           scatter.dest_offset_y,
           scatter.dest_extent_bytes,
           dest_number,
           0u,
           0u,
           fill_hpo};
  static_assert(sizeof(ResolveParams) == 30u * sizeof(uint32_t));
  const uint32_t snap_pack_1010102 =
      (GetMetalEnvFlags().scaled_packed_color && (sx > 1 || sy > 1) &&
       dest_pixel_format == uint64_t(MTLPixelFormatRGB10A2Unorm))
          ? 1u
          : 0u;
  const uint32_t origin[2] = {0u, dest_y_offset * sy};
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLComputePipelineState> cs = (__bridge id<MTLComputePipelineState>)slot;
  id<MTLComputeCommandEncoder> compute = [command computeCommandEncoder];
  compute.label = direct ? @"rtcache:direct-color-resolve-fused"
                         : @"rtcache:canonical-color-resolve-fused";
  [compute setComputePipelineState:cs];
  if (direct) {
    [compute setTexture:(__bridge id<MTLTexture>)direct_color_texture_
                atIndex:1];
    [compute setBytes:&direct_color_source_info_
               length:sizeof(direct_color_source_info_)
              atIndex:3];
  } else {
    [compute setBuffer:(__bridge id<MTLBuffer>)canonical_edram_
                offset:0
               atIndex:0];
  }
  [compute setBytes:&params length:sizeof(params) atIndex:1];
  [compute setBytes:origin length:sizeof(origin) atIndex:2];
  [compute setBuffer:(__bridge id<MTLBuffer>)destination_buffer
              offset:0
             atIndex:4];
  [compute setBytes:&snap_pack_1010102
             length:sizeof(snap_pack_1010102)
            atIndex:6];
  [compute setTexture:snapshot atIndex:0];
  if (use_forward) {
    BindResolveForward((__bridge void*)compute, *forward);
  }
  MTLSize threads = MTLSizeMake(width * sx, height * sy, 1);
  NSUInteger tw = cs.threadExecutionWidth;
  NSUInteger th =
      std::max<NSUInteger>(1, cs.maxTotalThreadsPerThreadgroup / tw);
  [compute dispatchThreads:threads
      threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
  [compute endEncoding];
  return true;
}

bool MetalRenderTargetCache::ResolveCanonicalDxt3a1111(
    const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
    uint32_t msaa_samples, uint32_t source_x, uint32_t source_y,
    uint32_t sample_select, uint32_t width, uint32_t height,
    void* destination_buffer, uint32_t dest_base, uint32_t dest_pitch_blocks,
    uint32_t dest_offset_bx, uint32_t dest_offset_by,
    uint32_t dest_extent_bytes, uint32_t dest_endian, uint32_t copy_func,
    uint32_t copy_ref, uint32_t copy_mask) {
  if (!sample_edram_raster_enabled_ || !canonical_edram_ || !command_buffer ||
      !destination_buffer || !width || !height ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  if (!EnsureResolveForwardPipeline(canonical_dxt3a_1111_pipeline_,
                                    "resolve_canonical_dxt3a_1111")) {
    return false;
  }
  const uint32_t blocks_w = (width + 3u) >> 2u;
  const uint32_t blocks_h = (height + 3u) >> 2u;
  if (!blocks_w || !blocks_h) {
    return false;
  }
  EdramSurfaceParams surface{
      base_tiles, pitch_tiles, msaa_samples, 0u, 0u,
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct Dxt3a1111Params {
    EdramSurfaceParams surface;
    uint32_t source_x, source_y, sample_select;
    uint32_t blocks_w, blocks_h;
    uint32_t dest_base, dest_pitch_blocks;
    uint32_t dest_offset_bx, dest_offset_by, dest_extent_bytes, dest_endian;
    uint32_t copy_func, copy_ref, copy_mask, pad0;
  } params{surface,
           source_x,
           source_y,
           sample_select,
           blocks_w,
           blocks_h,
           dest_base,
           dest_pitch_blocks,
           dest_offset_bx,
           dest_offset_by,
           dest_extent_bytes,
           dest_endian,
           copy_func,
           copy_ref,
           copy_mask,
           0u};
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLComputePipelineState> cs =
      (__bridge id<MTLComputePipelineState>)canonical_dxt3a_1111_pipeline_;
  id<MTLComputeCommandEncoder> compute = [command computeCommandEncoder];
  compute.label = @"rtcache:canonical-dxt3a-1111";
  [compute setComputePipelineState:cs];
  [compute setBuffer:(__bridge id<MTLBuffer>)canonical_edram_
              offset:0
             atIndex:0];
  [compute setBytes:&params length:sizeof(params) atIndex:1];
  [compute setBuffer:(__bridge id<MTLBuffer>)destination_buffer
              offset:0
             atIndex:2];
  MTLSize threads = MTLSizeMake(blocks_w, blocks_h, 1);
  NSUInteger tw = std::min<NSUInteger>(blocks_w, cs.threadExecutionWidth);
  NSUInteger th = std::min<NSUInteger>(
      blocks_h, std::max<NSUInteger>(1, cs.maxTotalThreadsPerThreadgroup /
                                            std::max<NSUInteger>(1, tw)));
  [compute dispatchThreads:threads
      threadsPerThreadgroup:MTLSizeMake(std::max<NSUInteger>(1, tw),
                                        std::max<NSUInteger>(1, th), 1)];
  [compute endEncoding];
  return true;
}

bool MetalRenderTargetCache::ResolveCanonicalDepthFused(
    const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
    uint32_t msaa_samples, uint32_t format, uint32_t source_x,
    uint32_t source_y, uint32_t sample_select, void* dest_snapshot,
    uint32_t dest_y_offset, uint32_t depth_pass_direction,
    void* destination_buffer, uint32_t width, uint32_t height,
    uint32_t dest_endian, const CanonicalScatterDest& scatter,
    ResolveForward* forward, bool fill_half_pixel_offset) {
  if (!GetMetalEnvFlags().resolve_fused || !sample_edram_raster_enabled_ ||
      !canonical_edram_ || !command_buffer || !dest_snapshot ||
      !destination_buffer || !width || !height ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  id<MTLTexture> snapshot = (__bridge id<MTLTexture>)dest_snapshot;
  if (!(snapshot.usage & MTLTextureUsageShaderWrite)) {
    return false;
  }
  const uint32_t sx = draw_resolution_scale_x();
  const uint32_t sy = draw_resolution_scale_y();
  if (uint64_t(width) * sx > snapshot.width ||
      (uint64_t(dest_y_offset) + height) * sy > snapshot.height) {
    return false;
  }
  const bool direct = direct_depth_source_ != nullptr;
  if (direct &&
      static_cast<MetalRenderTarget*>(direct_depth_source_)->active_vrs_map()) {
    ExpandVrsRenderTarget(command_buffer,
                          static_cast<RenderTarget*>(direct_depth_source_));
  }
  const bool ms = direct_depth_ms_;
  const bool use_forward = forward != nullptr;
  id<MTLTexture> direct_stencil = nil;
  if (direct) {
    direct_stencil = (__bridge id<MTLTexture>)EnsureDirectDepthStencilView();
    if (!direct_stencil) {
      return false;
    }
  }
  void*& slot =
      direct
          ? (use_forward ? direct_depth_fused_fwd_pipelines_[ms ? 1 : 0]
                         : direct_depth_fused_pipelines_[ms ? 1 : 0])
          : (use_forward ? canonical_depth_fused_fwd_pipeline_
                         : canonical_depth_fused_pipeline_);
  const char* name =
      direct
          ? (use_forward ? (ms ? "resolve_direct_depth_fused_fwd_ms"
                               : "resolve_direct_depth_fused_fwd_1x")
                         : (ms ? "resolve_direct_depth_fused_ms"
                               : "resolve_direct_depth_fused_1x"))
          : (use_forward ? "resolve_canonical_depth_fused_fwd"
                         : "resolve_canonical_depth_fused");
  if (!EnsureResolveForwardPipeline(slot, name)) {
    return false;
  }
  EdramSurfaceParams surface{
      base_tiles, pitch_tiles, msaa_samples,
      format == uint32_t(xenos::DepthRenderTargetFormat::kD24FS8) ? 2u : 1u,
      0u, canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  uint32_t fill_hpo = 0u;
  if (ResolveFillHpoEnabled() && (sx > 1 || sy > 1)) {
    if (fill_half_pixel_offset) {
      fill_hpo |= 3u;
    }
    if (direct && PackFillHpoEnabled()) {
      fill_hpo |= static_cast<const MetalRenderTarget*>(direct_depth_source_)
                      ->half_pixel_offset_fill_axes();
    }
  }
  struct ResolveParams {
    EdramSurfaceParams surface;
    uint32_t source_x, source_y, dest_y, sample_select;
    uint32_t color_format;
    uint32_t dest_swap;
    uint32_t dest_red_only;
    float exp_bias_scale;
    uint32_t width, height;
    uint32_t dest_format, dest_bpp_log2, dest_endian, raw_copy;
    uint32_t scatter_enable;
    uint32_t dest_base, dest_pitch_aligned;
    uint32_t dest_offset_x, dest_offset_y, dest_extent_bytes;
    uint32_t dest_number;
    uint32_t dest_int_bits;
    uint32_t depth_pass_direction;
    uint32_t fill_half_pixel_offset;
  } params{surface,
           source_x,
           source_y,
           dest_y_offset,
           sample_select,
           0u,
           0u,
           0u,
           1.0f,
           width,
           height,
           0u,
           2u,
           dest_endian,
           1u,
           1u,
           scatter.dest_base,
           scatter.dest_pitch_aligned,
           scatter.dest_offset_x,
           scatter.dest_offset_y,
           scatter.dest_extent_bytes,
           0u,
           0u,
           depth_pass_direction,
           fill_hpo};
  static_assert(sizeof(ResolveParams) == 30u * sizeof(uint32_t));
  const uint32_t origin[2] = {0u, dest_y_offset * sy};
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLComputePipelineState> cs = (__bridge id<MTLComputePipelineState>)slot;
  id<MTLComputeCommandEncoder> compute = [command computeCommandEncoder];
  compute.label = direct ? @"rtcache:direct-depth-resolve-fused"
                         : @"rtcache:canonical-depth-resolve-fused";
  [compute setComputePipelineState:cs];
  if (direct) {
    [compute setTexture:(__bridge id<MTLTexture>)direct_depth_texture_
                atIndex:1];
    [compute setTexture:direct_stencil atIndex:3];
  } else {
    [compute setBuffer:(__bridge id<MTLBuffer>)canonical_edram_
                offset:0
               atIndex:0];
  }
  [compute setBytes:&params length:sizeof(params) atIndex:1];
  [compute setBytes:origin length:sizeof(origin) atIndex:2];
  [compute setBuffer:(__bridge id<MTLBuffer>)destination_buffer
              offset:0
             atIndex:4];
  [compute setTexture:snapshot atIndex:0];
  if (use_forward) {
    BindResolveForward((__bridge void*)compute, *forward);
  }
  MTLSize threads = MTLSizeMake(width * sx, height * sy, 1);
  NSUInteger tw = cs.threadExecutionWidth;
  NSUInteger th =
      std::max<NSUInteger>(1, cs.maxTotalThreadsPerThreadgroup / tw);
  [compute dispatchThreads:threads
      threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
  [compute endEncoding];
  return true;
}

bool MetalRenderTargetCache::EncodeSnapshotScatterToRam(
    const void* command_buffer, void* snapshot, void* destination_buffer,
    bool is_depth, const SnapshotScatterParams& params) {
  if (!command_buffer || !snapshot || !destination_buffer || !params.width ||
      !params.height || !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  void*& slot = is_depth ? snapshot_scatter_depth_pipeline_
                         : snapshot_scatter_color_pipeline_;
  const char* name = is_depth ? "scatter_snapshot_depth_to_ram"
                              : "scatter_snapshot_color_to_ram";
  if (!EnsureResolveForwardPipeline(slot, name)) {
    return false;
  }
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLComputePipelineState> cs = (__bridge id<MTLComputePipelineState>)slot;
  id<MTLComputeCommandEncoder> compute = [command computeCommandEncoder];
  compute.label = is_depth ? @"rtcache:lazy-scatter-depth-to-ram"
                           : @"rtcache:lazy-scatter-color-to-ram";
  [compute setComputePipelineState:cs];
  [compute setTexture:(__bridge id<MTLTexture>)snapshot atIndex:0];
  [compute setBuffer:(__bridge id<MTLBuffer>)destination_buffer
              offset:0
             atIndex:0];
  [compute setBytes:&params length:sizeof(params) atIndex:1];
  MTLSize threads = MTLSizeMake(params.width, params.height, 1);
  NSUInteger tw = cs.threadExecutionWidth;
  NSUInteger th =
      std::max<NSUInteger>(1, cs.maxTotalThreadsPerThreadgroup / tw);
  [compute dispatchThreads:threads
      threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
  [compute endEncoding];
  return true;
}

bool MetalRenderTargetCache::CompressSnapshotsEnabled() const {
  // At >= 2x draw resolution scale, omitting MTLTextureUsageShaderWrite keeps
  // Apple Silicon lossless GPU compression active on every resolved G-buffer,
  // HDR, depth, and shadow snapshot texture (writes use DMA blit or direct
  // fragment resolve with DontCare on full-snapshot covers).
  // XE_METAL_COMPRESS_SNAPSHOTS=0 rolls back to uncompressed compute writes;
  // XE_METAL_COMPRESS_SNAPSHOTS=1 forces it on at 1x too.
  static const int s_override = [] {
    const char* v = std::getenv("XE_METAL_COMPRESS_SNAPSHOTS");
    if (!v || !v[0]) return -1;
    return (v[0] == '0' && !v[1]) ? 0 : 1;
  }();
  if (s_override >= 0) {
    return s_override != 0;
  }
  if (device_ && ![(__bridge id<MTLDevice>)device_ hasUnifiedMemory]) {
    // Discrete AMD GPUs benefit from RDNA hardware DCC on resolved snapshots
    // at 1x as well (2.8x faster snapshot writes vs ShaderWrite compute).
    return true;
  }
  return draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1;
}

static uint64_t SnapshotPixelFormatBytesPerPixel(uint64_t pixel_format) {
  switch ((MTLPixelFormat)pixel_format) {
    case MTLPixelFormatR8Unorm:
    case MTLPixelFormatR8Snorm:
    case MTLPixelFormatR8Uint:
    case MTLPixelFormatR8Sint:
      return 1u;
    case MTLPixelFormatR16Float:
    case MTLPixelFormatR16Unorm:
    case MTLPixelFormatR16Snorm:
    case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatRG8Snorm:
    case MTLPixelFormatB5G6R5Unorm:
    case MTLPixelFormatA1BGR5Unorm:
    case MTLPixelFormatABGR4Unorm:
      return 2u;
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRGBA16Unorm:
    case MTLPixelFormatRGBA16Snorm:
    case MTLPixelFormatRG32Float:
      return 8u;
    case MTLPixelFormatRGBA32Float:
      return 16u;
    default:
      return 4u;
  }
}

uint64_t MetalRenderTargetCache::SnapshotSpareBudgetBytes() const {
  // Global cap on idle cold snapshot spares across all guest bases so 8 GB
  // Macs (M1 / Neo) don't accumulate hundreds of MB of unused 2x/3x spares.
  // XE_METAL_SNAPSHOT_SPARE_BUDGET_MB=0 disables the global cap (exact
  // rollback); positive values set an explicit MiB cap.
  static const int64_t s_override_mb = []() -> int64_t {
    const char* v = std::getenv("XE_METAL_SNAPSHOT_SPARE_BUDGET_MB");
    if (!v || !v[0]) return -1;
    return std::strtoll(v, nullptr, 10);
  }();
  if (s_override_mb == 0) {
    return 0;  // Disabled: unlimited global spares.
  }
  if (s_override_mb > 0) {
    return uint64_t(s_override_mb) * 1024ull * 1024ull;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  const uint64_t working_set =
      device ? uint64_t(device.recommendedMaxWorkingSetSize) : 0ull;
  constexpr uint64_t kGiB = 1024ull * 1024ull * 1024ull;
  constexpr uint64_t kMiB = 1024ull * 1024ull;
  if (working_set > 0 && working_set <= 6ull * kGiB) {
    return 96ull * kMiB;   // 8 GB unified-memory Macs (M1 / MacBook Neo)
  }
  if (working_set > 0 && working_set <= 12ull * kGiB) {
    return 192ull * kMiB;  // 16 GB Macs (base M4)
  }
  static const bool s_discrete_snapshot_pool = [] {
    const char* v = std::getenv("XE_METAL_DISCRETE_SNAPSHOT_POOL");
    return !(v && v[0] == '0' && !v[1]);
  }();
  if (s_discrete_snapshot_pool && device && !device.hasUnifiedMemory &&
      working_set >= 12ull * kGiB) {
    return 1024ull * kMiB;  // 16+ GB dedicated VRAM (e.g. RX 6900 XT at 3x)
  }
  return 384ull * kMiB;    // 24+ GB Macs
}

uint64_t MetalRenderTargetCache::TrimColdSnapshotSparesToBudget(
    uint64_t protected_key, uint64_t budget) {
  const uint64_t sx = draw_resolution_scale_x();
  const uint64_t sy = draw_resolution_scale_y();
  auto spare_bytes = [&](const SnapshotVariant& v) -> uint64_t {
    return uint64_t(v.width) * sx * uint64_t(v.height) * sy *
           SnapshotPixelFormatBytesPerPixel(v.pixel_format);
  };
  uint64_t total_bytes = 0;
  for (const auto& entry : resolve_snapshots_) {
    for (const auto& v : entry.second.spares) {
      if (v.texture) {
        total_bytes += spare_bytes(v);
      }
    }
  }
  const uint64_t initial_bytes = total_bytes;
  while (total_bytes > budget) {
    uint64_t victim_key = 0;
    size_t victim_idx = SIZE_MAX;
    uint64_t oldest_seq = UINT64_MAX;
    // Prefer evicting spares from other guest bases first; only evict from
    // `protected_key` if no other base has spares left.
    for (int pass = 0; pass < 2 && victim_idx == SIZE_MAX; ++pass) {
      for (const auto& entry : resolve_snapshots_) {
        if (pass == 0 && entry.first == protected_key) {
          continue;
        }
        const auto& spares = entry.second.spares;
        for (size_t i = 0; i < spares.size(); ++i) {
          if (spares[i].texture && spares[i].last_use_seq < oldest_seq) {
            oldest_seq = spares[i].last_use_seq;
            victim_key = entry.first;
            victim_idx = i;
          }
        }
      }
    }
    if (victim_idx == SIZE_MAX) {
      break;
    }
    auto& spares = resolve_snapshots_[victim_key].spares;
    SnapshotVariant evicted = spares[victim_idx];
    spares.erase(spares.begin() + ptrdiff_t(victim_idx));
    const uint64_t evicted_bytes = spare_bytes(evicted);
    total_bytes = total_bytes > evicted_bytes ? (total_bytes - evicted_bytes) : 0;
    if (evicted.texture) {
      if (snapshot_retire_callback_) {
        snapshot_retire_callback_(evicted.texture);
      }
      deferred_texture_releases_.emplace_back(
          MetalCommandProcessor::S7TagsOff()
              ? 0
              : command_processor_.CurrentEncodingSubmission(),
          evicted.texture);
    }
    if (evicted.view_2d) {
      deferred_texture_releases_.emplace_back(
          MetalCommandProcessor::S7TagsOff()
              ? 0
              : command_processor_.CurrentEncodingSubmission(),
          evicted.view_2d);
    }
    if (evicted.bgra_view) {
      if (snapshot_retire_callback_) {
        snapshot_retire_callback_(evicted.bgra_view);
      }
      deferred_texture_releases_.emplace_back(
          MetalCommandProcessor::S7TagsOff()
              ? 0
              : command_processor_.CurrentEncodingSubmission(),
          evicted.bgra_view);
    }
  }
  return initial_bytes > total_bytes ? (initial_bytes - total_bytes) : 0;
}

void MetalRenderTargetCache::TrimColdSnapshotSpares(uint64_t protected_key) {
  const uint64_t budget = SnapshotSpareBudgetBytes();
  if (budget == 0) {
    return;
  }
  TrimColdSnapshotSparesToBudget(protected_key, budget);
}

uint64_t MetalRenderTargetCache::TrimColdSnapshotSparesForMemoryPressure(
    bool critical) {
  const uint64_t budget = SnapshotSpareBudgetBytes();
  const uint64_t target = critical ? 0ull : (budget > 0 ? budget / 4 : 0ull);
  return TrimColdSnapshotSparesToBudget(UINT64_MAX, target);
}

void* MetalRenderTargetCache::EnsureSnapshotBgraView(Snapshot& slot) {
  if (slot.bgra_view) {
    return slot.bgra_view;
  }
  if (!slot.texture) {
    return nullptr;
  }
  id<MTLTexture> base = (__bridge id<MTLTexture>)slot.texture;
  id<MTLTexture> view = [base
      newTextureViewWithPixelFormat:base.pixelFormat
                        textureType:base.textureType
                             levels:NSMakeRange(0, base.mipmapLevelCount)
                             slices:NSMakeRange(0, base.arrayLength)
                            swizzle:MTLTextureSwizzleChannelsMake(
                                        MTLTextureSwizzleBlue,
                                        MTLTextureSwizzleGreen,
                                        MTLTextureSwizzleRed,
                                        MTLTextureSwizzleAlpha)];
  if (!view) {
    return nullptr;
  }
  slot.bgra_view = (__bridge_retained void*)view;
  return slot.bgra_view;
}

void* MetalRenderTargetCache::GetActiveSnapshotConsumerView(
    void* backing_snapshot) const {
  if (!backing_snapshot) {
    return nullptr;
  }
  auto kit = snapshot_key_by_texture_.find(backing_snapshot);
  if (kit == snapshot_key_by_texture_.end()) {
    return backing_snapshot;
  }
  auto sit = resolve_snapshots_.find(kit->second);
  if (sit != resolve_snapshots_.end() &&
      sit->second.texture == backing_snapshot &&
      sit->second.active_bgra_swizzle && sit->second.bgra_view) {
    return sit->second.bgra_view;
  }
  return backing_snapshot;
}

void* MetalRenderTargetCache::EnsureSnapshotTexture(
    uint64_t snap_key, uint32_t width, uint32_t height, uint64_t pixel_format,
    bool skip_initial_clear, uint32_t guest_bytes_per_texel) {
  // Key by (base, format): JC2 resolves color (BGRA8) and depth (R32F) to
  // the same guest base — a single-slot map destroyed/recreated the snapshot
  // EVERY resolve, and each new texture burned a bindless view slot until
  // the heap ran dry a few minutes into gameplay (black samples, then a
  // frozen present).
  auto it = resolve_snapshots_.find(snap_key);
  static const bool s_reuse_pool = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_SNAPSHOT_REUSE_POOL"), true);
  if (it != resolve_snapshots_.end() && it->second.texture &&
      it->second.pixel_format == pixel_format &&
      it->second.width == width && it->second.height == height) {
    if (guest_bytes_per_texel) {
      it->second.guest_bytes_per_texel = guest_bytes_per_texel;
    }
    return it->second.texture;
  }
  // Check per-base spare variants before allocating/retiring: transient EDRAM
  // resolve pools frequently alternate between e.g. 1280x720 and 640x360 at
  // the same base every frame.
  if (s_reuse_pool && it != resolve_snapshots_.end() &&
      !it->second.spares.empty()) {
    auto& spares = it->second.spares;
    for (size_t i = 0; i < spares.size(); ++i) {
      if (spares[i].texture && spares[i].pixel_format == pixel_format &&
          spares[i].width == width && spares[i].height == height) {
        SnapshotVariant hit = spares[i];
        if (it->second.texture) {
          snapshot_key_by_texture_.erase(it->second.texture);
          spares[i] = SnapshotVariant{it->second.texture, it->second.view_2d,
                                      it->second.bgra_view,
                                      it->second.width, it->second.height,
                                      it->second.pixel_format,
                                      ++snapshot_spare_use_seq_};
        } else {
          spares.erase(spares.begin() + ptrdiff_t(i));
        }
        it->second.texture = hit.texture;
        it->second.view_2d = hit.view_2d;
        it->second.bgra_view = hit.bgra_view;
        it->second.active_bgra_swizzle = false;
        it->second.width = hit.width;
        it->second.height = hit.height;
        it->second.pixel_format = hit.pixel_format;
        it->second.guest_bytes_per_texel = guest_bytes_per_texel;
        snapshot_key_by_texture_[hit.texture] = snap_key;
        return it->second.texture;
      }
    }
  }
  std::vector<SnapshotVariant> preserved_spares;
  if (it != resolve_snapshots_.end()) {
    preserved_spares = std::move(it->second.spares);
    if (it->second.texture) {
      snapshot_key_by_texture_.erase(it->second.texture);
      if (s_reuse_pool) {
        preserved_spares.push_back(SnapshotVariant{
            it->second.texture, it->second.view_2d, it->second.bgra_view,
            it->second.width, it->second.height, it->second.pixel_format,
            ++snapshot_spare_use_seq_});
        it->second.texture = nullptr;
        it->second.view_2d = nullptr;
        it->second.bgra_view = nullptr;
        it->second.active_bgra_swizzle = false;
        const uint64_t host_pixels =
            uint64_t(width) * draw_resolution_scale_x() *
            uint64_t(height) * draw_resolution_scale_y();
        static const bool s_discrete_snapshot_pool = [] {
          const char* v = std::getenv("XE_METAL_DISCRETE_SNAPSHOT_POOL");
          return !(v && v[0] == '0' && !v[1]);
        }();
        id<MTLDevice> dev = (__bridge id<MTLDevice>)device_;
        const bool discrete_large_vram =
            s_discrete_snapshot_pool && dev && !dev.hasUnifiedMemory &&
            uint64_t(dev.recommendedMaxWorkingSetSize) >= (8ull << 30);
        const bool unified_large_ram =
            s_discrete_snapshot_pool && dev && dev.hasUnifiedMemory &&
            uint64_t(dev.recommendedMaxWorkingSetSize) >= (10ull << 30);
        const size_t max_spares =
            discrete_large_vram
                ? 4u
                : (host_pixels >= 2000000u ? (unified_large_ram ? 3u : 1u)
                                           : 2u);
        while (preserved_spares.size() > max_spares) {
          SnapshotVariant evicted = preserved_spares.front();
          preserved_spares.erase(preserved_spares.begin());
          if (evicted.texture) {
            if (snapshot_retire_callback_) {
              snapshot_retire_callback_(evicted.texture);
            }
            deferred_texture_releases_.emplace_back(
                MetalCommandProcessor::S7TagsOff()
                    ? 0
                    : command_processor_.CurrentEncodingSubmission(),
                evicted.texture);
          }
          if (evicted.view_2d) {
            deferred_texture_releases_.emplace_back(
                MetalCommandProcessor::S7TagsOff()
                    ? 0
                    : command_processor_.CurrentEncodingSubmission(),
                evicted.view_2d);
          }
          if (evicted.bgra_view) {
            if (snapshot_retire_callback_) {
              snapshot_retire_callback_(evicted.bgra_view);
            }
            deferred_texture_releases_.emplace_back(
                MetalCommandProcessor::S7TagsOff()
                    ? 0
                    : command_processor_.CurrentEncodingSubmission(),
                evicted.bgra_view);
          }
        }
      } else {
        if (snapshot_retire_callback_) {
          snapshot_retire_callback_(it->second.texture);
          if (it->second.bgra_view) {
            snapshot_retire_callback_(it->second.bgra_view);
          }
        }
        deferred_texture_releases_.emplace_back(
            MetalCommandProcessor::S7TagsOff()
                ? 0
                : command_processor_.CurrentEncodingSubmission(),
            it->second.texture);
        if (it->second.view_2d) {
          deferred_texture_releases_.emplace_back(
              MetalCommandProcessor::S7TagsOff()
                  ? 0
                  : command_processor_.CurrentEncodingSubmission(),
              it->second.view_2d);
          it->second.view_2d = nullptr;
        }
        if (it->second.bgra_view) {
          deferred_texture_releases_.emplace_back(
              MetalCommandProcessor::S7TagsOff()
                  ? 0
                  : command_processor_.CurrentEncodingSubmission(),
              it->second.bgra_view);
          it->second.bgra_view = nullptr;
        }
        it->second.texture = nullptr;
        it->second.active_bgra_swizzle = false;
      }
    }
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  MTLTextureDescriptor* desc = [[MTLTextureDescriptor alloc] init];
  // 2D array so the texture cache (ForceTextureArray reads) can sample it.
  desc.textureType = MTLTextureType2DArray;
  desc.pixelFormat = (MTLPixelFormat)pixel_format;
  // At the draw resolution scale; the record below keeps guest dimensions,
  // which the serving rules compare.
  desc.width = width * draw_resolution_scale_x();
  desc.height = height * draw_resolution_scale_y();
  desc.arrayLength = 1;
  desc.mipmapLevelCount = 1;
  desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
  if (!CompressSnapshotsEnabled()) {
    desc.usage |= MTLTextureUsageShaderWrite;
  }
  desc.storageMode = MTLStorageModePrivate;
  id<MTLTexture> texture = nil;
  if (snapshot_texture_allocator_) {
    texture = (__bridge_transfer id<MTLTexture>)snapshot_texture_allocator_(
        (__bridge void*)desc);
  }
  if (!texture) {
    texture = [device newTextureWithDescriptor:desc];
  }
  if (!texture) {
    XELOGE("MetalRenderTargetCache: failed to create {}x{} resolve snapshot",
           width, height);
    if (it != resolve_snapshots_.end()) {
      it->second.spares = std::move(preserved_spares);
    }
    return nullptr;
  }
  if (!skip_initial_clear) {
    ClearTextureAtCreation((__bridge void*)texture, /*is_depth=*/false);
  }
  Snapshot& slot = resolve_snapshots_[snap_key];
  slot.texture = (__bridge_retained void*)texture;
  slot.view_2d = nullptr;
  slot.bgra_view = nullptr;
  slot.active_bgra_swizzle = false;
  slot.width = width;
  slot.height = height;
  slot.pixel_format = pixel_format;
  slot.guest_bytes_per_texel = guest_bytes_per_texel;
  slot.spares = std::move(preserved_spares);
  snapshot_key_by_texture_[slot.texture] = snap_key;
  if (s_reuse_pool && !slot.spares.empty()) {
    TrimColdSnapshotSpares(snap_key);
  }
  return slot.texture;
}

void MetalRenderTargetCache::DrainDeferredReleases(
    uint64_t completed_submission) {
  // UINT64_MAX is the quiesced teardown/clear drain: nothing is in flight and
  // the texture cache's bridges are retired by those paths themselves.
  bool guarded = deferred_release_guard_ && completed_submission != UINT64_MAX;
  std::vector<void*> held;
  auto it = std::remove_if(
      deferred_texture_releases_.begin(), deferred_texture_releases_.end(),
      [&](const std::pair<uint64_t, void*>& entry) {
        if (entry.first > completed_submission) {
          return false;
        }
        if (guarded && deferred_release_guard_(entry.second)) {
          held.push_back(entry.second);
          return true;
        }
        id<MTLTexture> released = (__bridge_transfer id<MTLTexture>)entry.second;
        (void)released;
        return true;
      });
  deferred_texture_releases_.erase(it, deferred_texture_releases_.end());
  if (!held.empty()) {
    uint64_t submission = MetalCommandProcessor::S7TagsOff()
                              ? 0
                              : command_processor_.CurrentEncodingSubmission();
    static uint32_t s_held_logs = 0;
    if (s_held_logs++ < 8) {
      XELOGW("MetalRenderTargetCache: {} replaced snapshot(s) still named by a "
             "texture cache bridge at release; bridge retired, release held "
             "to submission {}",
             held.size(), submission);
    }
    for (void* texture : held) {
      deferred_texture_releases_.emplace_back(submission, texture);
    }
  }
}

uint32_t MetalRenderTargetCache::ReleaseResolveSnapshotsForBases(
    const std::vector<std::pair<uint32_t, void*>>& bases,
    std::vector<uint32_t>* released_bases_out) {
  uint32_t released = 0;
  for (const auto& entry : bases) {
    uint32_t base = entry.first;
    void* expected_texture = entry.second;
    // Color snapshots only: key is (base << 1) | is_r32f, and the depth/R32F
    // companion at the same base belongs to a bridge that was retained.
    auto it = resolve_snapshots_.find(uint64_t(base) << 1);
    if (it == resolve_snapshots_.end()) {
      continue;
    }
    // Identity check: the snapshot at this base may have been REPLACED since
    // the bridge was registered (EnsureResolveSnapshot creates a new texture
    // when a resolve needs a bigger one). Releasing then would destroy a newer
    // object the bridge never named and other consumers may still hold.
    if (!expected_texture || (it->second.texture != expected_texture &&
                              it->second.bgra_view != expected_texture)) {
      static uint32_t s_mismatch_logs = 0;
      if (s_mismatch_logs++ < 8) {
        XELOGW("MetalRenderTargetCache: cache clear skipped resolve snapshot "
               "{:08X} -- the bridge named a different texture than the one now "
               "at that base (snapshot replaced since registration); the whole "
               "current generation at this base is retained",
               base);
      }
      continue;  // NOT reported as released: the newer generation stays whole.
    }
    if (it->second.texture) {
      snapshot_key_by_texture_.erase(it->second.texture);
      // Immediate release: the caller runs only at the quiesced clear
      // boundary, where no submission can still be reading this texture.
      id<MTLTexture> snapshot = (__bridge_transfer id<MTLTexture>)it->second.texture;
      (void)snapshot;
    }
    if (it->second.view_2d) {
      id<MTLTexture> v2d = (__bridge_transfer id<MTLTexture>)it->second.view_2d;
      (void)v2d;
    }
    if (it->second.bgra_view) {
      id<MTLTexture> bv = (__bridge_transfer id<MTLTexture>)it->second.bgra_view;
      (void)bv;
    }
    for (auto& spare : it->second.spares) {
      if (spare.texture) {
        id<MTLTexture> released =
            (__bridge_transfer id<MTLTexture>)spare.texture;
        (void)released;
      }
      if (spare.view_2d) {
        id<MTLTexture> v2d = (__bridge_transfer id<MTLTexture>)spare.view_2d;
        (void)v2d;
      }
      if (spare.bgra_view) {
        id<MTLTexture> bv = (__bridge_transfer id<MTLTexture>)spare.bgra_view;
        (void)bv;
      }
    }
    resolve_snapshots_.erase(it);
    if (released_bases_out) {
      released_bases_out->push_back(base);
    }
    ++released;
  }
  return released;
}

void MetalRenderTargetCache::LogResolveSnapshotHashes(void* queue,
                                                      uint32_t swap_index) {
  if (!queue || resolve_snapshots_.empty()) {
    return;
  }
  id<MTLCommandQueue> command_queue = (__bridge id<MTLCommandQueue>)queue;
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  // Deterministic emission order so per-loop logs diff line-for-line.
  std::vector<uint64_t> keys;
  keys.reserve(resolve_snapshots_.size());
  for (const auto& pair : resolve_snapshots_) {
    if (pair.second.texture) {
      keys.push_back(pair.first);
    }
  }
  std::sort(keys.begin(), keys.end());
  for (uint64_t key : keys) {
    const Snapshot& snap = resolve_snapshots_[key];
    id<MTLTexture> texture = (__bridge id<MTLTexture>)snap.texture;
    uint32_t bytes_per_pixel = 0;
    switch (texture.pixelFormat) {
      case MTLPixelFormatBGRA8Unorm:
      case MTLPixelFormatRGBA8Unorm:
      case MTLPixelFormatR32Float:
      case MTLPixelFormatRG16Float:
      case MTLPixelFormatRG16Unorm:
      case MTLPixelFormatRGB10A2Unorm:
        bytes_per_pixel = 4;
        break;
      case MTLPixelFormatRGBA16Float:
      case MTLPixelFormatRGBA16Unorm:
      case MTLPixelFormatRG32Float:
        bytes_per_pixel = 8;
        break;
      default:
        XELOGW("MetalSnapHash swap={} base={:08X} kind={} fmt={} UNHASHED",
               swap_index, uint32_t(key >> 1), (key & 1) ? "r32f" : "color",
               uint64_t(texture.pixelFormat));
        continue;
    }
    size_t width = texture.width;
    size_t height = texture.height;
    size_t row_bytes = width * bytes_per_pixel;
    size_t total_bytes = row_bytes * height;
    id<MTLBuffer> readback =
        [device newBufferWithLength:total_bytes
                            options:MTLResourceStorageModeShared];
    if (!readback) {
      XELOGW("MetalSnapHash swap={} base={:08X} readback alloc failed",
             swap_index, uint32_t(key >> 1));
      continue;
    }
    id<MTLCommandBuffer> command_buffer = [command_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
    blit.label = @"rtcache:snaphash";
    [blit copyFromTexture:texture
                     sourceSlice:0
                     sourceLevel:0
                    sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(width, height, 1)
                        toBuffer:readback
               destinationOffset:0
          destinationBytesPerRow:row_bytes
        destinationBytesPerImage:total_bytes];
    [blit endEncoding];
    [command_buffer commit];
    [command_buffer waitUntilCompleted];
    const uint8_t* bytes = static_cast<const uint8_t*>(readback.contents);
    uint64_t hash = 14695981039346656037ull;  // FNV-1a 64.
    for (size_t i = 0; i < total_bytes; ++i) {
      hash = (hash ^ bytes[i]) * 1099511628211ull;
    }
    XELOGI("MetalSnapHash swap={} base={:08X} kind={} {}x{} fmt={} hash={:016X}",
           swap_index, uint32_t(key >> 1), (key & 1) ? "r32f" : "color",
           uint32_t(width), uint32_t(height), uint64_t(texture.pixelFormat),
           hash);
  }
}

uint32_t MetalRenderTargetCache::ReleaseAllResolveSnapshots() {
  // See the header. Immediate (not deferred) release: the replay-reset seam
  // runs only where every submission has completed, the same argument that
  // makes ReleaseResolveSnapshotsForBases' immediate release legal.
  uint32_t released = 0;
  for (auto& pair : resolve_snapshots_) {
    if (pair.second.texture) {
      id<MTLTexture> snapshot =
          (__bridge_transfer id<MTLTexture>)pair.second.texture;
      (void)snapshot;
      pair.second.texture = nullptr;
      ++released;
    }
    if (pair.second.view_2d) {
      id<MTLTexture> v2d = (__bridge_transfer id<MTLTexture>)pair.second.view_2d;
      (void)v2d;
      pair.second.view_2d = nullptr;
    }
    if (pair.second.bgra_view) {
      id<MTLTexture> bv =
          (__bridge_transfer id<MTLTexture>)pair.second.bgra_view;
      (void)bv;
      pair.second.bgra_view = nullptr;
    }
    pair.second.active_bgra_swizzle = false;
    for (auto& spare : pair.second.spares) {
      if (spare.texture) {
        id<MTLTexture> released_spare =
            (__bridge_transfer id<MTLTexture>)spare.texture;
        (void)released_spare;
      }
      if (spare.view_2d) {
        id<MTLTexture> v2d = (__bridge_transfer id<MTLTexture>)spare.view_2d;
        (void)v2d;
      }
      if (spare.bgra_view) {
        id<MTLTexture> bv = (__bridge_transfer id<MTLTexture>)spare.bgra_view;
        (void)bv;
      }
    }
    pair.second.spares.clear();
  }
  resolve_snapshots_.clear();
  snapshot_key_by_texture_.clear();
  snapshot_strip_heights_.clear();
  snapshot_strip_candidates_.clear();
  return released;
}

void MetalRenderTargetCache::ResetForReplayRestore() {
  update_memo_.valid = false;
  mark_fast_memo_.valid = false;
  ++rt_update_generation_;
  // See the header. Order: destroy first (retirements land in the deferred
  // list), drain last -- the same shape Shutdown uses.
  d2c_lineage_.InvalidateAll();
  presentable_color_target_ = nullptr;  // borrowed from a render target.
  presentable_color_rt_ = nullptr;
  // Destroys every pool render target regardless of EDRAM ownership --
  // ownership is re-seeded from scratch by the imminent restore
  // (PrepareFullEdram1280xRenderTargetForSnapshotRestoration) -- and re-seeds
  // the empty full-range ownership entry.
  DestroyAllRenderTargets(/*shutting_down=*/false);
  // last_update_* attachment pointers may name just-destroyed targets; force
  // the next Update to rebuild instead of reusing them.
  ResetAccumulatedRenderTargets();
  DrainDeferredReleases(UINT64_MAX);
}

void* MetalRenderTargetCache::GetResolveSnapshot(uint32_t dest_base) const {
  // Composite key: base<<1 | is_r32f. Callers (present, RT-as-texture
  // bridge) want the COLOR snapshot; fall back to depth only if that's all
  // there is.
  auto it = resolve_snapshots_.find(uint64_t(dest_base) << 1);
  if (it != resolve_snapshots_.end() && it->second.texture) {
    return (it->second.active_bgra_swizzle && it->second.bgra_view)
               ? it->second.bgra_view
               : it->second.texture;
  }
  it = resolve_snapshots_.find((uint64_t(dest_base) << 1) | 1);
  return it != resolve_snapshots_.end() ? it->second.texture : nullptr;
}

void* MetalRenderTargetCache::FindContainingDepthTileSnapshot(
    uint32_t dest_base, uint32_t pitch, uint32_t width, uint32_t height,
    uint32_t* x_out, uint32_t* y_out, uint32_t* parent_base_out) const {
  if (!pitch || (pitch & 31)) {
    return nullptr;
  }
  const uint32_t tiles_per_row = pitch >> 5;
  for (const auto& pair : resolve_snapshots_) {
    const Snapshot& snap = pair.second;
    if ((pair.first & (kAssemblySnapshotKeyFlag | kRawDepthSnapshotKeyFlag)) ||
        !(pair.first & 1) || !snap.texture ||
        snap.pixel_format != uint64_t(MTLPixelFormatR32Float) ||
        snap.width != pitch) {
      continue;
    }
    const uint32_t snap_base = uint32_t(pair.first >> 1);
    if (dest_base <= snap_base) {
      continue;
    }
    // 32x32 tiles of 4-byte texels: 4 KB each, row-major by tile row.
    const uint32_t delta = dest_base - snap_base;
    if (delta & 4095) {
      continue;
    }
    const uint32_t tile = delta >> 12;
    const uint32_t x = (tile % tiles_per_row) << 5;
    const uint32_t y = (tile / tiles_per_row) << 5;
    if (x + width > snap.width || y + height > snap.height) {
      continue;
    }
    *x_out = x;
    *y_out = y;
    if (parent_base_out) {
      *parent_base_out = snap_base;
    }
    return snap.texture;
  }
  return nullptr;
}

void* MetalRenderTargetCache::FindContainingSnapshot(
    uint32_t dest_base, uint64_t pixel_format, uint32_t* y_offset_out,
    uint32_t strip_width, uint32_t strip_height) const {
  void* best_texture = nullptr;
  uint32_t best_base = 0;
  uint32_t best_y = 0;
  for (const auto& pair : resolve_snapshots_) {
    const Snapshot& snap = pair.second;
    if (pair.first & (kAssemblySnapshotKeyFlag | kRawDepthSnapshotKeyFlag)) {
      // Column assemblies and raw-depth companions are not strip parents.
      continue;
    }
    if (!snap.texture) {
      continue;
    }
    const uint32_t snap_base = uint32_t(pair.first >> 1);
    const uint32_t snap_bpt =
        snap.guest_bytes_per_texel
            ? snap.guest_bytes_per_texel
            : SnapshotGuestBytesPerTexel(snap.pixel_format);
    metal::StripParentCandidate candidate{snap_base, snap.width, snap.height,
                                          snap.pixel_format, snap_bpt};
    uint32_t strip_y = 0;
    if (!metal::StripParentMatches(candidate, dest_base, pixel_format,
                                   strip_width, strip_height,
                                   /*match_format=*/true,
                                   /*match_geometry=*/true, &strip_y)) {
      continue;
    }
    if (!best_texture || snap_base > best_base) {
      best_texture = snap.texture;
      best_base = snap_base;
      best_y = strip_y;
    }
  }
  if (best_texture && y_offset_out) {
    *y_offset_out = best_y;
  }
  return best_texture;
}


}  // namespace metal
}  // namespace gpu
}  // namespace xe
