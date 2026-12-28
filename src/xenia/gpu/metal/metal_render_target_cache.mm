/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_render_target_cache.h"
#include "xenia/gpu/metal/metal_draw_resolution_scale.h"
#include "xenia/gpu/metal/metal_rt_internal.h"
#include "xenia/gpu/metal/metal_rt_transfer.h"
#include "xenia/gpu/metal/metal_xenos_sample_positions.h"

#include "xenia/gpu/metal/metal_strip_parent.h"
#include "xenia/gpu/metal/metal_pass_census.h"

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
#include "xenia/gpu/metal/metal_edram_msl.h"
#include "xenia/gpu/metal/metal_encode_stream.h"
#include "xenia/gpu/metal/metal_env_flags.h"
#include "xenia/gpu/render_target_transfer_class.h"
#include "xenia/gpu/xenos.h"
#include "xenia/ui/metal/metal4_queue.h"

DEFINE_bool(
    metal_stencil_export, true,
    "Rebuild depth/stencil render targets from EDRAM in one pass, writing the "
    "stencil value from the shader, instead of one depth pass plus eight "
    "stencil bit-plane passes. Performance only (Just Cause 2 +15% on an M4); "
    "turn off only to troubleshoot a rendering problem. "
    "XE_METAL_STENCIL_EXPORT=0/1 overrides this setting.",
    "GPU");
DEFINE_bool(
    metal_raster_sync_skip, true,
    "Skip re-synchronizing a render target with EDRAM when nothing has "
    "changed since its last synchronization. Performance only (Just Cause 2 "
    "+12% on an M4); turn off only to troubleshoot a rendering problem. "
    "XE_METAL_RASTER_SYNC_SKIP=0/1 overrides this setting.",
    "GPU");
DEFINE_bool(
    metal_raster_mark_skip, true,
    "Skip re-marking EDRAM tiles a render target already owns on every draw. "
    "Performance only (Just Cause 2 +5% on an M4); turn off only to "
    "troubleshoot a rendering problem. XE_METAL_RASTER_MARK_SKIP=0/1 "
    "overrides this setting.",
    "GPU");
DEFINE_bool(
    metal_mark_draw_rows, true,
    "Mark only the EDRAM tile rows a draw's scissor covers as written by the "
    "render target, so a resolve copies those rows back instead of the whole "
    "target. Performance only (F.E.A.R. 52 fewer resolve copies a frame); "
    "turn off only to troubleshoot a rendering problem. "
    "XE_METAL_MARK_DRAW_ROWS=0/1 overrides this setting.",
    "GPU");
DEFINE_bool(
    metal_rt_compressible, true,
    "Create single-sample colour render targets without shader-write access "
    "so Apple GPUs keep them losslessly compressed. Performance only (Crysis "
    "2 +20% at 2x on an M4); a few titles run faster with it off on some "
    "Macs (Lost Planet: Colonies +13% on an M1 Max), which their built-in "
    "game configs set. XE_METAL_RT_COMPRESSIBLE=0/1 overrides this setting.",
    "GPU");
DEFINE_bool(
    metal_resolve_span_coalesce, true,
    "Synchronize a full-width resolve's EDRAM rows as one span instead of row "
    "by row. Performance only (Just Cause 2 +25% on an M4 once the other "
    "optimizations are on); turn off only to troubleshoot a rendering "
    "problem. XE_METAL_RESOLVE_SPAN_COALESCE=0/1 overrides this setting.",
    "GPU");

namespace xe {
namespace gpu {
namespace metal {

const uint64_t MetalRenderTargetCache::kColorFormat = MTLPixelFormatRGBA8Unorm;
// Combined depth+stencil: the guest's D24S8/D24FS8 stencil plane is real state
// (JC2 gates its half-screen passes on it); a stencil-less depth RT silently
// zeroes the stencil byte on every EDRAM round-trip.
const uint64_t MetalRenderTargetCache::kDepthFormat =
    MTLPixelFormatDepth32Float_Stencil8;

namespace {
// Metal feature gates use strict explicit-value semantics. Diagnostics default
// off; promoted pipeline features may default on while exact `NAME=0` remains
// a reliable rollback. Malformed values always fail closed.
bool IsMetalEnvironmentFlagEnabled(const char* name,
                                   bool default_enabled = false) {
  return ParseMetalEnvironmentFlag(std::getenv(name), default_enabled);
}

// Guest color resource format -> host working attachment. With the gamma gate
// off, the base class collapses gamma to plain 8888 before reaching here.
MTLPixelFormat ColorResourceFormatToMetal(
    xenos::ColorRenderTargetFormat format) {
  switch (format) {
    case xenos::ColorRenderTargetFormat::k_8_8_8_8:
      return MTLPixelFormatRGBA8Unorm;
    case xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA:
      return MTLPixelFormatRGBA16Unorm;
    case xenos::ColorRenderTargetFormat::k_2_10_10_10:
    case xenos::ColorRenderTargetFormat::k_2_10_10_10_AS_10_10_10_10:
      return MTLPixelFormatRGB10A2Unorm;
    case xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT:
    case xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT_AS_16_16_16_16:
      return MTLPixelFormatRGBA16Float;
    case xenos::ColorRenderTargetFormat::k_16_16:
      return MTLPixelFormatRG16Snorm;
    case xenos::ColorRenderTargetFormat::k_16_16_16_16:
      return MTLPixelFormatRGBA16Snorm;
    case xenos::ColorRenderTargetFormat::k_16_16_FLOAT:
      return MTLPixelFormatRG16Float;
    case xenos::ColorRenderTargetFormat::k_16_16_16_16_FLOAT:
      return MTLPixelFormatRGBA16Float;
    case xenos::ColorRenderTargetFormat::k_32_FLOAT:
      return MTLPixelFormatR32Float;
    case xenos::ColorRenderTargetFormat::k_32_32_FLOAT:
      return MTLPixelFormatRG32Float;
    default:
      return MTLPixelFormatRGBA8Unorm;
  }
}

struct RangeParams {
  uint32_t start_tiles, end_tiles;
};
NSUInteger GetCanonicalRangeTextureHeight(
    uint32_t base_tiles, uint32_t pitch_tiles, uint32_t msaa_samples,
    uint32_t start_tiles, uint32_t end_tiles, NSUInteger texture_height,
    uint32_t scale_y) {
  (void)start_tiles;
  uint32_t x_shift, y_shift;
  GetMsaaShifts(msaa_samples, x_shift, y_shift);
  (void)x_shift;
  return ComputeCanonicalRangeTextureHeight(
      base_tiles, pitch_tiles, y_shift, end_tiles, uint32_t(texture_height),
      scale_y);
}
// The first texture row a range operation can touch: every row above it lies
// in a tile row strictly above the one holding start_tiles, so the range
// shaders' in-range test rejects all of it.
NSUInteger GetCanonicalRangeTextureRowStart(
    uint32_t base_tiles, uint32_t pitch_tiles, uint32_t msaa_samples,
    uint32_t start_tiles, NSUInteger work_height, NSUInteger texture_height,
    uint32_t scale_y) {
  uint32_t x_shift, y_shift;
  GetMsaaShifts(msaa_samples, x_shift, y_shift);
  (void)x_shift;
  uint32_t row_start = ComputeCanonicalRangeTextureRowStart(
      base_tiles, pitch_tiles, y_shift, start_tiles, uint32_t(texture_height),
      scale_y);
  return std::min<NSUInteger>(row_start, work_height);
}
bool CanonicalRangeCoversWorkArea(uint32_t base_tiles, uint32_t pitch_tiles,
                                  uint32_t msaa_samples, uint32_t start_tiles,
                                  uint32_t end_tiles, NSUInteger work_height,
                                  NSUInteger texture_height, uint32_t scale_y) {
  return CanonicalMaterializeRangeAllowsDontCare(
      base_tiles, pitch_tiles, msaa_samples, start_tiles, end_tiles,
      work_height, texture_height, scale_y);
}
// Compile options defining the scaled EDRAM tile geometry for the canonical
// EDRAM MSL (kEdramMsl's XE_EDRAM_TILE_WIDTH/HEIGHT_SAMPLES). At 1x they equal
// the source's own defaults, so the generated code is unchanged.
MTLCompileOptions* EdramMslCompileOptions(uint32_t tile_width_samples,
                                          uint32_t tile_height_samples) {
  MTLCompileOptions* options = [[MTLCompileOptions alloc] init];
  // XE_METAL_RESOLVE_AVERAGE_FLOAT=1: resolves average 8_8_8_8 samples in
  // float, as before the console's rule was measured (exact rollback).
  static const bool average_float = [] {
    const char* v = std::getenv("XE_METAL_RESOLVE_AVERAGE_FLOAT");
    return v && v[0] == '1' && !v[1];
  }();
  options.preprocessorMacros = @{
    @"XE_EDRAM_TILE_WIDTH_SAMPLES" :
        [NSString stringWithFormat:@"%uu", tile_width_samples],
    @"XE_EDRAM_TILE_HEIGHT_SAMPLES" :
        [NSString stringWithFormat:@"%uu", tile_height_samples],
    @"XE_RESOLVE_AVERAGE_FLOAT" : average_float ? @"1" : @"0",
  };
  return options;
}
}  // namespace

void MetalRenderTargetCache::MetalRenderTarget::RetireStencilView(void*& view) {
  if (view) {
    cache_.deferred_texture_releases_.emplace_back(
        MetalCommandProcessor::S7TagsOff()
            ? 0
            : cache_.command_processor_.CurrentEncodingSubmission(),
        view);
    view = nullptr;
  }
}

void* MetalRenderTargetCache::MetalRenderTarget::EnsureStencilView(bool msaa) {
  void*& slot = msaa ? msaa_stencil_view_ : stencil_view_;
  if (slot) {
    return slot;
  }
  void* base = msaa ? msaa_texture_ : texture_;
  if (!base) {
    return nullptr;
  }
  id<MTLTexture> tex = (__bridge id<MTLTexture>)base;
  id<MTLTexture> view =
      [tex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
  if (!view) {
    return nullptr;
  }
  slot = (__bridge_retained void*)view;
  return slot;
}

MetalRenderTargetCache::MetalRenderTarget::~MetalRenderTarget() {
  RetireStencilView(stencil_view_);
  RetireStencilView(msaa_stencil_view_);
  RetireStencilView(array_view_);
  if (texture_) {
    // Defer, don't free: in-flight encoders may still reference this texture
    // (see the class comment). The cache drains after the frame's GPU work
    // completes.
    cache_.deferred_texture_releases_.emplace_back(
        MetalCommandProcessor::S7TagsOff()
            ? 0
            : cache_.command_processor_.CurrentEncodingSubmission(),
        texture_);
    texture_ = nullptr;
  }
  if (msaa_texture_) {
    // A later texture may reuse the pointer: never let it hit this cache.
    cache_.InvalidateMsaaStencilCache(msaa_texture_, kMsaaStencilNew);
    cache_.deferred_texture_releases_.emplace_back(
        MetalCommandProcessor::S7TagsOff()
            ? 0
            : cache_.command_processor_.CurrentEncodingSubmission(),
        msaa_texture_);
    msaa_texture_ = nullptr;
  }
}

MetalRenderTargetCache::MetalRenderTargetCache(
    const RegisterFile& register_file, const Memory& memory,
    TraceWriter* trace_writer, MetalCommandProcessor& command_processor,
    void* device, uint32_t draw_resolution_scale_x,
    uint32_t draw_resolution_scale_y)
    : RenderTargetCache(register_file, memory, trace_writer,
                        draw_resolution_scale_x, draw_resolution_scale_y),
      command_processor_(command_processor),
      device_(device) {
  tile_stencil_nonzero_.fill(1u);
}

MetalRenderTargetCache::~MetalRenderTargetCache() { Shutdown(); }

bool MetalRenderTargetCache::CanonicalRasterConfigured() {
  return IsMetalEnvironmentFlagEnabled("XE_METAL_SAMPLE_EDRAM", true) &&
         IsMetalEnvironmentFlagEnabled("XE_METAL_SAMPLE_EDRAM_RASTER", true);
}

bool MetalRenderTargetCache::Initialize() {
  InitializeCommon();
  // Canonical per-sample EDRAM and real-MSAA raster views are the promoted
  // default. Exact `XE_METAL_SAMPLE_EDRAM=0` retains the collapsed rollback
  // through the following milestone; the raster flag can also be disabled
  // independently for sample-storage diagnostics.
  sample_edram_enabled_ =
      IsMetalEnvironmentFlagEnabled("XE_METAL_SAMPLE_EDRAM", true);
  const bool sample_edram_raster_configured =
      IsMetalEnvironmentFlagEnabled("XE_METAL_SAMPLE_EDRAM_RASTER", true);
  sample_edram_raster_enabled_ =
      sample_edram_enabled_ && sample_edram_raster_configured;
  // Only the canonical path is range-bounded everywhere a render target is
  // read or written; the collapsed rollback keeps full-height targets.
  // A window offset in the EDRAM bases (an experiment, off) starts ranges past
  // the base and adds next-period keys; not sized here.
  render_target_growth_enabled_ =
      sample_edram_enabled_ && !IsWindowOffsetInEdramSupported();
  const bool sample_edram_raster_explicitly_requested =
      std::getenv("XE_METAL_SAMPLE_EDRAM_RASTER") &&
      IsMetalEnvironmentFlagEnabled("XE_METAL_SAMPLE_EDRAM_RASTER");
  if (sample_edram_raster_explicitly_requested && !sample_edram_enabled_) {
    XELOGW(
        "MetalRenderTargetCache: ignoring XE_METAL_SAMPLE_EDRAM_RASTER=1 "
        "because canonical EDRAM is disabled");
  } else if (!sample_edram_enabled_) {
    XELOGW(
        "MetalRenderTargetCache: canonical EDRAM disabled; using collapsed "
        "rollback path");
  } else if (!sample_edram_raster_enabled_) {
    XELOGW(
        "MetalRenderTargetCache: real-MSAA canonical raster disabled; using "
        "collapsed raster rollback path");
  }
  // Stage B (implement-metal-depth-semantics): host-depth ownership.
  // Exact rollback: XE_METAL_HOST_DEPTH=0. Fails closed while Stage A float24
  // PS conversion is engaged.
  host_depth_gate_enabled_ =
      IsMetalEnvironmentFlagEnabled("XE_METAL_HOST_DEPTH", true);
  f24_ps_engaged_ = cvars::depth_float24_convert_in_pixel_shader;
  if (host_depth_gate_enabled_ && f24_ps_engaged_) {
    XELOGW(
        "MetalRenderTargetCache: host-depth ownership self-disables while "
        "float24 pixel-shader conversion is engaged (PS-converted depth "
        "carries no extra host precision); set "
        "depth_float24_convert_in_pixel_shader=false to use it");
  } else if (host_depth_gate_enabled_) {
    XELOGI("MetalRenderTargetCache: host-depth ownership ENGAGED (stage B)");
  }
  if (sample_edram_enabled_) {
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
    id<MTLBuffer> buffer =
        [device newBufferWithLength:canonical_edram_size()
                            options:MTLResourceStorageModePrivate];
    if (!buffer) {
      XELOGE(
          "MetalRenderTargetCache: canonical EDRAM allocation failed ({} MB); "
          "falling back to the collapsed path",
          canonical_edram_size() / (1024 * 1024));
      sample_edram_enabled_ = false;
      sample_edram_raster_enabled_ = false;
      render_target_growth_enabled_ = false;
    } else {
      buffer.label = @"xe_canonical_edram";
      canonical_edram_ = (__bridge_retained void*)buffer;
      XELOGI(
          "MetalRenderTargetCache: canonical per-sample EDRAM enabled "
          "({} MB private buffer)",
          canonical_edram_size() / (1024 * 1024));
      if (sample_edram_raster_enabled_) {
        XELOGI(
            "MetalRenderTargetCache: canonical real-MSAA raster authority "
            "enabled (default pipeline; XE_METAL_SAMPLE_EDRAM=0 rolls back)");
      }
    }
  }
  if (sample_edram_enabled_) {
    bool depth_2x_ready = EnsureShadowDepthPipelines(2u) != nullptr;
    bool depth_4x_ready = EnsureShadowDepthPipelines(4u) != nullptr;
    if (depth_2x_ready && depth_4x_ready) {
      XELOGI(
          "MetalRenderTargetCache: canonical per-sample depth/stencil "
          "pipelines ready (2x, 4x)");
    } else {
      XELOGE(
          "MetalRenderTargetCache: canonical per-sample depth/stencil "
          "pipeline initialization failed (2x={}, 4x={})",
          depth_2x_ready, depth_4x_ready);
    }
  }
  return true;
}

void MetalRenderTargetCache::Shutdown() {
  for (auto& pair : resolve_snapshots_) {
    if (pair.second.texture) {
      id<MTLTexture> released =
          (__bridge_transfer id<MTLTexture>)pair.second.texture;
      (void)released;
    }
    if (pair.second.view_2d) {
      id<MTLTexture> released =
          (__bridge_transfer id<MTLTexture>)pair.second.view_2d;
      (void)released;
    }
    if (pair.second.bgra_view) {
      id<MTLTexture> released =
          (__bridge_transfer id<MTLTexture>)pair.second.bgra_view;
      (void)released;
    }
    for (auto& spare : pair.second.spares) {
      if (spare.texture) {
        id<MTLTexture> released =
            (__bridge_transfer id<MTLTexture>)spare.texture;
        (void)released;
      }
      if (spare.view_2d) {
        id<MTLTexture> released =
            (__bridge_transfer id<MTLTexture>)spare.view_2d;
        (void)released;
      }
      if (spare.bgra_view) {
        id<MTLTexture> released =
            (__bridge_transfer id<MTLTexture>)spare.bgra_view;
        (void)released;
      }
    }
  }
  resolve_snapshots_.clear();
  snapshot_key_by_texture_.clear();
  snapshot_strip_heights_.clear();
  snapshot_strip_candidates_.clear();
  auto release_render_pipeline = [](void*& opaque) {
    if (opaque) {
      id<MTLRenderPipelineState> released =
          (__bridge_transfer id<MTLRenderPipelineState>)opaque;
      (void)released;
      opaque = nullptr;
    }
  };
  auto release_compute_pipeline = [](void*& opaque) {
    if (opaque) {
      id<MTLComputePipelineState> released =
          (__bridge_transfer id<MTLComputePipelineState>)opaque;
      (void)released;
      opaque = nullptr;
    }
  };
  auto release_depth_state = [](void*& opaque) {
    if (opaque) {
      id<MTLDepthStencilState> released =
          (__bridge_transfer id<MTLDepthStencilState>)opaque;
      (void)released;
      opaque = nullptr;
    }
  };
  for (auto& pair : shadow_pipelines_) {
    ShadowDepthPipelines& pipelines = pair.second;
    release_compute_pipeline(pipelines.pack_range);
    release_compute_pipeline(pipelines.pack_ms_range_px);
    release_render_pipeline(pipelines.mat_depth_range);
    release_render_pipeline(pipelines.mat_sten_range);
    release_compute_pipeline(pipelines.lane_store);
    release_render_pipeline(pipelines.mat_depth_ms_range);
    release_render_pipeline(pipelines.mat_sten_ms_range);
    release_render_pipeline(pipelines.mat_depth_sten_range);
    release_depth_state(pipelines.depth_state);
    for (void*& bit_state : pipelines.bit_states) {
      release_depth_state(bit_state);
    }
    release_render_pipeline(pipelines.extract_sten);
    release_compute_pipeline(pipelines.pack_ms_range_px_cached);
    for (void*& extract_state : pipelines.extract_states) {
      release_depth_state(extract_state);
    }
  }
  shadow_pipelines_.clear();
  for (auto& pair : msaa_stencil_caches_) {
    if (pair.second.buffer) {
      id<MTLBuffer> released =
          (__bridge_transfer id<MTLBuffer>)pair.second.buffer;
      (void)released;
    }
    if (pair.second.fence) {
      id<MTLFence> released = (__bridge_transfer id<MTLFence>)pair.second.fence;
      (void)released;
    }
  }
  msaa_stencil_caches_.clear();
  if (shadow_depth_library_) {
    id<MTLLibrary> released =
        (__bridge_transfer id<MTLLibrary>)shadow_depth_library_;
    (void)released;
    shadow_depth_library_ = nullptr;
  }
  if (canonical_edram_) {
    id<MTLBuffer> released = (__bridge_transfer id<MTLBuffer>)canonical_edram_;
    (void)released;
    canonical_edram_ = nullptr;
  }
  for (auto& pair : shaped_kernels_) {
    release_compute_pipeline(pair.second);
  }
  shaped_kernels_.clear();
  for (auto& pair : canonical_color_msaa_materialize_pipelines_) {
    id<MTLRenderPipelineState> released =
        (__bridge_transfer id<MTLRenderPipelineState>)pair.second;
    (void)released;
  }
  canonical_color_msaa_materialize_pipelines_.clear();
  for (auto& pair : canonical_resolve_pipelines_) {
    id<MTLRenderPipelineState> released =
        (__bridge_transfer id<MTLRenderPipelineState>)pair.second;
    (void)released;
  }
  canonical_resolve_pipelines_.clear();
  for (auto& pair : attachment_clear_pipelines_) {
    id<MTLRenderPipelineState> released =
        (__bridge_transfer id<MTLRenderPipelineState>)pair.second;
    (void)released;
  }
  attachment_clear_pipelines_.clear();
  for (auto& pair : attachment_depth_clear_pipelines_) {
    id<MTLRenderPipelineState> released =
        (__bridge_transfer id<MTLRenderPipelineState>)pair.second;
    (void)released;
  }
  attachment_depth_clear_pipelines_.clear();
  if (attachment_depth_clear_dss_) {
    id<MTLDepthStencilState> released =
        (__bridge_transfer id<MTLDepthStencilState>)attachment_depth_clear_dss_;
    (void)released;
    attachment_depth_clear_dss_ = nullptr;
  }
  for (auto& pair : vrs_map_cache_) {
    if (pair.second.rate_map) {
      id<MTLRasterizationRateMap> rm =
          (__bridge_transfer id<MTLRasterizationRateMap>)pair.second.rate_map;
      (void)rm;
    }
    if (pair.second.param_buffer) {
      id<MTLBuffer> pb =
          (__bridge_transfer id<MTLBuffer>)pair.second.param_buffer;
      (void)pb;
    }
  }
  vrs_map_cache_.clear();
  for (auto& pair : vrs_expand_scratch_textures_) {
    if (pair.second) {
      id<MTLTexture> t = (__bridge_transfer id<MTLTexture>)pair.second;
      (void)t;
    }
  }
  vrs_expand_scratch_textures_.clear();
  release_compute_pipeline(vrs_resolve_color_cs_pipeline_);
  for (auto& pair : vrs_resolve_color_fs_pipelines_) {
    release_render_pipeline(pair.second);
  }
  vrs_resolve_color_fs_pipelines_.clear();
  for (auto& pair : vrs_resolve_depth_fs_pipelines_) {
    release_render_pipeline(pair.second);
  }
  vrs_resolve_depth_fs_pipelines_.clear();
  release_compute_pipeline(vrs_expand_color_cs_pipeline_);
  release_render_pipeline(vrs_expand_depth_fs_pipeline_);
  release_render_pipeline(vrs_expand_stencil_fs_pipeline_);
  if (vrs_expand_depth_dss_) {
    id<MTLDepthStencilState> dss =
        (__bridge_transfer id<MTLDepthStencilState>)vrs_expand_depth_dss_;
    (void)dss;
    vrs_expand_depth_dss_ = nullptr;
  }
  if (vrs_library_) {
    id<MTLLibrary> lib = (__bridge_transfer id<MTLLibrary>)vrs_library_;
    (void)lib;
    vrs_library_ = nullptr;
  }
  EndDirectColorResolve();
  EndDirectDepthResolve();
  release_compute_pipeline(attachment_clear_cs_pipeline_);
  release_compute_pipeline(canonical_depth_raw_resolve_pipeline_);
  release_compute_pipeline(canonical_color_snapshot_cs_pipeline_);
  release_compute_pipeline(canonical_depth_snapshot_cs_pipeline_);
  release_compute_pipeline(canonical_depth_raw_rgba8_cs_pipeline_);
  release_compute_pipeline(canonical_color_packed_resolve_pipeline_);
  release_compute_pipeline(canonical_depth_raw_fwd_pipeline_);
  release_compute_pipeline(canonical_color_packed_fwd_pipeline_);
  release_compute_pipeline(canonical_color_fused_pipeline_);
  release_compute_pipeline(canonical_dxt3a_1111_pipeline_);
  release_compute_pipeline(canonical_color_fused_fwd_pipeline_);
  release_compute_pipeline(canonical_depth_fused_pipeline_);
  release_compute_pipeline(canonical_depth_fused_fwd_pipeline_);
  for (uint32_t i = 0; i < 8u; ++i) {
    release_compute_pipeline(direct_color_cs_pipelines_[i]);
    release_compute_pipeline(direct_color_packed_pipelines_[i]);
    release_compute_pipeline(direct_color_packed_fwd_pipelines_[i]);
    release_compute_pipeline(direct_color_fused_pipelines_[i]);
    release_compute_pipeline(direct_color_fused_fwd_pipelines_[i]);
  }
  for (auto& pair : direct_color_fs_pipelines_) {
    release_render_pipeline(pair.second);
  }
  direct_color_fs_pipelines_.clear();
  for (auto& pair : direct_depth_fs_pipelines_) {
    release_render_pipeline(pair.second);
  }
  direct_depth_fs_pipelines_.clear();
  for (uint32_t i = 0; i < 2u; ++i) {
    release_compute_pipeline(direct_depth_cs_pipelines_[i]);
    release_compute_pipeline(direct_depth_raw_rgba8_cs_pipelines_[i]);
    release_compute_pipeline(direct_depth_raw_pipelines_[i]);
    release_compute_pipeline(direct_depth_raw_fwd_pipelines_[i]);
    release_compute_pipeline(direct_depth_fused_pipelines_[i]);
    release_compute_pipeline(direct_depth_fused_fwd_pipelines_[i]);
  }
  release_compute_pipeline(canonical_resolve_clear_pipeline_);
  release_compute_pipeline(canonical_clear_tiles_pipeline_);
  for (auto& pair : inpass_mat_pipelines_) {
    release_render_pipeline(pair.second);
  }
  inpass_mat_pipelines_.clear();
  for (auto& pair : direct_raw_color_pipelines_) {
    release_render_pipeline(pair.second);
  }
  direct_raw_color_pipelines_.clear();
  release_depth_state(inpass_color_no_depth_state_);
  release_depth_state(inpass_depth_write_state_);
  release_depth_state(inpass_stencil_clear_state_);
  release_render_pipeline(clear_color_pipeline_);
  release_render_pipeline(clear_gamma_color_pipeline_);
  release_render_pipeline(clear_depth_pipeline_);
  release_depth_state(clear_depth_state_);
  if (canonical_materialize_library_) {
    id<MTLLibrary> released =
        (__bridge_transfer id<MTLLibrary>)canonical_materialize_library_;
    (void)released;
    canonical_materialize_library_ = nullptr;
  }
  presentable_color_target_ = nullptr;
  presentable_color_rt_ = nullptr;
  // Destroys all MetalRenderTargets (retiring their textures to the deferred
  // list), then the common ownership state; drain LAST so those retirements
  // are actually freed.
  DestroyAllRenderTargets(true);
  ShutdownCommon();
  DrainDeferredReleases(UINT64_MAX);
}

void MetalRenderTargetCache::ClearTextureAtCreation(void* texture,
                                                    bool is_depth) {
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)
      command_processor_.PrepareTransferCommandBuffer(uint32_t(MetalTransferSite::kClearAtCreation));
  if (!cb || !texture) {
    return;
  }
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  if (is_depth) {
    pass.depthAttachment.texture = (__bridge id<MTLTexture>)texture;
    pass.depthAttachment.loadAction = MTLLoadActionClear;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.depthAttachment.clearDepth = 0.0;  // Reverse-z far (JC2 convention).
    pass.stencilAttachment.texture = (__bridge id<MTLTexture>)texture;
    pass.stencilAttachment.loadAction = MTLLoadActionClear;
    pass.stencilAttachment.storeAction = MTLStoreActionStore;
    pass.stencilAttachment.clearStencil = 0;
  } else {
    pass.colorAttachments[0].texture = (__bridge id<MTLTexture>)texture;
    pass.colorAttachments[0].slice = 0;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
  }
  id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  enc.label = @"rtcache:clear-at-creation";
  [enc endEncoding];
}

RenderTargetCache::RenderTarget* MetalRenderTargetCache::CreateRenderTarget(
    RenderTargetKey key) {
  ++render_target_epoch_;
  MTLPixelFormat pixel_format =
      key.is_depth ? (MTLPixelFormat)kDepthFormat
                   : ColorResourceFormatToMetal(key.GetColorFormat());
  if (sample_edram_enabled_ && !key.is_depth &&
      key.GetColorFormat() == xenos::ColorRenderTargetFormat::k_16_16) {
    // RG16Snorm collapses the guest's fixed -32..32 domain to -1..1 and cannot
    // distinguish every raw signed-16 code. RG32Float holds the decoded values
    // losslessly for the canonical path; the generic pack kernel reconstructs
    // both original signed words exactly.
    pixel_format = MTLPixelFormatRG32Float;
  }
  if (sample_edram_enabled_ && !key.is_depth &&
      key.GetColorFormat() ==
          xenos::ColorRenderTargetFormat::k_16_16_16_16) {
    // The four-component fixed format has the same -32..32 guest domain. A
    // normalized 16-bit host target would clamp it to -1..1 before canonical
    // packing, so retain the decoded values in a float32 working view.
    pixel_format = MTLPixelFormatRGBA32Float;
  }
  // Mainline sizing: pitch_tiles_at_32bpp is SAMPLE-space (a 4x key's pitch is
  // doubled), GetWidth()/GetRenderTargetHeight() convert to msaa-aware PIXEL
  // dimensions. Textures are still single-sample (no host MSAA) — MSAA'd guest
  // surfaces just render aliased at their pixel size; all tile math converts
  // sample coordinates to pixels with the key's shifts. Host textures are the
  // guest size times the draw resolution scale.
  uint32_t width = key.GetWidth() * draw_resolution_scale_x();
  uint32_t height = GetFullRenderTargetTextureHeight(key);
  if (!width || !height) {
    return nullptr;
  }
  if (render_target_growth_enabled_) {
    // One tile row, or what the key had grown to; the first Update binding
    // the target sizes it to the rows in use.
    uint32_t initial_height =
        (xenos::kEdramTileHeightSamples >>
         uint32_t(key.msaa_samples >= xenos::MsaaSamples::k2X)) *
        draw_resolution_scale_y();
    auto grown_it = render_target_grown_heights_.find(key.key);
    if (grown_it != render_target_grown_heights_.end()) {
      initial_height = std::max(initial_height, grown_it->second);
    }
    height = std::min(height, initial_height);
  }
  id<MTLTexture> texture =
      (__bridge_transfer id<MTLTexture>)NewRenderTargetTexture(
          key, uint64_t(pixel_format), height);
  if (!texture) {
    XELOGE("MetalRenderTargetCache: failed to create RT {}",
           key.GetDebugName());
    return nullptr;
  }
  XELOGI("MetalRenderTargetCache: new RT {} ({}x{} mtl={})", key.GetDebugName(),
         width, height, uint32_t(pixel_format));
  ClearTextureAtCreation((__bridge void*)texture, key.is_depth != 0);
  auto* rt = new MetalRenderTarget(key, *this, (__bridge_retained void*)texture,
                                   uint64_t(pixel_format), height);
  return rt;
}

uint32_t MetalRenderTargetCache::GetFullRenderTargetTextureHeight(
    RenderTargetKey key) const {
  return GetRenderTargetHeight(key.pitch_tiles_at_32bpp, key.msaa_samples) *
         draw_resolution_scale_y();
}

namespace {
// metal_rt_compressible (default on; XE_METAL_RT_COMPRESSIBLE=0/1 overrides):
// single-sample colour render targets of formats with no raw uint view are
// created without ShaderWrite, which keeps Apple GPUs' lossless framebuffer
// compression. Their compute writers then take render-pass paths: the
// canonical materialize (EncodeCanonicalColorFragmentMaterialize) and the
// attachment clear (which already checks the usage). Read per creation, not
// cached, so a title's game config (loaded at launch, before its first render
// target) applies; every later path checks the texture's own usage, so the
// choice only has to hold per texture.
bool RenderTargetCompressible(bool is_depth, bool single_sample,
                              xenos::ColorRenderTargetFormat color_format,
                              bool sample_edram_enabled) {
  const bool enabled = MetalSwitchEnabled(
      cvars::metal_rt_compressible, std::getenv("XE_METAL_RT_COMPRESSIBLE"));
  return enabled && sample_edram_enabled && !is_depth && single_sample;
}
}  // namespace

void* MetalRenderTargetCache::NewRenderTargetTexture(RenderTargetKey key,
                                                     uint64_t pixel_format,
                                                     uint32_t height) {
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  MTLTextureDescriptor* desc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:(MTLPixelFormat)pixel_format
                                   width:key.GetWidth() *
                                         draw_resolution_scale_x()
                                  height:height
                               mipmapped:NO];
  // Sampled by the depth-convert / snapshot-blit paths and by transfers.
  // Canonical color materialization also writes single-sample color targets
  // from compute, so their declared usage must include ShaderWrite.
  desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  if (!key.is_depth &&
      !RenderTargetCompressible(
          key.is_depth != 0,
          key.msaa_samples == xenos::MsaaSamples::k1X ||
              IsHostMsaaDemoted(key.msaa_samples),
          key.GetColorFormat(), sample_edram_enabled_)) {
    desc.usage |= MTLTextureUsageShaderWrite;
  }
  if (key.is_depth ||
      (sample_edram_enabled_ &&
       IsCanonicalColorRawViewFormat(key.GetColorFormat()))) {
    // Canonical and legacy depth/stencil transfer paths create an
    // X32_Stencil8 view even under the exact collapsed rollback. Raw color
    // pack paths reinterpret through their canonical uint view.
    desc.usage |= MTLTextureUsagePixelFormatView;
  }
  desc.storageMode = MTLStorageModePrivate;
  id<MTLTexture> texture = nil;
  // Allocate compressible single-sample color RTs from the shared texture heap
  // when available so zero-copy RT-to-snapshot swaps stay heap-coalesced in
  // MTLResidencySet with zero residency churn.
  if (snapshot_texture_allocator_ && !key.is_depth &&
      (desc.usage == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead))) {
    texture = (__bridge_transfer id<MTLTexture>)snapshot_texture_allocator_(
        (__bridge void*)desc);
  }
  if (!texture) {
    texture = [device newTextureWithDescriptor:desc];
  }
  return (__bridge_retained void*)texture;
}

void* MetalRenderTargetCache::NewMsaaCompanionTexture(RenderTargetKey key,
                                                      uint64_t pixel_format,
                                                      uint32_t sample_count,
                                                      uint32_t height) {
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  MTLTextureDescriptor* descriptor = [[MTLTextureDescriptor alloc] init];
  descriptor.textureType = MTLTextureType2DMultisample;
  descriptor.pixelFormat = (MTLPixelFormat)pixel_format;
  descriptor.width = key.GetWidth() * draw_resolution_scale_x();
  descriptor.height = height;
  descriptor.sampleCount = sample_count;
  descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  if (key.is_depth || IsCanonicalColorRawViewFormat(key.GetColorFormat())) {
    // Depth MSAA pack reads stencil through an X32_Stencil8 view; raw color
    // MSAA pack uses the corresponding canonical uint view.
    descriptor.usage |= MTLTextureUsagePixelFormatView;
  }
  descriptor.storageMode = MTLStorageModePrivate;
  id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
  if (texture) {
    texture.label = [NSString
        stringWithFormat:@"xe_rt_msaa_%ux_%u", sample_count, height];
  }
  return (__bridge_retained void*)texture;
}

bool MetalRenderTargetCache::GrowRenderTarget(MetalRenderTarget* target,
                                              uint32_t height) {
  const RenderTargetKey key = target->key();
  const uint32_t old_height = target->texture_height();
  if (height <= old_height) {
    return true;
  }
  id<MTLTexture> old_texture = (__bridge id<MTLTexture>)target->texture();
  id<MTLTexture> old_msaa_texture =
      (__bridge id<MTLTexture>)target->msaa_texture();
  id<MTLTexture> texture =
      (__bridge_transfer id<MTLTexture>)NewRenderTargetTexture(
          key, target->pixel_format(), height);
  id<MTLTexture> msaa_texture = nil;
  if (texture && old_msaa_texture) {
    msaa_texture = (__bridge_transfer id<MTLTexture>)NewMsaaCompanionTexture(
        key, target->pixel_format(), target->sample_count(), height);
  }
  if (!texture || (old_msaa_texture && !msaa_texture)) {
    XELOGE("MetalRenderTargetCache: failed to grow RT {} to {} rows",
           key.GetDebugName(), height);
    return false;
  }
  // Ends a render encoder the old textures may be attached to; the old rows
  // are then final in command buffer order.
  ClearTextureAtCreation((__bridge void*)texture, key.is_depth != 0);
  if (msaa_texture) {
    ClearTextureAtCreation((__bridge void*)msaa_texture, key.is_depth != 0);
  }
  id<MTLCommandBuffer> command_buffer = (__bridge id<MTLCommandBuffer>)
      command_processor_.PrepareTransferCommandBuffer(
          uint32_t(MetalTransferSite::kRenderTargetGrowth));
  if (!command_buffer) {
    XELOGE("MetalRenderTargetCache: no command buffer to grow RT {}",
           key.GetDebugName());
    return false;
  }
  // Raw copies: every row the old textures hold, bit for bit (depth and
  // stencil planes, each sample of a multisample texture).
  id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
  blit.label = @"rtcache:grow";
  MTLSize copy_size = MTLSizeMake(old_texture.width, old_height, 1);
  [blit copyFromTexture:old_texture
            sourceSlice:0
            sourceLevel:0
           sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:copy_size
              toTexture:texture
       destinationSlice:0
       destinationLevel:0
      destinationOrigin:MTLOriginMake(0, 0, 0)];
  if (msaa_texture) {
    [blit copyFromTexture:old_msaa_texture
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:copy_size
                toTexture:msaa_texture
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
  }
  [blit endEncoding];

  uint64_t submission = MetalCommandProcessor::S7TagsOff()
                            ? 0
                            : command_processor_.CurrentEncodingSubmission();
  void* retired = target->ReplaceTexture((__bridge_retained void*)texture,
                                         height);
  if (presentable_color_target_ == retired) {
    presentable_color_target_ = target->texture();
  }
  deferred_texture_releases_.emplace_back(submission, retired);
  if (msaa_texture) {
    void* retired_msaa = target->ReplaceMsaaTexture(
        (__bridge_retained void*)msaa_texture, target->sample_count(), height);
    // Extracted stencil is cached by texture pointer: the old pointer may be
    // reused and the new one may have been.
    for (void* replaced : {retired_msaa, target->msaa_texture()}) {
      auto it = msaa_stencil_caches_.find(replaced);
      if (it != msaa_stencil_caches_.end()) {
        it->second.valid = false;
        it->second.why = kMsaaStencilReplace;
      }
    }
    deferred_texture_releases_.emplace_back(submission, retired_msaa);
  }
  // Texture pointers changed under the same RenderTarget addresses.
  ++render_target_epoch_;
  render_target_grown_heights_[key.key] = height;
  XELOGI("MetalRenderTargetCache: RT {} height {} -> {} (full {})",
         key.GetDebugName(), old_height, height,
         GetFullRenderTargetTextureHeight(key));
  return true;
}

bool MetalRenderTargetCache::EnsureCurrentRenderTargetHeights() {
  if (!render_target_growth_enabled_) {
    return true;
  }
  RenderTarget* const* used = last_update_used_render_targets();
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  const uint32_t* lengths = last_update_used_render_target_lengths_tiles();
  const uint32_t* starts = last_update_used_render_target_starts_tiles();
  // Rows of the ranges this draw uses. Every range operation on a target
  // (materialize, pack, transfer, the draw itself) stays inside a range the
  // target was bound with, so these are the rows that can ever hold content.
  uint32_t required_height = 0;
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    RenderTarget* target = used[slot];
    if (!target || !lengths[slot]) {
      continue;
    }
    const RenderTargetKey key = target->key();
    required_height = std::max(
        required_height,
        ComputeCanonicalRangeTextureHeight(
            key.base_tiles, key.GetPitchTiles(),
            uint32_t(key.msaa_samples >= xenos::MsaaSamples::k2X),
            key.base_tiles + starts[slot] + lengths[slot],
            GetFullRenderTargetTextureHeight(key),
            draw_resolution_scale_y()));
  }
  // The pass's attachments, each at least that tall (the render area is the
  // smallest of them): the accumulated targets, and the used ones in case a
  // slot's binding is not accumulated.
  for (RenderTarget* const* set : {accumulated, used}) {
    for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
      auto* target = static_cast<MetalRenderTarget*>(set[slot]);
      if (!target || target->texture_height() >= required_height) {
        continue;
      }
      const RenderTargetKey key = target->key();
      const uint32_t tile_row_height =
          (xenos::kEdramTileHeightSamples >>
           uint32_t(key.msaa_samples >= xenos::MsaaSamples::k2X)) *
          draw_resolution_scale_y();
      uint32_t height = required_height;
      if (target->texture_height() > tile_row_height) {
        // A target already sized by use is outgrown: leave a quarter of
        // headroom so a range creeping down a row of tiles at a time does not
        // copy the target for each.
        height += height / 4;
      }
      height =
          (height + tile_row_height - 1) / tile_row_height * tile_row_height;
      height = std::min(height, GetFullRenderTargetTextureHeight(key));
      if (!GrowRenderTarget(target, height)) {
        return false;
      }
    }
  }
  return true;
}

bool MetalRenderTargetCache::IsHostMsaaDemoted(
    xenos::MsaaSamples samples) const {
  if (samples == xenos::MsaaSamples::k1X) {
    return false;
  }
  const uint32_t max_scale =
      std::max(draw_resolution_scale_x(), draw_resolution_scale_y());
  return max_scale >= 2u;
}

bool MetalRenderTargetCache::EnsureCurrentMsaaCompanions(
    bool depth_always_writes, uint32_t normalized_color_mask) {
  if (!sample_edram_raster_enabled_) {
    return true;
  }

  RenderTarget* const* used = last_update_used_render_targets();
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  const uint32_t* lengths = last_update_used_render_target_lengths_tiles();
  const uint32_t* starts = last_update_used_render_target_starts_tiles();
  constexpr size_t kSlots = xenos::kMaxColorRenderTargets + 1;
  MsaaCompanionMemo& memo = msaa_companion_memo_;
  const uint64_t auth_version = canonical_authority_.version();
  if (memo.valid && memo.epoch == render_target_epoch_ &&
      memo.authority_version == auth_version &&
      !std::memcmp(memo.used, used, sizeof(memo.used)) &&
      !std::memcmp(memo.accumulated, accumulated, sizeof(memo.accumulated)) &&
      !std::memcmp(memo.lengths, lengths, sizeof(memo.lengths))) {
    return true;
  }
  auto remember_satisfied = [&]() {
    memo.valid = true;
    memo.epoch = render_target_epoch_;
    memo.authority_version = auth_version;
    std::memcpy(memo.used, used, kSlots * sizeof(RenderTarget*));
    std::memcpy(memo.accumulated, accumulated, kSlots * sizeof(RenderTarget*));
    std::memcpy(memo.lengths, lengths, kSlots * sizeof(uint32_t));
  };
  uint32_t requested_height = 0;
  uint32_t full_height = 0;
  uint32_t sample_count = 0;

  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    auto* target = static_cast<MetalRenderTarget*>(used[slot]);
    if (!target || !lengths[slot] ||
        target->key().msaa_samples == xenos::MsaaSamples::k1X) {
      continue;
    }
    const RenderTargetKey& key = target->key();
    if (!target->msaa_texture() && IsHostMsaaDemoted(key.msaa_samples)) {
      // Never demote a surface that would merge the live pixels of its tiles
      // (MetalDemotionMergesLivePixels). Skipping cleared tiles and unrelated
      // color-target reuse keeps main 2x scene targets demoted.
      bool aliases_lower_msaa = false;
      const uint32_t color_mask =
          slot ? (normalized_color_mask >> (4 * (slot - 1))) & 0xFu : 0u;
      const bool keeps_channels =
          !key.is_depth && color_mask &&
          color_mask != (1u << xenos::GetColorRenderTargetFormatComponentCount(
                             key.GetColorFormat())) -
                            1u;
      if ((key.is_depth ? !depth_always_writes : keeps_channels) &&
          !((draw_overwrite_slots_ >> slot) & 1u)) {
        const uint32_t start_tiles = key.base_tiles + starts[slot];
        const uint32_t end_tiles =
            start_tiles + std::min<uint32_t>(lengths[slot], xenos::kEdramTileCount);
        uint64_t last_checked_att = 0;
        for (uint32_t t = start_tiles; t < end_tiles; ++t) {
          const uint32_t phys = t & (xenos::kEdramTileCount - 1u);
          if (tile_clear_[phys].uniform || tile_uniform_clear_[phys]) {
            continue;
          }
          const auto& st = canonical_authority_.tile(phys);
          const uint64_t owner_att = st.any_newest_attachment();
          if (!owner_att || owner_att == last_checked_att) {
            continue;
          }
          last_checked_att = owner_att;
          if (const RenderTarget* owner = FindCanonicalAttachment(owner_att)) {
            if (metal::MetalDemotionMergesLivePixels(
                    key.msaa_samples, key.is_depth, keeps_channels,
                    owner->key().msaa_samples, owner->key().is_depth)) {
              aliases_lower_msaa = true;
              break;
            }
          }
        }
      }
      if (!aliases_lower_msaa) {
        continue;
      }
    }
    uint32_t target_sample_count = uint32_t(1) << uint32_t(key.msaa_samples);
    if (sample_count && sample_count != target_sample_count) {
      XELOGE("MetalRenderTargetCache: mixed MSAA sample counts in one pass");
      return false;
    }
    sample_count = target_sample_count;
    // Host rows: the guest rows times the vertical draw resolution scale.
    full_height = GetRenderTargetHeight(key.pitch_tiles_at_32bpp,
                                        key.msaa_samples) *
                  draw_resolution_scale_y();
    uint32_t x_shift, y_shift;
    GetMsaaShifts(uint32_t(key.msaa_samples), x_shift, y_shift);
    (void)x_shift;
    requested_height = std::max(
        requested_height,
        ComputeCanonicalRangeTextureHeight(
            key.base_tiles, key.GetPitchTiles(), y_shift,
            key.base_tiles + starts[slot] + lengths[slot], full_height,
            draw_resolution_scale_y()));
  }
  if (!sample_count || !requested_height || !full_height) {
    remember_satisfied();
    return true;
  }

  // At most one target per slot (colour + depth); a fixed array keeps this
  // per-draw check off the heap.
  MetalRenderTarget* target_storage[xenos::kMaxColorRenderTargets + 1];
  uint32_t target_count = 0;
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    auto* target = static_cast<MetalRenderTarget*>(accumulated[slot]);
    if (!target) {
      continue;
    }
    uint32_t target_sample_count =
        uint32_t(1) << uint32_t(target->key().msaa_samples);
    if (target_sample_count != sample_count) {
      XELOGE("MetalRenderTargetCache: incompatible accumulated MSAA target");
      return false;
    }
    target_storage[target_count++] = target;
  }
  const std::span<MetalRenderTarget* const> targets(target_storage,
                                                    target_count);
  // A companion resolves into its target's texture and holds the same rows
  // (all of the guest surface's, unless targets grow with use).
  bool allocation_needed = false;
  for (MetalRenderTarget* target : targets) {
    if (!target->msaa_texture() ||
        target->msaa_texture_height() < target->texture_height()) {
      allocation_needed = true;
      break;
    }
  }
  if (!allocation_needed) {
    remember_satisfied();
    return true;
  }

  // Any attachment content that will be replaced must first be made canonical.
  // PrepareTransferCommandBuffer also closes a render encoder that may still
  // reference an old view; deferred release then keeps it alive through the
  // current submission.
  if (!PrepareCanonicalEdramForReadback() ||
      !command_processor_.PrepareTransferCommandBuffer(uint32_t(MetalTransferSite::kMsaaCompanions))) {
    return false;
  }

  struct PendingCompanion {
    MetalRenderTarget* target;
    void* texture;
  };
  std::vector<PendingCompanion> pending;
  for (MetalRenderTarget* target : targets) {
    const uint32_t allocation_height = target->texture_height();
    if (target->msaa_texture() &&
        target->msaa_texture_height() >= allocation_height) {
      continue;
    }
    const RenderTargetKey& key = target->key();
    id<MTLTexture> texture =
        (__bridge_transfer id<MTLTexture>)NewMsaaCompanionTexture(
            key, target->pixel_format(), sample_count, allocation_height);
    if (!texture) {
      XELOGW(
          "MetalRenderTargetCache: {}x MSAA companion alloc failed for {} "
          "({}x{})",
          sample_count, key.GetDebugName(),
          key.GetWidth() * draw_resolution_scale_x(), allocation_height);
      uint64_t submission =
          MetalCommandProcessor::S7TagsOff()
              ? 0
              : command_processor_.CurrentEncodingSubmission();
      for (const PendingCompanion& entry : pending) {
        deferred_texture_releases_.emplace_back(submission, entry.texture);
      }
      return false;
    }
    ClearTextureAtCreation((__bridge void*)texture, key.is_depth != 0);
    pending.push_back({target, (__bridge_retained void*)texture});
  }

  uint64_t submission =
      MetalCommandProcessor::S7TagsOff()
          ? 0
          : command_processor_.CurrentEncodingSubmission();
  for (const PendingCompanion& entry : pending) {
    MetalRenderTarget* target = entry.target;
    uint32_t old_height = target->msaa_texture_height();
    const uint32_t allocation_height = target->texture_height();
    void* old_texture = target->ReplaceMsaaTexture(
        entry.texture, sample_count, allocation_height);
    for (void* replaced : {old_texture, entry.texture}) {
      auto it = msaa_stencil_caches_.find(replaced);
      if (it != msaa_stencil_caches_.end()) {
        it->second.valid = false;
        it->second.why = kMsaaStencilReplace;
      }
    }
    if (old_texture) {
      deferred_texture_releases_.emplace_back(submission, old_texture);
    }
    canonical_authority_.InvalidateAttachment(
        GetCanonicalAttachmentId(target));
    XELOGI(
        "MetalRenderTargetCache: RT {} {}x MSAA companion height {} -> {} "
        "(full {})",
        target->key().GetDebugName(), sample_count, old_height,
        allocation_height, GetFullRenderTargetTextureHeight(target->key()));
  }
  return true;
}

bool MetalRenderTargetCache::Update(bool is_rasterization_done,
                                    reg::RB_DEPTHCONTROL normalized_depth_control,
                                    uint32_t normalized_color_mask,
                                    const Shader& vertex_shader,
                                    int32_t window_offset_tiles) {
  const RegisterFile& regs = register_file();
  const uint32_t pa_cl_clip_cntl = regs[XE_GPU_REG_PA_CL_CLIP_CNTL];
  const bool clip_disabled =
      regs.Get<reg::PA_CL_CLIP_CNTL>().clip_disable != 0;
  const uint32_t rb_surface_info = regs[XE_GPU_REG_RB_SURFACE_INFO];
  const uint32_t rb_depth_info = regs[XE_GPU_REG_RB_DEPTH_INFO];
  const uint32_t rb_color_0 = regs[reg::RB_COLOR_INFO::rt_register_indices[0]];
  const uint32_t rb_color_1 = regs[reg::RB_COLOR_INFO::rt_register_indices[1]];
  const uint32_t rb_color_2 = regs[reg::RB_COLOR_INFO::rt_register_indices[2]];
  const uint32_t rb_color_3 = regs[reg::RB_COLOR_INFO::rt_register_indices[3]];
  const uint32_t pa_sc_window_offset = regs[XE_GPU_REG_PA_SC_WINDOW_OFFSET];
  const uint32_t pa_sc_win_tl = regs[XE_GPU_REG_PA_SC_WINDOW_SCISSOR_TL];
  const uint32_t pa_sc_win_br = regs[XE_GPU_REG_PA_SC_WINDOW_SCISSOR_BR];
  const uint32_t pa_sc_scr_tl = regs[XE_GPU_REG_PA_SC_SCREEN_SCISSOR_TL];
  const uint32_t pa_sc_scr_br = regs[XE_GPU_REG_PA_SC_SCREEN_SCISSOR_BR];
  const uint32_t pa_cl_vte_cntl = regs[XE_GPU_REG_PA_CL_VTE_CNTL];
  const uint32_t pa_su_sc_mode_cntl = regs[XE_GPU_REG_PA_SU_SC_MODE_CNTL];
  const uint32_t pa_su_vtx_cntl = regs[XE_GPU_REG_PA_SU_VTX_CNTL];
  const uint32_t pa_cl_vport_yoffset = regs[XE_GPU_REG_PA_CL_VPORT_YOFFSET];
  const uint32_t pa_cl_vport_yscale = regs[XE_GPU_REG_PA_CL_VPORT_YSCALE];
  if (update_memo_.valid && !clip_disabled &&
      !aliased_depth_merge_.pending &&
      update_memo_.state_generation == state_generation() &&
      update_memo_.is_rasterization_done == is_rasterization_done &&
      update_memo_.normalized_depth_control == normalized_depth_control.value &&
      update_memo_.normalized_color_mask == normalized_color_mask &&
      update_memo_.window_offset_tiles == window_offset_tiles &&
      update_memo_.draw_extent_y_scale == draw_extent_y_scale() &&
      update_memo_.rb_surface_info == rb_surface_info &&
      update_memo_.rb_depth_info == rb_depth_info &&
      update_memo_.rb_color_info[0] == rb_color_0 &&
      update_memo_.rb_color_info[1] == rb_color_1 &&
      update_memo_.rb_color_info[2] == rb_color_2 &&
      update_memo_.rb_color_info[3] == rb_color_3 &&
      update_memo_.pa_sc_window_offset == pa_sc_window_offset &&
      update_memo_.pa_sc_window_scissor_tl == pa_sc_win_tl &&
      update_memo_.pa_sc_window_scissor_br == pa_sc_win_br &&
      update_memo_.pa_sc_screen_scissor_tl == pa_sc_scr_tl &&
      update_memo_.pa_sc_screen_scissor_br == pa_sc_scr_br &&
      update_memo_.pa_cl_clip_cntl == pa_cl_clip_cntl &&
      update_memo_.pa_cl_vte_cntl == pa_cl_vte_cntl &&
      update_memo_.pa_su_sc_mode_cntl == pa_su_sc_mode_cntl &&
      update_memo_.pa_su_vtx_cntl == pa_su_vtx_cntl &&
      update_memo_.pa_cl_vport_yoffset == pa_cl_vport_yoffset &&
      update_memo_.pa_cl_vport_yscale == pa_cl_vport_yscale) {
    RenderTarget* const* accumulated = last_update_accumulated_render_targets();
    if (!msaa_stencil_caches_.empty() && accumulated[0]) {
      auto* depth = static_cast<MetalRenderTarget*>(accumulated[0]);
      InvalidateMsaaStencilCache(depth->msaa_texture(), kMsaaStencilDraw);
    }
    return true;
  }
  update_memo_.valid = false;
  ++rt_update_generation_;
  if (!RenderTargetCache::Update(is_rasterization_done,
                                 normalized_depth_control,
                                 normalized_color_mask, vertex_shader,
                                 window_offset_tiles)) {
    return false;
  }
  const RegisterFile& regs_msaa = register_file();
  auto stencil_replaces_all = [](xenos::CompareFunction func,
                                 xenos::StencilOp op,
                                 reg::RB_STENCILREFMASK mask) {
    return func == xenos::CompareFunction::kAlways &&
           op == xenos::StencilOp::kReplace && mask.stencilwritemask == 0xFF;
  };
  const bool depth_always_writes =
      normalized_depth_control.z_enable &&
      normalized_depth_control.z_write_enable &&
      normalized_depth_control.zfunc == xenos::CompareFunction::kAlways;
  const bool stencil_always_replaces =
      normalized_depth_control.stencil_enable &&
      stencil_replaces_all(normalized_depth_control.stencilfunc,
                           normalized_depth_control.stencilzpass,
                           regs_msaa.Get<reg::RB_STENCILREFMASK>()) &&
      (!normalized_depth_control.backface_enable ||
       stencil_replaces_all(
           normalized_depth_control.stencilfunc_bf,
           normalized_depth_control.stencilzpass_bf,
           regs_msaa.Get<reg::RB_STENCILREFMASK>(
               XE_GPU_REG_RB_STENCILREFMASK_BF)));
  // A draw that neither tests depth nor reads existing stencil (e.g. a
  // stencil-only clear with z_enable=0, or depth/stencil both disabled) never
  // observes lower-MSAA depth values from prior EDRAM owners.
  const bool depth_no_read =
      depth_always_writes ||
      (!normalized_depth_control.z_enable &&
       (!normalized_depth_control.stencil_enable || stencil_always_replaces));
  if (!EnsureCurrentRenderTargetHeights() ||
      !EnsureCurrentMsaaCompanions(depth_no_read, normalized_color_mask)) {
    return false;
  }
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  {
    // Aliased depth writes: the color owner needs the depth target's bits
    // before anything other than another draw of the same pair touches it
    // (this draw's transfers may read it).
    const uint32_t alias_bits = last_update_aliased_depth_write_color_bits();
    RenderTarget* const* used = last_update_used_render_targets();
    uint32_t alias_slot = 0;
    RenderTarget* alias_color = nullptr;
    if (alias_bits && used[0] &&
        xe::bit_scan_forward(alias_bits, &alias_slot) && used[alias_slot]) {
      alias_color = used[alias_slot];
    }
    if (aliased_depth_merge_.pending &&
        (!alias_color || alias_color->key() != aliased_depth_merge_.color ||
         used[0]->key() != aliased_depth_merge_.depth)) {
      FlushAliasedDepthMerge();
    }
    if (alias_color) {
      const uint32_t* lengths = last_update_used_render_target_lengths_tiles();
      const uint32_t* starts = last_update_used_render_target_starts_tiles();
      uint32_t start_tiles = alias_color->key().base_tiles + starts[alias_slot];
      uint32_t end_tiles = std::min(start_tiles + lengths[alias_slot],
                                    uint32_t(xenos::kEdramTileCount));
      if (aliased_depth_merge_.pending) {
        aliased_depth_merge_.start_tiles =
            std::min(aliased_depth_merge_.start_tiles, start_tiles);
        aliased_depth_merge_.end_tiles =
            std::max(aliased_depth_merge_.end_tiles, end_tiles);
      } else if (end_tiles > start_tiles) {
        aliased_depth_sync_.valid = true;
        aliased_depth_sync_.start_tiles = start_tiles;
        aliased_depth_sync_.end_tiles = end_tiles;
        aliased_depth_merge_.pending = true;
        aliased_depth_merge_.color = alias_color->key();
        aliased_depth_merge_.depth = used[0]->key();
        aliased_depth_merge_.start_tiles = start_tiles;
        aliased_depth_merge_.end_tiles = end_tiles;
      }
    }
  }
  PerformTransfers(accumulated, last_update_transfers());
  if (!msaa_stencil_caches_.empty() && accumulated[0]) {
    // The draw may write the target's stencil (or open its pass with a
    // clear), so its cached stencil is stale -- after the transfers, which
    // may have packed this target and rebuilt the cache. (Invalidating only
    // after stencil-writing draws saves ~nothing: Gears 3, RDR and Judgment
    // rebuild after those.)
    auto* depth = static_cast<MetalRenderTarget*>(accumulated[0]);
    InvalidateMsaaStencilCache(depth->msaa_texture(), kMsaaStencilDraw);
  }
  // Track the presentable (BGRA8) color target for the pre-resolve fallback.
  for (uint32_t i = 1; i <= xenos::kMaxColorRenderTargets; ++i) {
    auto* rt = static_cast<MetalRenderTarget*>(accumulated[i]);
    if (rt && rt->pixel_format() == kColorFormat) {
      presentable_color_target_ = rt->texture();
      presentable_color_rt_ = rt;
      break;
    }
  }
  if (!clip_disabled && !aliased_depth_merge_.pending) {
    bool any_transfer = false;
    const auto* transfers = last_update_transfers();
    for (uint32_t i = 0; i <= xenos::kMaxColorRenderTargets; ++i) {
      if (!transfers[i].empty()) {
        any_transfer = true;
        break;
      }
    }
    if (!any_transfer) {
      update_memo_.valid = true;
      update_memo_.state_generation = state_generation();
      update_memo_.is_rasterization_done = is_rasterization_done;
      update_memo_.normalized_depth_control = normalized_depth_control.value;
      update_memo_.normalized_color_mask = normalized_color_mask;
      update_memo_.window_offset_tiles = window_offset_tiles;
      update_memo_.draw_extent_y_scale = draw_extent_y_scale();
      update_memo_.rb_surface_info = rb_surface_info;
      update_memo_.rb_depth_info = rb_depth_info;
      update_memo_.rb_color_info[0] = rb_color_0;
      update_memo_.rb_color_info[1] = rb_color_1;
      update_memo_.rb_color_info[2] = rb_color_2;
      update_memo_.rb_color_info[3] = rb_color_3;
      update_memo_.pa_sc_window_offset = pa_sc_window_offset;
      update_memo_.pa_sc_window_scissor_tl = pa_sc_win_tl;
      update_memo_.pa_sc_window_scissor_br = pa_sc_win_br;
      update_memo_.pa_sc_screen_scissor_tl = pa_sc_scr_tl;
      update_memo_.pa_sc_screen_scissor_br = pa_sc_scr_br;
      update_memo_.pa_cl_clip_cntl = pa_cl_clip_cntl;
      update_memo_.pa_cl_vte_cntl = pa_cl_vte_cntl;
      update_memo_.pa_su_sc_mode_cntl = pa_su_sc_mode_cntl;
      update_memo_.pa_su_vtx_cntl = pa_su_vtx_cntl;
      update_memo_.pa_cl_vport_yoffset = pa_cl_vport_yoffset;
      update_memo_.pa_cl_vport_yscale = pa_cl_vport_yscale;
    }
  }
  return true;
}

bool MetalRenderTargetCache::IsWindowOffsetInEdramSupported() const {
  return false;
}

bool MetalRenderTargetCache::AreScissorRangeStartsSupported() const {
  return true;
}

bool MetalRenderTargetCache::AreAliasedDepthWritesSupported() const {
  return true;
}

void MetalRenderTargetCache::FlushAliasedDepthMerge() {
  if (!aliased_depth_merge_.pending) {
    return;
  }
  AliasedDepthMerge merge = aliased_depth_merge_;
  aliased_depth_merge_.pending = false;
  auto* color = static_cast<MetalRenderTarget*>(FindRenderTarget(merge.color));
  auto* depth = static_cast<MetalRenderTarget*>(FindRenderTarget(merge.depth));
  if (!color || !depth || !color->texture() || !depth->texture() ||
      merge.end_tiles <= merge.start_tiles) {
    return;
  }
  if (color->pixel_format() != kColorFormat) {
    // Only 8_8_8_8 storage holds the raw guest bytes the merge writes.
    static uint32_t s_format_logs = 0;
    if (s_format_logs++ < 4) {
      XELOGW("MetalRenderTargetCache: aliased depth merge skipped for {} "
             "(host format {})",
             merge.color.GetDebugName(), color->pixel_format());
    }
    return;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!aliased_depth_merge_pipeline_) {
    NSString* src = @XE_TRANSFER_MSL_COMMON XE_TRANSFER_MSL_DEPTH R"METAL(
      struct MergeParams {
        uint base_tiles; uint pitch_tiles; uint start_tiles; uint end_tiles;
        uint tile_width; uint tile_height; uint is_float24; uint pad;
      };
      // The color owner and the depth target share the base and the pitch, so
      // a color pixel's EDRAM word is the depth target's pixel in the same
      // tile with the 40-sample column halves swapped (depth addressing). The
      // depth bits go to bytes 1-3 (G, B, A; the pipeline masks R, the guest
      // stencil byte the color target wrote).
      fragment float4 xe_alias_merge_fs(VOut in [[stage_in]],
                                        depth2d<float> src [[texture(0)]],
                                        constant MergeParams& p [[buffer(0)]]) {
        uint2 dp = uint2(in.pos.xy);
        uint tile = p.base_tiles + (dp.y / p.tile_height) * p.pitch_tiles +
                    dp.x / p.tile_width;
        if (tile < p.start_tiles || tile >= p.end_tiles) {
          discard_fragment();
        }
        uint half_width = p.tile_width >> 1;
        uint tx = dp.x % p.tile_width;
        uint sx = dp.x - tx + (tx < half_width ? tx + half_width
                                               : tx - half_width);
        return xe_word_rgba8(
            xe_depth_to_d24(src.read(uint2(sx, dp.y)), p.is_float24) << 8);
      }
    )METAL";
    aliased_depth_merge_pipeline_ = NewTransferPipeline(
        NewTransferLibrary(device, src, "aliased depth merge"),
        @"xe_alias_merge_fs", (MTLPixelFormat)kColorFormat,
        MTLColorWriteMaskGreen | MTLColorWriteMaskBlue |
            MTLColorWriteMaskAlpha);
    if (!aliased_depth_merge_pipeline_) {
      return;
    }
  }
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)
      command_processor_.PrepareTransferCommandBuffer(
          uint32_t(MetalTransferSite::kOwnershipTransfer));
  if (!cb) {
    return;
  }
  struct MergeParams {
    uint32_t base_tiles, pitch_tiles, start_tiles, end_tiles;
    uint32_t tile_width, tile_height, is_float24, pad;
  } params{merge.color.base_tiles,
           merge.color.GetPitchTiles(),
           merge.start_tiles,
           merge.end_tiles,
           xenos::kEdramTileWidthSamples * draw_resolution_scale_x(),
           xenos::kEdramTileHeightSamples * draw_resolution_scale_y(),
           uint32_t(merge.depth.GetDepthFormat() ==
                    xenos::DepthRenderTargetFormat::kD24FS8),
           0};
  id<MTLRenderCommandEncoder> enc = [cb
      renderCommandEncoderWithDescriptor:NewTransferPass(color->texture(), false)];
  enc.label = @"rtcache:aliased-depth-merge";
  [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                  aliased_depth_merge_pipeline_];
  [enc setFragmentTexture:(__bridge id<MTLTexture>)depth->texture() atIndex:0];
  [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
  if (aliased_depth_merges_++ < 8) {
    XELOGI("MetalRenderTargetCache: aliased depth merge {} <- {} tiles [{},{})",
           merge.color.GetDebugName(), merge.depth.GetDebugName(),
           merge.start_tiles, merge.end_tiles);
  }
}

void* MetalRenderTargetCache::current_depth_texture() const {
  auto* rt = static_cast<MetalRenderTarget*>(
      last_update_accumulated_render_targets()[0]);
  return rt ? rt->texture() : nullptr;
}

void* MetalRenderTargetCache::current_color_texture(
    uint32_t index, uint64_t* pixel_format_out) const {
  auto* rt = static_cast<MetalRenderTarget*>(
      last_update_accumulated_render_targets()[1 + index]);
  if (!rt) {
    return nullptr;
  }
  if (pixel_format_out) {
    *pixel_format_out = rt->pixel_format();
  }
  return rt->texture();
}

void* MetalRenderTargetCache::current_depth_raster_texture() const {
  auto* rt = static_cast<MetalRenderTarget*>(
      last_update_accumulated_render_targets()[0]);
  if (!rt) {
    return nullptr;
  }
  return current_raster_sample_count() > 1u ? rt->msaa_texture()
                                            : rt->texture();
}

void* MetalRenderTargetCache::current_color_raster_texture(
    uint32_t index, uint64_t* pixel_format_out) const {
  auto* rt = static_cast<MetalRenderTarget*>(
      last_update_accumulated_render_targets()[1 + index]);
  if (!rt) {
    return nullptr;
  }
  if (pixel_format_out) {
    *pixel_format_out = rt->pixel_format();
  }
  return current_raster_sample_count() > 1u ? rt->msaa_texture()
                                            : rt->texture();
}

uint32_t MetalRenderTargetCache::current_raster_sample_count() const {
  if (!sample_edram_raster_enabled_) {
    return 1u;
  }
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  uint32_t common_sample_count = 0u;
  for (uint32_t i = 0; i <= xenos::kMaxColorRenderTargets; ++i) {
    auto* rt = static_cast<MetalRenderTarget*>(accumulated[i]);
    if (!rt) {
      continue;
    }
    uint32_t required_sample_count =
        1u << uint32_t(rt->key().msaa_samples);
    if (required_sample_count == 1u || !rt->msaa_texture() ||
        rt->sample_count() != required_sample_count) {
      return 1u;
    }
    if (common_sample_count && common_sample_count != required_sample_count) {
      return 1u;
    }
    common_sample_count = required_sample_count;
  }
  return common_sample_count ? common_sample_count : 1u;
}

MetalEdramAuthorityTracker::AttachmentId
MetalRenderTargetCache::GetCanonicalAttachmentId(
    const RenderTarget* render_target) {
  // RenderTargetKey is the stable cache identity. Zero is reserved by the
  // authority tracker for "no attachment".
  return render_target ? render_target->key().key + 1u : 0u;
}

RenderTargetCache::RenderTarget*
MetalRenderTargetCache::FindCanonicalAttachment(
    MetalEdramAuthorityTracker::AttachmentId attachment) const {
  if (!attachment) {
    return nullptr;
  }
  return FindCachedRenderTarget(uint32_t(attachment - 1u));
}

static bool CanonicalStencilExportEnabled() {
  static const bool enabled = MetalSwitchEnabled(
      cvars::metal_stencil_export, std::getenv("XE_METAL_STENCIL_EXPORT"));
  return enabled;
}

// Pack encoders are +1 while a batch holds them.
void* MetalRenderTargetCache::BeginPackEncoder(const void* command_buffer) {
  id<MTLCommandBuffer> command = (__bridge id<MTLCommandBuffer>)command_buffer;
  if (!pack_batch_open_) {
    return (__bridge_retained void*)[command computeCommandEncoder];
  }
  if (!pack_batch_encoder_) {
    pack_batch_encoder_ = (__bridge_retained void*)[command
        computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
  }
  return pack_batch_encoder_;
}

void MetalRenderTargetCache::EndPackEncoder(void* encoder) {
  if (encoder != pack_batch_encoder_) {
    [(__bridge_transfer id<MTLComputeCommandEncoder>)encoder endEncoding];
  }
}

void MetalRenderTargetCache::EndPackBatchEncoder() {
  if (pack_batch_encoder_) {
    [(__bridge_transfer id<MTLComputeCommandEncoder>)
            pack_batch_encoder_ endEncoding];
    pack_batch_encoder_ = nullptr;
  }
}

bool MetalRenderTargetCache::EncodeCanonicalAuthorityOperation(
    const void* command_buffer,
    const MetalEdramAuthorityTracker::SyncOperation& operation) {
  RenderTarget* render_target = FindCanonicalAttachment(operation.attachment);
  if (!render_target) {
    return false;
  }
  bool materialize =
      operation.kind ==
      MetalEdramAuthorityTracker::SyncKind::kMaterializeFromCanonical;
  const RenderTargetKey& key = render_target->key();
  // EDRAM addressing is circular, and a render target may continue past the
  // last tile at tile 0 (4D5307F1's 2x MSAA depth buffer in [1008, 2268)):
  // its tiles below its base are its rows past the end. The tracker's ranges
  // are physical; the range shaders take the render target's own, past the
  // last tile there, and wrap the address (xe_authority_offset_bytes). Only a
  // render target spanning the whole EDRAM has tiles on both sides of its
  // base in one operation.
  if (operation.start_tiles < key.base_tiles &&
      operation.end_tiles > key.base_tiles) {
    MetalEdramAuthorityTracker::SyncOperation wrapped = operation;
    wrapped.end_tiles = key.base_tiles;
    MetalEdramAuthorityTracker::SyncOperation unwrapped = operation;
    unwrapped.start_tiles = key.base_tiles;
    return EncodeCanonicalAuthorityOperation(command_buffer, wrapped) &&
           EncodeCanonicalAuthorityOperation(command_buffer, unwrapped);
  }
  uint32_t start_tiles = operation.start_tiles;
  uint32_t end_tiles = operation.end_tiles;
  if (start_tiles < key.base_tiles) {
    start_tiles += xenos::kEdramTileCount;
    end_tiles += xenos::kEdramTileCount;
  }
  if (operation.split_x && !materialize) {
    // The stencil of the rest of the last tile in each row isn't known.
    pack_split_x_ = operation.split_x;
    MetalEdramAuthorityTracker::SyncOperation pack = operation;
    pack.split_x = 0;
    const bool packed = EncodeCanonicalAuthorityOperation(command_buffer, pack);
    pack_split_x_ = 0;
    for (uint32_t tile = start_tiles; tile < end_tiles; ++tile) {
      if ((tile - key.base_tiles) % key.GetPitchTiles() ==
          key.GetPitchTiles() - 1) {
        SetTileStencilNonZero(tile, tile + 1, true);
      }
    }
    return packed;
  }
  if (!materialize) {
    // Expand any hardware-VRS physical content to linear screen space before
    // canonical EDRAM pack reads texels at linear coordinates.
    if (static_cast<MetalRenderTarget*>(render_target)->active_vrs_map()) {
      EndPackBatchEncoder();
      ExpandVrsRenderTarget(command_buffer, render_target);
    }
    // A pack rewrites canonical: no longer an untouched clear.
    SetTileClear(operation.start_tiles, operation.end_tiles, false, 0, 0);
  } else {
    EndPackBatchEncoder();
    static_cast<MetalRenderTarget*>(render_target)->clear_active_vrs();
    if (!FlushLazyCanonicalClears(command_buffer, operation.start_tiles,
                                  operation.end_tiles)) {
      return false;
    }
  }
  if (MetalCommandProcessor::PassCensusEnabled()) {
    const uint32_t r = uint32_t(sync_requester_);
    const uint32_t tiles = operation.end_tiles - operation.start_tiles;
    if (materialize) {
      ++pack_census_.materialize_ops[r];
      pack_census_.materialize_tiles[r] += tiles;
      for (uint32_t t = operation.start_tiles;
           t < operation.end_tiles && t < xenos::kEdramTileCount; ++t) {
        pack_census_.materialize_tiles_from_clear += census_clear_tiles_[t];
      }
    } else {
      std::vector<uint8_t>& dirty = pack_dirty_tiles_[operation.attachment];
      if (dirty.size() != xenos::kEdramTileCount) {
        // First sight of this attachment: everything counts as dirty.
        dirty.assign(xenos::kEdramTileCount, 1);
      }
      uint32_t redundant = 0;
      for (uint32_t t = operation.start_tiles; t < operation.end_tiles; ++t) {
        redundant += dirty[t] ? 0 : 1;
        dirty[t] = 0;
      }
      ++pack_census_.pack_ops[r];
      pack_census_.pack_tiles[r] += tiles;
      // Raster-pair census: packs from resolves / readbacks also decide who
      // last wrote canonical (raster-view packs are noted at sync time).
      if (sync_requester_ != CanonicalSyncRequester::kRasterViews) {
        if (census_last_packer_.size() != xenos::kEdramTileCount) {
          census_last_packer_.assign(xenos::kEdramTileCount, 0);
        }
        for (uint32_t t = operation.start_tiles;
             t < operation.end_tiles && t < xenos::kEdramTileCount; ++t) {
          census_last_packer_[t] = operation.attachment;
        }
      }
      pack_census_.pack_tiles_redundant[r] += redundant;
      if (redundant == tiles) {
        ++pack_census_.pack_ops_all_redundant[r];
      }
    }
  }
  const bool use_host_msaa =
      key.msaa_samples != xenos::MsaaSamples::k1X &&
      static_cast<MetalRenderTarget*>(render_target)->msaa_texture() != nullptr;
  if (key.is_depth) {
    if (!use_host_msaa) {
      return materialize
                 ? EncodeCanonicalDepthMaterialize(command_buffer,
                                                   render_target, start_tiles,
                                                   end_tiles)
                 : EncodeCanonicalDepthPack(command_buffer, render_target,
                                            start_tiles, end_tiles);
    }
    // Extracting the stencil may take a render pass.
    EndPackBatchEncoder();
    return materialize
               ? EncodeCanonicalDepthMsaaMaterialize(
                     command_buffer, render_target, start_tiles, end_tiles)
               : EncodeCanonicalDepthMsaaPack(command_buffer, render_target,
                                              start_tiles, end_tiles);
  }
  if (!use_host_msaa) {
    return EncodeCanonicalColorRange(command_buffer, render_target,
                                           start_tiles, end_tiles,
                                           /*pack=*/!materialize);
  }
  return materialize
             ? EncodeCanonicalColorMsaaMaterialize(
                   command_buffer, render_target, start_tiles, end_tiles)
             : EncodeCanonicalColorMsaaPack(command_buffer, render_target,
                                            start_tiles, end_tiles);
}

bool MetalRenderTargetCache::ClaimReplacedTiles(uint32_t slot,
                                                RenderTarget* render_target,
                                                uint32_t& start_tiles,
                                                uint32_t end_tiles) {
  if (!((draw_overwrite_slots_ >> slot) & 1u) ||
      end_tiles > xenos::kEdramTileCount) {
    return false;
  }
  const RenderTargetKey& key = render_target->key();
  const uint32_t pitch = key.GetPitchTiles();
  if (!pitch) {
    return false;
  }
  const uint32_t width = key.GetWidth();
  const uint32_t tile_width = width / pitch;
  const uint32_t tile_height =
      xenos::kEdramTileHeightSamples >>
      uint32_t(key.msaa_samples >= xenos::MsaaSamples::k2X);
  const float* rect = draw_overwrite_rect_;
  const float left = std::max(rect[0], 0.0f), top = std::max(rect[1], 0.0f);
  const float right = std::min(rect[2], float(width)), bottom = rect[3];
  if (!(left < right) || !(top < bottom) ||
      bottom > float(tile_height * xenos::kEdramTileCount)) {
    return false;
  }
  ClaimedTiles claimed;
  claimed.column_start = uint32_t(left) / tile_width;
  claimed.column_end = uint32_t(right) / tile_width;
  // The surface may end within the last tile of the rows. What the clear leaves
  // of that column may still be read as another target.
  const bool is_clear = (draw_overwrite_slots_ >> 7u) & 1u;
  claimed.has_partial_column =
      is_clear && claimed.column_end + 1 == pitch &&
      right > float(claimed.column_end * tile_width) &&
      right == std::floor(right) &&
      right * bottom * draw_resolution_scale_x() * draw_resolution_scale_y() >=
          float(kMinSplitClearPixels);
  claimed.column_end += claimed.has_partial_column;
  claimed.row_start = uint32_t(top) / tile_height;
  claimed.row_end_replaced = uint32_t(bottom) / tile_height;
  claimed.row_end =
      std::min((uint32_t(std::ceil(bottom)) + tile_height - 1) / tile_height,
               (end_tiles - key.base_tiles + pitch - 1) / pitch);
  claimed.row_end_replaced =
      std::min(claimed.row_end_replaced, claimed.row_end);
  if (float(claimed.column_start * tile_width) != left ||
      float(claimed.row_start * tile_height) != top ||
      (!claimed.has_partial_column &&
       float(claimed.column_end * tile_width) != right) ||
      claimed.column_start >= claimed.column_end ||
      claimed.row_start >= claimed.row_end) {
    return false;
  }
  const uint64_t attachment = GetCanonicalAttachmentId(render_target);
  auto is_claimed = [&](uint32_t row, uint32_t column) {
    return row >= claimed.row_start && row < claimed.row_end_replaced &&
           column >= claimed.column_start && column < claimed.column_end;
  };
  RenderTarget* const* used = last_update_used_render_targets();
  const uint32_t texture_rows =
      (static_cast<MetalRenderTarget*>(render_target)->texture_height() +
       tile_height * draw_resolution_scale_y() - 1) /
      (tile_height * draw_resolution_scale_y());
  // The strip at the right edge comes first. What the rest of its rows holds is
  // left where it is, as the next draw replaces that too. If it doesn't, each
  // row is a transfer of its own, so that is tried only a few times.
  const auto lone_strips = lone_strips_.find(attachment);
  const bool is_strip = is_clear && claimed.column_start &&
                        claimed.column_end == pitch &&
                        (lone_strips == lone_strips_.end() ||
                         lone_strips->second < kMaxLoneStrips);
  // Whether the texture holds anything besides what's being replaced.
  bool holds_other = claimed.row_end != claimed.row_end_replaced;
  for (uint32_t row = 0; row < texture_rows; ++row) {
    for (uint32_t column = 0; column < pitch; ++column) {
      const uint32_t tile = key.base_tiles + row * pitch + column;
      if (tile >= xenos::kEdramTileCount) {
        break;
      }
      const uint64_t owner =
          canonical_authority_.tile(tile).any_newest_attachment();
      if (!is_claimed(row, column)) {
        holds_other |= owner == attachment;
        if (owner != attachment && row >= claimed.row_start &&
            row < claimed.row_end_replaced) {
          if (is_strip) {
            claimed.is_strip = true;
            continue;
          }
          // The rows would be shared between two targets, and each row would be
          // a separate transfer later.
          return false;
        }
        continue;
      }
      if (owner == attachment) {
        continue;
      }
      for (uint32_t other = 0; other <= xenos::kMaxColorRenderTargets;
           ++other) {
        if (other != slot && used[other] &&
            GetCanonicalAttachmentId(used[other]) == owner) {
          return false;
        }
      }
    }
  }
  if (claimed.has_partial_column) {
    const std::optional<bool> split_holds_other =
        SplitTiles(render_target, claimed, uint32_t(right));
    if (!split_holds_other) {
      return false;
    }
    holds_other |= *split_holds_other;
  }
  for (uint32_t row = claimed.row_start; row < claimed.row_end_replaced;
       ++row) {
    const uint32_t row_tiles = key.base_tiles + row * pitch;
    const uint32_t range_start = row_tiles + claimed.column_start;
    const uint32_t range_end =
        row_tiles + claimed.column_end - claimed.has_partial_column;
    canonical_authority_.MarkAttachment(attachment, range_start, range_end,
                                        ++canonical_authority_order_);
    SetTileClear(range_start, range_end, false, 0, 0);
  }
  if (slot == 0) {
    InvalidateMsaaStencilCache(
        static_cast<MetalRenderTarget*>(render_target)->msaa_texture(),
        kMsaaStencilClearLoad);
  }
  if (!holds_other) {
    static_cast<MetalRenderTarget*>(render_target)
        ->set_half_pixel_offset_fill_axes(0);
    // Nothing to load if the draw opens a pass.
    PendingClearLoad& pending = pending_clear_load_[slot];
    pending = PendingClearLoad();
    pending.valid = true;
    pending.is_overwrite = true;
    pending.attachment = attachment;
  }
  claimed.valid = true;
  claimed_tiles_[slot] = claimed;
  if (strip_attachments_[slot] == attachment) {
    lone_strips_.erase(attachment);
  }
  strip_attachments_[slot] = claimed.is_strip ? attachment : 0;
  start_tiles = claimed.row_end != claimed.row_end_replaced
                    ? key.base_tiles + claimed.row_end_replaced * pitch
                    : end_tiles;
  return true;
}

std::optional<bool> MetalRenderTargetCache::SplitTiles(
    RenderTarget* render_target, const ClaimedTiles& claimed, uint32_t right) {
  const RenderTargetKey& key = render_target->key();
  const uint32_t pitch = key.GetPitchTiles();
  const uint64_t attachment = GetCanonicalAttachmentId(render_target);
  bool holds_other = false;
  id<MTLCommandBuffer> command_buffer = nil;
  auto encode = [&](auto&& function) {
    if (!command_buffer) {
      command_buffer = (__bridge id<MTLCommandBuffer>)
                           command_processor_.PrepareTransferCommandBuffer(
                               uint32_t(MetalTransferSite::kRasterViews));
    }
    return command_buffer && function((__bridge const void*)command_buffer);
  };
  sync_requester_ = CanonicalSyncRequester::kRasterViews;
  PackBatch pack_batch(*this);
  for (uint32_t row = claimed.row_start; row < claimed.row_end_replaced;
       ++row) {
    const uint32_t tile = key.base_tiles + row * pitch + claimed.column_end - 1;
    const MetalEdramAuthorityTracker::TileState& state =
        canonical_authority_.tile(tile);
    if (state.location == MetalEdramAuthorityTracker::Location::kAttachment &&
        state.authority_attachment == attachment) {
      if (!state.split_x || state.split_x > right) {
        // Only the target has the rest, and it stays there.
        holds_other = true;
        continue;
      }
    } else {
      bool encoded = true;
      for (const auto& operation : canonical_authority_.SynchronizeCanonical(
               tile, tile + 1, ++canonical_authority_order_)) {
        encoded =
            encoded && encode([&](const void* commands) {
              return EncodeCanonicalAuthorityOperation(commands, operation);
            });
      }
      if (encoded && HasLazyCanonicalClears(tile, tile + 1)) {
        EndPackBatchEncoder();
        encoded = encode([&](const void* commands) {
          return FlushLazyCanonicalClears(commands, tile, tile + 1);
        });
      }
      if (!encoded) {
        canonical_authority_.ResetUnknown();
        ResetTileClears();
        return std::nullopt;
      }
    }
    canonical_authority_.MarkAttachmentSplit(attachment, tile, right,
                                             key.base_tiles, pitch,
                                             ++canonical_authority_order_);
    SetTileClear(tile, tile + 1, false, 0, 0);
  }
  return holds_other;
}

bool MetalRenderTargetCache::AddSplitTileRests(
    const MetalEdramAuthorityTracker::SyncOperation& pack, uint32_t slot,
    RenderTarget* render_target, std::vector<CanonicalMatSpan>& spans) {
  if (!pack.split_x) {
    return true;
  }
  RenderTarget* source = FindCanonicalAttachment(pack.attachment);
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  if (!source || target->active_vrs_map() ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  const RenderTargetKey& source_key = source->key();
  const RenderTargetKey& key = render_target->key();
  // The same pixels of a tile must be the rest in both.
  if (source_key.is_depth != key.is_depth ||
      source_key.msaa_samples != key.msaa_samples ||
      source_key.Is64bpp() != key.Is64bpp() ||
      pack.start_tiles < source_key.base_tiles ||
      pack.start_tiles < key.base_tiles) {
    return false;
  }
  if (key.is_depth) {
    const ShadowDepthPipelines* pipelines = EnsureShadowDepthPipelines(
        target->msaa_texture() ? target->sample_count() : 1u);
    if (slot || !CanonicalStencilExportEnabled() || !pipelines ||
        !pipelines->mat_depth_sten_range) {
      return false;
    }
  } else if (!slot || !IsCanonicalColorFormatSupported(key.GetColorFormat()) ||
             IsCanonicalColorRawViewFormat(key.GetColorFormat())) {
    return false;
  }
  id<MTLTexture> texture =
      (__bridge id<MTLTexture>)(target->msaa_texture() ? target->msaa_texture()
                                                       : target->texture());
  const uint32_t pitch = source_key.GetPitchTiles();
  const uint32_t held =
      pack.split_x - (pitch - 1) * (source_key.GetWidth() / pitch);
  for (uint32_t tile = pack.start_tiles; tile < pack.end_tiles; ++tile) {
    if ((tile - source_key.base_tiles) % pitch != pitch - 1) {
      continue;
    }
    const CanonicalRows rows = RangeRows(key, tile, tile + 1, texture.height);
    if (!rows.end) {
      return false;
    }
    spans.push_back({tile, tile + 1, rows.start, rows.end,
                     rows.column_start + held * draw_resolution_scale_x(),
                     rows.column_end,
                     key.is_depth ? HostLaneMode(/*materialize=*/true) : 0});
    // Not known for the rest.
    SetTileStencilNonZero(tile, tile + 1, true);
  }
  return true;
}

void MetalRenderTargetCache::MarkClaimedTilesWritten(
    uint32_t slot, const RenderTargetKey& key, bool uniform_clear,
    bool stencil_cleared_to_zero, bool stencil_written) {
  ClaimedTiles& claimed = claimed_tiles_[slot];
  claimed.valid = false;
  const bool full_width = !claimed.column_start &&
                          !claimed.has_partial_column &&
                          claimed.column_end == key.GetPitchTiles();
  for (uint32_t row = claimed.row_start; row < claimed.row_end; ++row) {
    const uint32_t row_tiles = key.base_tiles + row * key.GetPitchTiles();
    const uint32_t start = row_tiles + claimed.column_start;
    const uint32_t end = row_tiles + claimed.column_end;
    const bool replaced = row < claimed.row_end_replaced;
    canonical_authority_.MarkAttachment(
        GetCanonicalAttachmentId(FindCachedRenderTarget(key.key)), start, end,
        ++canonical_authority_order_,
        /*keep_split=*/true);
    SetTileClear(start, end, false, 0, 0);
    SetTileUniformClear(start, end, uniform_clear && replaced && full_width);
    if (slot == 0 && stencil_cleared_to_zero && replaced) {
      // For a split tile, this is about the part the target holds.
      const bool replaced_last = !claimed.has_partial_column ||
                                 canonical_authority_.tile(end - 1).split_x;
      SetTileStencilNonZero(start, end - !replaced_last, false);
    } else if (slot != 0 || stencil_written) {
      SetTileStencilNonZero(start, end, true);
    }
  }
}

bool MetalRenderTargetCache::DeferLargerClear(
    uint32_t slot, RenderTarget* render_target,
    std::vector<MetalEdramAuthorityTracker::SyncOperation>& operations,
    uint32_t start_tiles, uint32_t end_tiles) {
  // The longest run of one clear value from either end.
  auto same_clear = [this](uint32_t a, uint32_t b) {
    return tile_clear_[a].uniform && tile_clear_[b].uniform &&
           tile_clear_[a].lo == tile_clear_[b].lo &&
           tile_clear_[a].hi == tile_clear_[b].hi;
  };
  uint32_t first_end = start_tiles;
  while (first_end < end_tiles && same_clear(start_tiles, first_end)) {
    ++first_end;
  }
  uint32_t last_start = end_tiles;
  while (last_start > start_tiles &&
         same_clear(end_tiles - 1, last_start - 1)) {
    --last_start;
  }
  const bool at_start = first_end - start_tiles >= end_tiles - last_start;
  const uint32_t clear_start = at_start ? start_tiles : last_start;
  const uint32_t clear_end = at_start ? first_end : end_tiles;
  PendingClearLoad& pending = pending_clear_load_[slot];
  if ((clear_end - clear_start) * 2 < end_tiles - start_tiles ||
      !ComputeClearLoadValue(render_target->key(), tile_clear_[clear_start].lo,
                             tile_clear_[clear_start].hi, &pending)) {
    return false;
  }
  if (slot == 0) {
    InvalidateMsaaStencilCache(
        static_cast<MetalRenderTarget*>(render_target)->msaa_texture(),
        kMsaaStencilClearLoad);
  }
  pending.valid = true;
  pending.is_overwrite = false;
  pending.clear_stencil_zero = false;
  pending.preserve_outside = false;
  pending.attachment = GetCanonicalAttachmentId(render_target);
  pending.start_tiles = clear_start;
  pending.end_tiles = clear_end;
  pending.operations.clear();
  std::vector<MetalEdramAuthorityTracker::SyncOperation> rest;
  for (const auto& operation : operations) {
    for (bool cleared : {false, true}) {
      auto part = operation;
      const bool before = cleared == at_start;
      const uint32_t border = at_start ? clear_end : clear_start;
      part.start_tiles =
          std::max(part.start_tiles, before ? start_tiles : border);
      part.end_tiles = std::min(part.end_tiles, before ? border : end_tiles);
      if (part.start_tiles < part.end_tiles) {
        (cleared ? pending.operations : rest).push_back(part);
      }
    }
  }
  operations = std::move(rest);
  return true;
}

bool MetalRenderTargetCache::PrepareCurrentRasterViews() {
  for (ClaimedTiles& claimed : claimed_tiles_) {
    claimed.valid = false;
  }
  if (!sample_edram_raster_enabled_) {
    return true;
  }
  RenderTarget* const* used = last_update_used_render_targets();
  const uint32_t* lengths = last_update_used_render_target_lengths_tiles();
  const uint32_t* starts = last_update_used_render_target_starts_tiles();
  id<MTLCommandBuffer> command_buffer = nil;
  // A writable aliased depth target is outside the ownership layout (no
  // range): bring it up to date once when its aliased draws begin; its later
  // writes stay in the texture until FlushAliasedDepthMerge hands them to the
  // color owner (marking it written would make it pack over the owner).
  const bool sync_aliased_depth = aliased_depth_sync_.valid;
  aliased_depth_sync_.valid = false;
  const uint64_t pre_sync_version = canonical_authority_.version();
  struct SyncedSlotSpan {
    uint32_t slot;
    uint32_t start_tiles;
    uint32_t end_tiles;
  } synced_spans[1 + xenos::kMaxColorRenderTargets];
  uint32_t synced_span_count = 0;
  // The first columns that this draw leaves unsynchronized.
  std::array<uint32_t, xenos::kMaxColorRenderTargets + 1> synced_right;
  synced_right.fill(UINT32_MAX);
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    RenderTarget* render_target = used[slot];
    const bool aliased_depth_slot = slot == 0 && sync_aliased_depth &&
                                    render_target && !lengths[slot];
    if (!render_target || (!lengths[slot] && !aliased_depth_slot)) {
      continue;
    }
    // The used span may start past the base (window offset in the EDRAM
    // bases); draw rows are still counted from the base (texture row 0).
    const uint32_t rt_base_tiles = render_target->key().base_tiles;
    uint32_t start_tiles = aliased_depth_slot ? aliased_depth_sync_.start_tiles
                                              : rt_base_tiles + starts[slot];
    const uint32_t end_tiles = aliased_depth_slot
                                   ? aliased_depth_sync_.end_tiles
                                   : start_tiles + lengths[slot];
    const uint64_t attachment = GetCanonicalAttachmentId(render_target);
    static const bool s_sync_skip =
        MetalSwitchEnabled(cvars::metal_raster_sync_skip,
                           std::getenv("XE_METAL_RASTER_SYNC_SKIP"));
    RasterSyncMemo& memo = raster_sync_memo_[slot];
    const uint32_t draw_right = aliased_depth_slot ? UINT32_MAX : draw_right_;
    const bool has_pending_load =
        pending_clear_load_[slot].valid || pending_in_pass_mat_[slot].valid;
    const bool memo_range_ok =
        (!has_pending_load)
            ? (start_tiles >= memo.start_tiles && end_tiles <= memo.end_tiles)
            : (memo.start_tiles == start_tiles && memo.end_tiles == end_tiles);
    if (s_sync_skip && memo.valid && memo.attachment == attachment &&
        memo_range_ok && memo.version == canonical_authority_.version() &&
        draw_right <= memo.right) {
      if (!aliased_depth_slot) {
        synced_spans[synced_span_count++] = {slot, memo.start_tiles,
                                             memo.end_tiles};
      }
      continue;
    }
    // A deferral left by a pass that never opened: materialize it now, the
    // tracker already counts the attachment as clean.
    if (pending_clear_load_[slot].valid || pending_in_pass_mat_[slot].valid) {
      if (!command_buffer) {
        command_buffer = (__bridge id<MTLCommandBuffer>)
            command_processor_.PrepareTransferCommandBuffer(uint32_t(MetalTransferSite::kRasterViews));
      }
      if (!FlushPendingClearLoad(slot, (__bridge const void*)command_buffer) ||
          !FlushPendingInPassMaterialize(
              slot, (__bridge const void*)command_buffer)) {
        return false;
      }
    }
    if (!aliased_depth_slot &&
        ClaimReplacedTiles(slot, render_target, start_tiles, end_tiles) &&
        start_tiles >= end_tiles) {
      memo.valid = false;
      continue;
    }
    auto operations = canonical_authority_.SynchronizeAttachment(
        attachment, start_tiles, end_tiles, ++canonical_authority_order_,
        draw_right, &synced_right[slot]);
    if (const uint64_t strip = strip_attachments_[slot];
        strip && !(strip == attachment && claimed_tiles_[slot].valid)) {
      // What replaced the rest may also be another target, which then needs the
      // strip.
      const bool is_lone = std::any_of(
          operations.begin(), operations.end(), [&](const auto& op) {
            return strip == attachment || op.attachment == strip;
          });
      strip_attachments_[slot] = 0;
      if (is_lone) {
        ++lone_strips_[strip];
      }
    }
    sync_requester_ = CanonicalSyncRequester::kRasterViews;
    if (MetalCommandProcessor::PassCensusEnabled() && !operations.empty()) {
      NoteRasterPairs(attachment, operations);
    }
    // Clear load action: when every tile of this colour attachment is about
    // to be materialized from canonical and canonical holds one untouched
    // whole-tile clear value there, defer the materializes and let the pass
    // open with a clear of that value (TakePendingClearLoad). Packs for other
    // attachments in the list still encode first, and they reset the tile
    // state they rewrite, so the check below sees their effect.
    size_t materialize_first = operations.size();
    for (size_t i = 0; i < operations.size(); ++i) {
      if (operations[i].kind ==
          MetalEdramAuthorityTracker::SyncKind::kMaterializeFromCanonical) {
        materialize_first = std::min(materialize_first, i);
      }
    }
    bool defer_clear = false;
    uint32_t defer_lo = 0, defer_hi = 0;
    const bool clear_load_slot_ok =
        render_target->key().is_depth ? (slot == 0) : (slot != 0);
    // Guard against MTLLoadActionClear / DontCare clobbering live rows owned
    // by this attachment outside [start_tiles, end_tiles).
    const RenderTargetKey& rt_key = render_target->key();
    const uint32_t rt_pitch = rt_key.GetPitchTiles();
    const uint32_t rt_tile_height_host =
        (xenos::kEdramTileHeightSamples >>
         uint32_t(rt_key.msaa_samples >= xenos::MsaaSamples::k2X)) *
        draw_resolution_scale_y();
    const uint32_t rt_tex_height =
        static_cast<MetalRenderTarget*>(render_target)->texture_height();
    const uint32_t rt_tex_tile_rows =
        rt_tile_height_host
            ? (rt_tex_height + rt_tile_height_host - 1u) / rt_tile_height_host
            : 0u;
    const uint32_t rt_tex_end_tiles =
        rt_pitch ? std::min<uint32_t>(rt_base_tiles + rt_tex_tile_rows * rt_pitch,
                                      xenos::kEdramTileCount)
                 : end_tiles;
    const bool safe_clear_load_texture =
        !aliased_depth_slot &&
        !AttachmentHasTilesOutside(attachment, rt_base_tiles, rt_tex_end_tiles,
                                   start_tiles, end_tiles);
    // Overwrite skip: this draw writes every sample of the whole span, so the
    // materialized content is never observed (any format: the clear value is
    // arbitrary). For slot 0, bit 5 marks a depth-only fullscreen overwrite
    // (stencil disabled): when every tile in the span is proven stencil-zero,
    // we can still skip pack/materialize and open with depth=DontCare +
    // stencil=Clear(0); even with non-zero stencil, host-lane-refresh is
    // unnecessary because depth is overwritten.
    bool overwrite = false;
    bool depth_only_overwrite_covered = false;
    bool defer_clear_stencil_zero = false;
    const bool slot_full_ow_bit = ((draw_overwrite_slots_ >> slot) & 1u) != 0u;
    const bool slot_depth_only_ow_bit =
        slot == 0u && !slot_full_ow_bit &&
        ((draw_overwrite_slots_ >> 5u) & 1u) != 0u;
    if ((slot_full_ow_bit || slot_depth_only_ow_bit) &&
        materialize_first < operations.size() && end_tiles > start_tiles &&
        end_tiles <= xenos::kEdramTileCount) {
      const uint32_t rt_width = rt_key.GetWidth();
      const uint32_t tile_height =
          xenos::kEdramTileHeightSamples >>
          uint32_t(rt_key.msaa_samples >= xenos::MsaaSamples::k2X);
      if (rt_pitch && start_tiles >= rt_base_tiles) {
        const float y0 =
            float((start_tiles - rt_base_tiles) / rt_pitch * tile_height);
        const float y1 = float(
            (end_tiles - rt_base_tiles + rt_pitch - 1) / rt_pitch *
            tile_height);
        const bool rect_covers =
            draw_overwrite_rect_[0] <= 0.0f &&
            draw_overwrite_rect_[2] >= float(rt_width) &&
            draw_overwrite_rect_[1] <= y0 &&
            draw_overwrite_rect_[3] >= y1;
        if (slot_full_ow_bit) {
          overwrite = rect_covers;
        } else if (rect_covers) {
          depth_only_overwrite_covered = true;
          const uint32_t span_len = end_tiles - start_tiles;
          if (!SpanMayHaveNonZeroStencil(start_tiles, span_len, 1u, span_len)) {
            overwrite = true;
            defer_clear_stencil_zero = true;
          }
        }
      }
    }
    // Check whether the materializes cleanly tile [start_tiles, end_tiles).
    bool covered = false;
    uint32_t cursor = start_tiles;
    if (materialize_first < operations.size() && end_tiles > start_tiles &&
        end_tiles <= xenos::kEdramTileCount) {
      covered = true;
      for (size_t i = materialize_first; i < operations.size() && covered; ++i) {
        const auto& op = operations[i];
        if (op.kind != MetalEdramAuthorityTracker::SyncKind::kMaterializeFromCanonical ||
            op.attachment != attachment || op.start_tiles != cursor ||
            op.end_tiles <= op.start_tiles) {
          covered = false;
          break;
        }
        cursor = op.end_tiles;
      }
      covered = covered && cursor == end_tiles;
    }
    PendingClearLoad defer_value;
    bool defer_is_overwrite = false;
    size_t defer_op_begin = materialize_first;
    // Priority 1: Provable full-overwrite skip (with pre-overwrite dead-pack
    // skip when every pack lies inside [start_tiles, end_tiles) and doesn't
    // alias another bound slot).
    bool all_tail_mats = materialize_first < operations.size();
    for (size_t i = materialize_first; i < operations.size() && all_tail_mats;
         ++i) {
      const auto& op = operations[i];
      if (op.kind != MetalEdramAuthorityTracker::SyncKind::
                         kMaterializeFromCanonical ||
          op.attachment != attachment || op.start_tiles < start_tiles ||
          op.end_tiles > end_tiles || op.end_tiles <= op.start_tiles) {
        all_tail_mats = false;
      }
    }
    const bool ow_coverage_ok =
        covered || all_tail_mats;
    const bool ow_texture_ok =
        safe_clear_load_texture ||
        !defer_clear_stencil_zero;
    if (ow_coverage_ok && overwrite && ow_texture_ok) {
      // Only what the draw doesn't replace of the other attachments has to be
      // packed: first in the list, then what may be skipped.
      std::vector<MetalEdramAuthorityTracker::SyncOperation> kept, replaced;
      for (size_t i = 0; i < materialize_first; ++i) {
        for (const auto& [part_start, part_end] :
             {std::pair(0u, start_tiles),
              std::pair(end_tiles, xenos::kEdramTileCount),
              std::pair(start_tiles, end_tiles)}) {
          auto part = operations[i];
          part.start_tiles = std::max(part.start_tiles, part_start);
          part.end_tiles = std::min(part.end_tiles, part_end);
          if (part.start_tiles < part.end_tiles) {
            (part_start == start_tiles && part_end == end_tiles ? replaced
                                                                : kept)
                .push_back(part);
          }
        }
      }
      const size_t kept_packs = kept.size();
      kept.insert(kept.end(), replaced.begin(), replaced.end());
      kept.insert(kept.end(), operations.begin() + ptrdiff_t(materialize_first),
                  operations.end());
      materialize_first = kept_packs + replaced.size();
      operations = std::move(kept);
      bool can_defer_packs = !replaced.empty();
      for (size_t i = kept_packs; i < materialize_first && can_defer_packs;
           ++i) {
        const auto& op = operations[i];
        if (op.kind != MetalEdramAuthorityTracker::SyncKind::kPackToCanonical ||
            op.start_tiles < start_tiles || op.end_tiles > end_tiles) {
          can_defer_packs = false;
          break;
        }
        for (uint32_t other = 0; other <= xenos::kMaxColorRenderTargets;
             ++other) {
          if (other != slot && used[other] &&
              GetCanonicalAttachmentId(used[other]) == op.attachment) {
            can_defer_packs = false;
            break;
          }
        }
      }
      if (can_defer_packs) {
        pack_census_.overwrite_packs_skipped += replaced.size();
      }
      defer_op_begin = can_defer_packs ? kept_packs : materialize_first;
      {
        PackBatch pack_batch(*this);
        for (size_t i = 0; i < defer_op_begin; ++i) {
          if (!command_buffer) {
            command_buffer = (__bridge id<MTLCommandBuffer>)
                command_processor_.PrepareTransferCommandBuffer(uint32_t(MetalTransferSite::kRasterViews));
          }
          if (!command_buffer ||
              !EncodeCanonicalAuthorityOperation((__bridge const void*)command_buffer,
                                                 operations[i])) {
            canonical_authority_.ResetUnknown();
            ResetTileClears();
            return false;
          }
        }
        defer_value = PendingClearLoad{};
        defer_clear = true;
        defer_is_overwrite = true;
        ++pack_census_.overwrite_skips;
        pack_census_.overwrite_skip_tiles += end_tiles - start_tiles;
      }
    }
    // Priority 2: Untouched whole-tile resolve clear -> MTLLoadActionClear.
    // Only possible when materialize_first == 0 (any preceding pack rewrites
    // canonical tiles to non-clear content).
    if (!defer_clear && clear_load_slot_ok && safe_clear_load_texture &&
        covered && materialize_first == 0) {
      const TileClear& first = tile_clear_[start_tiles];
      bool uniform = first.uniform != 0;
      for (uint32_t t = start_tiles + 1; t < end_tiles && uniform; ++t) {
        const TileClear& tc = tile_clear_[t];
        uniform = tc.uniform && tc.lo == first.lo && tc.hi == first.hi;
      }
      if (uniform && ComputeClearLoadValue(render_target->key(), first.lo,
                                           first.hi, &defer_value)) {
        defer_clear = true;
        defer_lo = first.lo;
        defer_hi = first.hi;
        defer_op_begin = 0;
      } else if (DeferLargerClear(slot, render_target, operations, start_tiles,
                                  end_tiles)) {
        // Only the rest is left to materialize.
        covered = false;
      }
    }
    if (defer_clear) {
      if (slot == 0) {
        // The pass opens on the clear (or the draw overwrites) instead of a
        // materialize, which would have invalidated the cached stencil.
        InvalidateMsaaStencilCache(
            static_cast<MetalRenderTarget*>(render_target)->msaa_texture(),
            kMsaaStencilClearLoad);
      }
      PendingClearLoad& pending = pending_clear_load_[slot];
      pending.valid = true;
      pending.is_overwrite = defer_is_overwrite;
      pending.clear_stencil_zero =
          defer_is_overwrite && defer_clear_stencil_zero;
      pending.preserve_outside =
          defer_is_overwrite && !safe_clear_load_texture;
      pending.attachment = attachment;
      pending.start_tiles = start_tiles;
      pending.end_tiles = end_tiles;
      for (uint32_t c = 0; c < 4; ++c) {
        pending.color[c] = defer_value.color[c];
      }
      pending.depth = defer_value.depth;
      pending.stencil = defer_value.stencil;
      (void)defer_lo;
      (void)defer_hi;
      pending.operations.assign(operations.begin() + ptrdiff_t(defer_op_begin),
                                operations.end());
      // BeginFrameEncoder checks HasAnyPendingPassLoad() and closes any open
      // encoder cleanly via EndRenderPass without forcing an encode-stream
      // Drain().
      memo = {attachment, start_tiles, end_tiles, canonical_authority_.version(),
              true};
      if (!aliased_depth_slot) {
        synced_spans[synced_span_count++] = {slot, start_tiles, end_tiles};
      }
      continue;
    }
    // Check whether the materialize tail is a single contiguous sub-range
    // [mat_start, mat_end) inside [start_tiles, end_tiles) (always true when
    // `covered`, and also true for single-interval partial materializes).
    uint32_t mat_start = start_tiles;
    uint32_t mat_end = end_tiles;
    bool mat_single_range = false;
    if (materialize_first < operations.size() && end_tiles > start_tiles &&
        end_tiles <= xenos::kEdramTileCount) {
      mat_start = operations[materialize_first].start_tiles;
      uint32_t mat_cursor = mat_start;
      mat_single_range = (mat_start >= start_tiles);
      for (size_t i = materialize_first;
           i < operations.size() && mat_single_range; ++i) {
        const auto& op = operations[i];
        if (op.kind != MetalEdramAuthorityTracker::SyncKind::
                           kMaterializeFromCanonical ||
            op.attachment != attachment || op.start_tiles != mat_cursor ||
            op.end_tiles <= op.start_tiles || op.end_tiles > end_tiles) {
          mat_single_range = false;
          break;
        }
        mat_cursor = op.end_tiles;
      }
      mat_end = mat_cursor;
    }
    // Defers [mat_start, mat_end) to the first draws of the game's render pass.
    auto begin_in_pass =
        [&](NSUInteger texture_width,
            NSUInteger texture_height) -> PendingInPassMaterialize& {
      const CanonicalRows rows =
          RangeRows(rt_key, mat_start, mat_end, texture_height);
      PendingInPassMaterialize& pm = pending_in_pass_mat_[slot];
      pm.valid = true;
      pm.is_depth = rt_key.is_depth != 0;
      pm.full_cover = covered && safe_clear_load_texture && rows.full_cover &&
                      rows.start == 0 && rows.end == texture_height;
      pm.precise_depth_attachment = 0;
      pm.dst_attachment = attachment;
      pm.start_tiles = mat_start;
      pm.end_tiles = mat_end;
      pm.row_start = rows.start;
      pm.work_height = rows.end;
      pm.tex_width = uint32_t(texture_width);
      pm.tex_height = uint32_t(texture_height);
      return pm;
    };
    // Priority 3 (Wave 2.1 + 1.3 multi-pack + cross-domain/cross-format):
    // Direct host-to-host transfer. Skips pack, canonical_edram_, and
    // host_depth_lane_ completely!
    if (!aliased_depth_slot && mat_single_range &&
        materialize_first >= 1) {
      bool packs_cover_mat = true;
      bool any_cross_domain_or_fmt = false;
      bool other_depth_format = false;
      uint32_t pack_cursor = mat_start;
      std::vector<DirectSourceSpan> direct_spans;
      direct_spans.reserve(materialize_first);
      std::vector<CanonicalMatSpan> split_tile_rests;
      for (size_t i = 0; i < materialize_first; ++i) {
        const auto& op = operations[i];
        if (op.kind != MetalEdramAuthorityTracker::SyncKind::kPackToCanonical ||
            op.start_tiles != pack_cursor || op.end_tiles <= op.start_tiles ||
            op.end_tiles > mat_end) {
          packs_cover_mat = false;
          break;
        }
        RenderTarget* cand = FindCanonicalAttachment(op.attachment);
        if (!DirectTransferCompatible(cand, render_target) ||
            !AddSplitTileRests(op, slot, render_target, split_tile_rests)) {
          packs_cover_mat = false;
          break;
        }
        const RenderTargetKey& ck = cand->key();
        if (ck.is_depth != rt_key.is_depth ||
            (ck.is_depth ? (ck.GetDepthFormat() != rt_key.GetDepthFormat())
                         : (ck.GetColorFormat() != rt_key.GetColorFormat()))) {
          any_cross_domain_or_fmt = true;
          other_depth_format |= ck.is_depth && rt_key.is_depth;
        }
        if (!direct_spans.empty() &&
            direct_spans.back().src_attachment == op.attachment &&
            direct_spans.back().end_tiles == op.start_tiles) {
          direct_spans.back().end_tiles = op.end_tiles;
        } else {
          DirectSourceSpan span;
          span.src_attachment = op.attachment;
          span.start_tiles = op.start_tiles;
          span.end_tiles = op.end_tiles;
          direct_spans.push_back(span);
        }
        pack_cursor = op.end_tiles;
      }
      packs_cover_mat =
          packs_cover_mat && pack_cursor == mat_end && !direct_spans.empty();
      // What colour has written over depth may be read as depth again, and
      // where it's unchanged, the host lane has its precise value (Stage B).
      // The draw may also replace all depth.
      uint32_t direct_lane_mode = 0;
      RenderTarget* precise_depth = nullptr;
      if (packs_cover_mat && rt_key.is_depth && any_cross_domain_or_fmt &&
          !depth_only_overwrite_covered && HostLaneMode(/*materialize=*/true)) {
        std::vector<MetalTwoSourceRecord> records =
            MetalSelectTwoSourceIntersections(two_source_records_, rt_key.key,
                                              mat_start, mat_end);
        if (!records.empty() &&
            (other_depth_format ||
             !MetalTwoSourceRecordsCover(&records, mat_start, mat_end))) {
          packs_cover_mat = false;
        } else if (records.size() == 1 &&
                   CanReadPreciseDepth(records[0], slot, render_target)) {
          direct_lane_mode = HostLaneMode(/*materialize=*/true);
          precise_depth = static_cast<RenderTarget*>(
              const_cast<void*>(records[0].host_source));
        } else if (!records.empty()) {
          if (!command_buffer) {
            command_buffer =
                (__bridge id<MTLCommandBuffer>)
                    command_processor_.PrepareTransferCommandBuffer(
                        uint32_t(MetalTransferSite::kRasterViews));
          }
          size_t refreshed = 0;
          for (const MetalTwoSourceRecord& record : records) {
            refreshed +=
                command_buffer &&
                EncodeLaneRefresh((__bridge const void*)command_buffer, record);
          }
          if (refreshed == records.size()) {
            direct_lane_mode = HostLaneMode(/*materialize=*/true);
          } else if (refreshed) {
            packs_cover_mat = false;
          }
        }
      }
      if (packs_cover_mat) {
        auto* dst_mrt = static_cast<MetalRenderTarget*>(render_target);
        const bool dst_ms = dst_mrt->msaa_texture() != nullptr;
        id<MTLTexture> dst_tex =
            dst_ms ? (__bridge id<MTLTexture>)dst_mrt->msaa_texture()
                   : (__bridge id<MTLTexture>)dst_mrt->texture();
        // Feedback-hazard & VRS guard: never sample any source in-pass if it is
        // bound in another slot of the same render pass or has an unexpanded
        // VRS map (out-of-pass expands VRS before sampling).
        RenderTarget* const* accumulated =
            last_update_accumulated_render_targets();
        bool src_hazard_or_vrs = dst_mrt->active_vrs_map() != nullptr;
        for (const auto& span : direct_spans) {
          if (src_hazard_or_vrs) {
            break;
          }
          RenderTarget* s_rt = FindCanonicalAttachment(span.src_attachment);
          if (!s_rt ||
              static_cast<MetalRenderTarget*>(s_rt)->active_vrs_map() !=
                  nullptr) {
            src_hazard_or_vrs = true;
            break;
          }
          for (uint32_t other = 0; other <= xenos::kMaxColorRenderTargets;
               ++other) {
            if (other != slot &&
                (used[other] == s_rt || accumulated[other] == s_rt)) {
              src_hazard_or_vrs = true;
              break;
            }
          }
        }
        const bool can_inpass =
            !src_hazard_or_vrs && dst_tex != nil &&
            (rt_key.is_depth
                 ? (slot == 0)
                 : (slot != 0 &&
                    !IsCanonicalColorRawViewFormat(rt_key.GetColorFormat())));
        if (can_inpass) {
          const NSUInteger work_h = GetCanonicalRangeTextureHeight(
              rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
              mat_start, mat_end, dst_tex.height, draw_resolution_scale_y());
          bool spans_ok = work_h != 0;
          for (auto& span : direct_spans) {
            if (!spans_ok) {
              break;
            }
            const NSUInteger s_wh = GetCanonicalRangeTextureHeight(
                rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
                span.start_tiles, span.end_tiles, dst_tex.height,
                draw_resolution_scale_y());
            if (!s_wh) {
              spans_ok = false;
              break;
            }
            const NSUInteger s_rs = GetCanonicalRangeTextureRowStart(
                rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
                span.start_tiles, s_wh, dst_tex.height,
                draw_resolution_scale_y());
            span.row_start = uint32_t(s_rs);
            span.work_height = uint32_t(s_wh);
          }
          if (spans_ok) {
            PendingInPassMaterialize& pm =
                begin_in_pass(dst_tex.width, dst_tex.height);
            pm.is_direct = true;
            pm.has_hybrid_canonical = !split_tile_rests.empty();
            pm.hl_mode = direct_lane_mode;
            pm.precise_depth_attachment =
                precise_depth ? GetCanonicalAttachmentId(precise_depth) : 0;
            pm.direct_sources = std::move(direct_spans);
            pm.canonical_spans = std::move(split_tile_rests);
            pm.fallback_operations = std::move(operations);
            memo = {attachment, start_tiles, end_tiles,
                    canonical_authority_.version(), true};
            synced_spans[synced_span_count++] = {slot, start_tiles, end_tiles};
            continue;
          }
        }
        // Out-of-pass direct host-to-host transfer (raw-view color, feedback
        // hazard, VRS source).
        if (!command_buffer) {
          command_buffer = (__bridge id<MTLCommandBuffer>)
              command_processor_.PrepareTransferCommandBuffer(
                  uint32_t(MetalTransferSite::kRasterViews));
        }
        bool all_ok = command_buffer != nil && split_tile_rests.empty();
        for (const auto& span : direct_spans) {
          if (!all_ok) {
            break;
          }
          RenderTarget* src_rt = FindCanonicalAttachment(span.src_attachment);
          all_ok = EncodeDirectHostTransfer(
              (__bridge const void*)command_buffer, src_rt, render_target,
              span.start_tiles, span.end_tiles, direct_lane_mode,
              precise_depth);
        }
        if (all_ok) {
          canonical_authority_.MarkAttachment(attachment, mat_start, mat_end,
                                              ++canonical_authority_order_);
          SetTileClear(mat_start, mat_end, false, 0, 0);
          pack_census_.direct_transfers_outpass += direct_spans.size();
          memo = {attachment, start_tiles, end_tiles,
                  canonical_authority_.version(), true};
          synced_spans[synced_span_count++] = {slot, start_tiles, end_tiles};
          continue;
        }
      }
      // Priority 3b: Hybrid direct + canonical in-pass materialize. When
      // [mat_start, mat_end) mixes live attachment packs with already-canonical
      // tiles (or an incompatible pack), draw every direct-compatible pack
      // straight from its source RT in the render pass without packing it to
      // canonical_edram_, and draw only the remaining sub-ranges from
      // canonical_edram_ in the same pass.
      if (!packs_cover_mat && EnsureCanonicalMaterializePipeline()) {
        auto* dst_mrt = static_cast<MetalRenderTarget*>(render_target);
        const bool dst_ms = dst_mrt->msaa_texture() != nullptr;
        id<MTLTexture> dst_tex =
            dst_ms ? (__bridge id<MTLTexture>)dst_mrt->msaa_texture()
                   : (__bridge id<MTLTexture>)dst_mrt->texture();
        bool dst_hybrid_ok =
            dst_tex != nil && dst_mrt->active_vrs_map() == nullptr;
        if (dst_hybrid_ok && rt_key.is_depth) {
          const uint32_t sc = dst_ms ? dst_mrt->sample_count() : 1u;
          const ShadowDepthPipelines* sp = EnsureShadowDepthPipelines(sc);
          static const bool s_stencil_export_h = MetalSwitchEnabled(
              cvars::metal_stencil_export,
              std::getenv("XE_METAL_STENCIL_EXPORT"));
          const bool need_hl =
              !depth_only_overwrite_covered &&
              HostLaneMode(/*materialize=*/true) != 0u &&
              !MetalSelectTwoSourceIntersections(two_source_records_,
                                                 rt_key.key, mat_start, mat_end)
                   .empty();
          dst_hybrid_ok = slot == 0 && s_stencil_export_h && sp &&
                          sp->mat_depth_sten_range != nullptr && !need_hl;
        } else if (dst_hybrid_ok) {
          const auto cf = rt_key.GetColorFormat();
          dst_hybrid_ok = slot != 0 && IsCanonicalColorFormatSupported(cf) &&
                          !IsCanonicalColorRawViewFormat(cf);
        }
        if (dst_hybrid_ok) {
          RenderTarget* const* accumulated =
              last_update_accumulated_render_targets();
          std::vector<DirectSourceSpan> hyb_direct;
          std::vector<size_t> eager_pack_indices;
          std::vector<size_t> deferred_pack_indices;
          hyb_direct.reserve(materialize_first);
          split_tile_rests.clear();
          for (size_t i = 0; i < materialize_first; ++i) {
            const auto& op = operations[i];
            bool direct_ok =
                op.kind == MetalEdramAuthorityTracker::SyncKind::kPackToCanonical &&
                op.start_tiles >= mat_start && op.end_tiles <= mat_end &&
                op.end_tiles > op.start_tiles;
            RenderTarget* cand =
                direct_ok ? FindCanonicalAttachment(op.attachment) : nullptr;
            if (direct_ok) {
              direct_ok =
                  cand && DirectTransferCompatible(cand, render_target) &&
                  static_cast<MetalRenderTarget*>(cand)->active_vrs_map() ==
                      nullptr;
              for (uint32_t other = 0;
                   other <= xenos::kMaxColorRenderTargets && direct_ok;
                   ++other) {
                if (other != slot &&
                    (used[other] == cand || accumulated[other] == cand)) {
                  direct_ok = false;
                }
              }
            }
            if (direct_ok) {
              const NSUInteger s_wh = GetCanonicalRangeTextureHeight(
                  rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
                  op.start_tiles, op.end_tiles, dst_tex.height,
                  draw_resolution_scale_y());
              if (s_wh && AddSplitTileRests(op, slot, render_target,
                                            split_tile_rests)) {
                const NSUInteger s_rs = GetCanonicalRangeTextureRowStart(
                    rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
                    op.start_tiles, s_wh, dst_tex.height,
                    draw_resolution_scale_y());
                DirectSourceSpan sp{};
                sp.src_attachment = op.attachment;
                sp.start_tiles = op.start_tiles;
                sp.end_tiles = op.end_tiles;
                sp.row_start = uint32_t(s_rs);
                sp.work_height = uint32_t(s_wh);
                hyb_direct.push_back(sp);
                deferred_pack_indices.push_back(i);
                continue;
              }
            }
            eager_pack_indices.push_back(i);
          }
          if (!hyb_direct.empty()) {
            std::sort(hyb_direct.begin(), hyb_direct.end(),
                      [](const DirectSourceSpan& a, const DirectSourceSpan& b) {
                        return a.start_tiles < b.start_tiles;
                      });
            bool spans_ok = true;
            std::vector<CanonicalMatSpan> hyb_canon;
            uint32_t cur = mat_start;
            for (const auto& sp : hyb_direct) {
              if (sp.start_tiles < cur) {
                spans_ok = false;
                break;
              }
              if (sp.start_tiles > cur) {
                const NSUInteger c_wh = GetCanonicalRangeTextureHeight(
                    rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples), cur,
                    sp.start_tiles, dst_tex.height, draw_resolution_scale_y());
                if (!c_wh) {
                  spans_ok = false;
                  break;
                }
                const NSUInteger c_rs = GetCanonicalRangeTextureRowStart(
                    rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples), cur,
                    c_wh, dst_tex.height, draw_resolution_scale_y());
                hyb_canon.push_back(
                    {cur, sp.start_tiles, uint32_t(c_rs), uint32_t(c_wh)});
              }
              cur = sp.end_tiles;
            }
            if (spans_ok && cur < mat_end) {
              const NSUInteger c_wh = GetCanonicalRangeTextureHeight(
                  rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples), cur,
                  mat_end, dst_tex.height, draw_resolution_scale_y());
              if (!c_wh) {
                spans_ok = false;
              } else {
                const NSUInteger c_rs = GetCanonicalRangeTextureRowStart(
                    rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples), cur,
                    c_wh, dst_tex.height, draw_resolution_scale_y());
                hyb_canon.push_back(
                    {cur, mat_end, uint32_t(c_rs), uint32_t(c_wh)});
              }
            }
            const NSUInteger work_h = GetCanonicalRangeTextureHeight(
                rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
                mat_start, mat_end, dst_tex.height, draw_resolution_scale_y());
            if (spans_ok && work_h) {
              PackBatch pack_batch(*this);
              for (size_t idx : eager_pack_indices) {
                if (!command_buffer) {
                  command_buffer = (__bridge id<MTLCommandBuffer>)
                      command_processor_.PrepareTransferCommandBuffer(
                          uint32_t(MetalTransferSite::kRasterViews));
                }
                if (!command_buffer ||
                    !EncodeCanonicalAuthorityOperation(
                        (__bridge const void*)command_buffer,
                        operations[idx])) {
                  canonical_authority_.ResetUnknown();
                  ResetTileClears();
                  return false;
                }
              }
              EndPackBatchEncoder();
              for (const auto& csp : hyb_canon) {
                if (HasLazyCanonicalClears(csp.start_tiles, csp.end_tiles)) {
                  if (!command_buffer) {
                    command_buffer = (__bridge id<MTLCommandBuffer>)
                        command_processor_.PrepareTransferCommandBuffer(
                            uint32_t(MetalTransferSite::kRasterViews));
                  }
                  if (!command_buffer ||
                      !FlushLazyCanonicalClears(
                          (__bridge const void*)command_buffer, csp.start_tiles,
                          csp.end_tiles)) {
                    canonical_authority_.ResetUnknown();
                    ResetTileClears();
                    return false;
                  }
                }
              }
              PendingInPassMaterialize& pm =
                  begin_in_pass(dst_tex.width, dst_tex.height);
              pm.is_direct = true;
              hyb_canon.insert(hyb_canon.end(), split_tile_rests.begin(),
                               split_tile_rests.end());
              pm.has_hybrid_canonical = !hyb_canon.empty();
              pm.hl_mode = 0;
              pm.direct_sources = std::move(hyb_direct);
              pm.canonical_spans = std::move(hyb_canon);
              pm.fallback_operations.clear();
              for (size_t idx : deferred_pack_indices) {
                pm.fallback_operations.push_back(operations[idx]);
              }
              for (size_t i = materialize_first; i < operations.size(); ++i) {
                pm.fallback_operations.push_back(operations[i]);
              }
              if (MetalCommandProcessor::PassCensusEnabled()) {
                for (const auto& csp : pm.canonical_spans) {
                  NoteMaterializeFate(slot, attachment, csp.start_tiles,
                                      csp.end_tiles);
                }
              }
              memo = {attachment, start_tiles, end_tiles,
                      canonical_authority_.version(), true};
              synced_spans[synced_span_count++] = {slot, start_tiles,
                                                   end_tiles};
              continue;
            }
          }
        }
      }
    }
    // Priority 4 (Wave 2.2): In-pass canonical fragment materialize. Packs (if
    // any) encode first, then the materialize itself runs as Draw 0 inside the
    // game's render pass. Supports both full-span (`covered`) and
    // single-interval partial sub-ranges (as well as 1x ShaderWrite
    // non-raw-view color targets).
    if (!aliased_depth_slot && mat_single_range) {
      auto* dst_mrt = static_cast<MetalRenderTarget*>(render_target);
      const bool dst_ms = dst_mrt->msaa_texture() != nullptr;
      id<MTLTexture> dst_tex =
          dst_ms ? (__bridge id<MTLTexture>)dst_mrt->msaa_texture()
                 : (__bridge id<MTLTexture>)dst_mrt->texture();
      bool canon_inpass_ok = false;
      uint32_t canon_hl_mode = 0;
      std::vector<MetalTwoSourceRecord> two_source_for_inpass;
      if (dst_tex != nil && EnsureCanonicalMaterializePipeline()) {
        if (rt_key.is_depth && slot == 0) {
          const uint32_t sc = dst_ms ? dst_mrt->sample_count() : 1u;
          const ShadowDepthPipelines* sp = EnsureShadowDepthPipelines(sc);
          static const bool s_stencil_export_enabled = MetalSwitchEnabled(
              cvars::metal_stencil_export,
              std::getenv("XE_METAL_STENCIL_EXPORT"));
          const bool stencil_export =
              s_stencil_export_enabled &&
              sp && sp->mat_depth_sten_range != nullptr;
          if (stencil_export) {
            two_source_for_inpass = MetalSelectTwoSourceIntersections(
                two_source_records_, rt_key.key, mat_start, mat_end);
            if (HostLaneMode(/*materialize=*/true) == 0u ||
                depth_only_overwrite_covered) {
              two_source_for_inpass.clear();
            }
            if (two_source_for_inpass.empty()) {
              canon_inpass_ok = true;
              canon_hl_mode = 0;
            } else if (two_source_for_inpass.size() == 1 &&
                       two_source_for_inpass[0].start_tiles <= mat_start &&
                       two_source_for_inpass[0].end_tiles >= mat_end) {
              canon_inpass_ok = true;
              canon_hl_mode = HostLaneMode(/*materialize=*/true);
            }
          }
        } else if (!rt_key.is_depth && slot != 0) {
          const auto cf = rt_key.GetColorFormat();
          if (IsCanonicalColorFormatSupported(cf) &&
              !IsCanonicalColorRawViewFormat(cf)) {
            canon_inpass_ok = true;
          }
        }
      }
      if (canon_inpass_ok) {
        const NSUInteger work_h = GetCanonicalRangeTextureHeight(
            rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
            mat_start, mat_end, dst_tex.height, draw_resolution_scale_y());
        if (work_h) {
          // Encode any preceding packs first.
          PackBatch pack_batch(*this);
          for (size_t i = 0; i < materialize_first; ++i) {
            if (!command_buffer) {
              command_buffer = (__bridge id<MTLCommandBuffer>)
                  command_processor_.PrepareTransferCommandBuffer(
                      uint32_t(MetalTransferSite::kRasterViews));
            }
            if (!command_buffer ||
                !EncodeCanonicalAuthorityOperation(
                    (__bridge const void*)command_buffer, operations[i])) {
              canonical_authority_.ResetUnknown();
              ResetTileClears();
              return false;
            }
          }
          EndPackBatchEncoder();
          // Flush any lazy canonical clears on [mat_start, mat_end).
          if (HasLazyCanonicalClears(mat_start, mat_end)) {
            if (!command_buffer) {
              command_buffer = (__bridge id<MTLCommandBuffer>)
                  command_processor_.PrepareTransferCommandBuffer(
                      uint32_t(MetalTransferSite::kRasterViews));
            }
            if (!command_buffer ||
                !FlushLazyCanonicalClears((__bridge const void*)command_buffer,
                                          mat_start, mat_end)) {
              canonical_authority_.ResetUnknown();
              ResetTileClears();
              return false;
            }
          }
          // Refresh Stage B host lane if a single two-source record needs it.
          // Skip when this draw provably overwrites depth across the whole
          // span (depth_only_overwrite_covered), since host float32 depth will
          // be replaced immediately.
          if (depth_only_overwrite_covered) {
            canon_hl_mode = 0u;
          }
          if (canon_hl_mode != 0u && !two_source_for_inpass.empty()) {
            const MetalTwoSourceRecord& ts = two_source_for_inpass[0];
            if (!LaneOwnedBy(ts.host_source, ts.start_tiles, ts.end_tiles)) {
              if (!command_buffer) {
                command_buffer = (__bridge id<MTLCommandBuffer>)
                    command_processor_.PrepareTransferCommandBuffer(
                        uint32_t(MetalTransferSite::kRasterViews));
              }
              if (!command_buffer ||
                  !EncodeLaneRefresh((__bridge const void*)command_buffer,
                                     ts)) {
                canon_hl_mode = 0u;
              }
            }
          }
          PendingInPassMaterialize& pm =
              begin_in_pass(dst_tex.width, dst_tex.height);
          pm.is_direct = false;
          pm.has_hybrid_canonical = false;
          pm.direct_sources.clear();
          pm.canonical_spans.clear();
          pm.hl_mode = canon_hl_mode;
          pm.fallback_operations.assign(
              operations.begin() + ptrdiff_t(materialize_first),
              operations.end());
          if (MetalCommandProcessor::PassCensusEnabled()) {
            NoteMaterializeFate(slot, attachment, mat_start, mat_end);
          }
          memo = {attachment, start_tiles, end_tiles,
                  canonical_authority_.version(), true};
          synced_spans[synced_span_count++] = {slot, start_tiles, end_tiles};
          continue;
        }
      }
    }
    if (pending_clear_load_[slot].valid) {
      // What is materialized now must not be cleared when the pass opens.
      if (!command_buffer) {
        command_buffer = (__bridge id<MTLCommandBuffer>)
                             command_processor_.PrepareTransferCommandBuffer(
                                 uint32_t(MetalTransferSite::kRasterViews));
      }
      if (!FlushPendingClearLoad(slot, (__bridge const void*)command_buffer)) {
        return false;
      }
    }
    PackBatch pack_batch(*this);
    for (const auto& operation : operations) {
      if (MetalCommandProcessor::PassCensusEnabled() &&
          operation.kind == MetalEdramAuthorityTracker::SyncKind::
                                kMaterializeFromCanonical &&
          operation.attachment == attachment) {
        NoteMaterializeFate(slot, attachment, operation.start_tiles,
                            operation.end_tiles);
      }
      if (!command_buffer) {
        command_buffer = (__bridge id<MTLCommandBuffer>)
            command_processor_.PrepareTransferCommandBuffer(uint32_t(MetalTransferSite::kRasterViews));
      }
      if (!command_buffer || !EncodeCanonicalAuthorityOperation(
                                 (__bridge const void*)command_buffer,
                                 operation)) {
        XELOGE(
            "MetalRenderTargetCache: canonical authority operation failed "
            "for attachment {:016X}, tiles [{},{})",
            operation.attachment, operation.start_tiles,
            operation.end_tiles);
        // The scheduler has already advanced optimistically. Forget all
        // authority rather than claiming a conversion that wasn't encoded.
        canonical_authority_.ResetUnknown();
        ResetTileClears();
        return false;
      }
    }
    memo = {attachment, start_tiles, end_tiles, canonical_authority_.version(),
            true};
    if (!aliased_depth_slot) {
      synced_spans[synced_span_count++] = {slot, start_tiles, end_tiles};
    }
  }
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    raster_sync_memo_[slot].right =
        std::min(raster_sync_memo_[slot].right, synced_right[slot]);
  }
  // Refresh memo versions across pairwise-disjoint synced slots so Draw 2 of
  // a multi-slot pass hits every slot's memo in O(1) instead of rescanning
  // canonical_authority_.tiles_ because a sibling slot bumped version_.
  if (synced_span_count > 1 &&
      canonical_authority_.version() != pre_sync_version) {
    bool disjoint = true;
    for (uint32_t i = 0; i < synced_span_count && disjoint; ++i) {
      if (synced_spans[i].end_tiles > xenos::kEdramTileCount) {
        disjoint = false;
        break;
      }
      for (uint32_t j = i + 1; j < synced_span_count; ++j) {
        if (synced_spans[i].start_tiles < synced_spans[j].end_tiles &&
            synced_spans[j].start_tiles < synced_spans[i].end_tiles) {
          disjoint = false;
          break;
        }
      }
    }
    if (disjoint) {
      const uint64_t final_version = canonical_authority_.version();
      for (uint32_t i = 0; i < synced_span_count; ++i) {
        raster_sync_memo_[synced_spans[i].slot].version = final_version;
      }
    }
  }
  draw_stencil_clear_zero_ = ((draw_overwrite_slots_ >> 6u) & 1u) != 0u;
  if (draw_stencil_clear_zero_) {
    for (uint32_t i = 0; i < 4; ++i) {
      draw_stencil_clear_rect_[i] = draw_overwrite_rect_[i];
    }
  }
  draw_uniform_clear_slots_ =
      ((draw_overwrite_slots_ >> 7u) & 1u) ? (draw_overwrite_slots_ & 0x3Fu) : 0u;
  if (draw_uniform_clear_slots_) {
    for (uint32_t i = 0; i < 4; ++i) {
      draw_uniform_clear_rect_[i] = draw_overwrite_rect_[i];
    }
  }
  draw_overwrite_slots_ = 0;
  return true;
}

bool MetalRenderTargetCache::PrepareCanonicalEdramForReadback() {
  FlushAliasedDepthMerge();
  if (!sample_edram_raster_enabled_) {
    return true;
  }
  if (HasAnyPendingPassLoad()) {
    id<MTLCommandBuffer> flush_cb = (__bridge id<MTLCommandBuffer>)
        command_processor_.PrepareTransferCommandBuffer(
            uint32_t(MetalTransferSite::kCanonicalReadback));
    if (!FlushAllPendingPassLoads((__bridge const void*)flush_cb)) {
      return false;
    }
  }
  auto operations = canonical_authority_.SynchronizeCanonical(
      0, xenos::kEdramTileCount, ++canonical_authority_order_);
  const bool has_lazy = HasLazyCanonicalClears(0, xenos::kEdramTileCount);
  if (operations.empty() && !has_lazy) {
    return true;
  }
  sync_requester_ = CanonicalSyncRequester::kReadback;
  id<MTLCommandBuffer> command_buffer = (__bridge id<MTLCommandBuffer>)
      command_processor_.PrepareTransferCommandBuffer(uint32_t(MetalTransferSite::kCanonicalReadback));
  if (!command_buffer) {
    canonical_authority_.ResetUnknown();
    ResetTileClears();
    return false;
  }
  if (has_lazy &&
      !FlushLazyCanonicalClears((__bridge const void*)command_buffer, 0,
                                xenos::kEdramTileCount)) {
    canonical_authority_.ResetUnknown();
    ResetTileClears();
    return false;
  }
  PackBatch pack_batch(*this);
  for (const auto& operation : operations) {
    if (!EncodeCanonicalAuthorityOperation(
            (__bridge const void*)command_buffer, operation)) {
      XELOGE(
          "MetalRenderTargetCache: canonical readback pack failed for "
          "attachment {:016X}, tiles [{},{})",
          operation.attachment, operation.start_tiles, operation.end_tiles);
      canonical_authority_.ResetUnknown();
      ResetTileClears();
      return false;
    }
  }
  return true;
}

bool MetalRenderTargetCache::PrepareCanonicalEdramForResolve(
    uint32_t span_base, uint32_t row_length_used, uint32_t rows,
    uint32_t span_pitch) {
  if (!sample_edram_raster_enabled_ || !row_length_used || !rows) {
    return true;
  }
  id<MTLCommandBuffer> command_buffer = nil;
  if (HasAnyPendingPassLoad()) {
    command_buffer = (__bridge id<MTLCommandBuffer>)
        command_processor_.PrepareTransferCommandBuffer(
            uint32_t(MetalTransferSite::kCanonicalResolve));
    if (!FlushAllPendingPassLoads((__bridge const void*)command_buffer)) {
      return false;
    }
  }
  auto synchronize = [&](uint32_t start, uint32_t end) {
    auto operations = canonical_authority_.SynchronizeCanonical(
        start, end, ++canonical_authority_order_);
    sync_requester_ = CanonicalSyncRequester::kResolve;
    PackBatch pack_batch(*this);
    for (const auto& operation : operations) {
      if (!command_buffer) {
        command_buffer = (__bridge id<MTLCommandBuffer>)
            command_processor_.PrepareTransferCommandBuffer(uint32_t(MetalTransferSite::kCanonicalResolve));
      }
      if (!command_buffer || !EncodeCanonicalAuthorityOperation(
                                 (__bridge const void*)command_buffer,
                                 operation)) {
        XELOGE(
            "MetalRenderTargetCache: canonical resolve pack failed for "
            "attachment {:016X}, tiles [{},{})",
            operation.attachment, operation.start_tiles,
            operation.end_tiles);
        canonical_authority_.ResetUnknown();
        ResetTileClears();
        return false;
      }
    }
    EndPackBatchEncoder();
    if (HasLazyCanonicalClears(start, end)) {
      if (!command_buffer) {
        command_buffer = (__bridge id<MTLCommandBuffer>)
            command_processor_.PrepareTransferCommandBuffer(uint32_t(MetalTransferSite::kCanonicalResolve));
      }
      if (!command_buffer ||
          !FlushLazyCanonicalClears((__bridge const void*)command_buffer, start,
                                    end)) {
        canonical_authority_.ResetUnknown();
        ResetTileClears();
        return false;
      }
    }
    return true;
  };
  // A full-width span (every row covers its whole pitch) is one contiguous
  // tile interval, so synchronize it at once: the tracker then emits one pack
  // per source run instead of one per row (a 48-row resolve issued 48 packs,
  // each dispatching every row above its range), and the command processor
  // walks the tracker once instead of once per row. The packed tile set is
  // identical. XE_METAL_RESOLVE_SPAN_COALESCE=0 restores per-row sync.
  static const bool s_coalesce =
      MetalSwitchEnabled(cvars::metal_resolve_span_coalesce,
                         std::getenv("XE_METAL_RESOLVE_SPAN_COALESCE"));
  if (s_coalesce && row_length_used == span_pitch) {
    uint64_t total = std::min<uint64_t>(uint64_t(rows) * span_pitch,
                                        xenos::kEdramTileCount);
    uint32_t start = span_base & (xenos::kEdramTileCount - 1u);
    uint32_t first_length =
        uint32_t(std::min<uint64_t>(total, xenos::kEdramTileCount - start));
    if (!synchronize(start, start + first_length)) {
      return false;
    }
    if (first_length < total &&
        !synchronize(0u, uint32_t(total - first_length))) {
      return false;
    }
    return true;
  }
  if (s_coalesce && rows >= 4u &&
      row_length_used < span_pitch) {
    // Sub-width vertical strip resolves (e.g. USF4 192x720 out of pitch=7)
    // otherwise issue 45-90 separate 1-row pack compute encoders per resolve.
    // SynchronizeCanonical only flushes dirty attachment tiles to canonical
    // without invalidating attachments, so coalescing the non-wrapping
    // bounding interval is bit-exact and replaces 45-90 encoders with 1.
    const uint32_t start = span_base & (xenos::kEdramTileCount - 1u);
    const uint64_t bound_len =
        uint64_t(rows - 1u) * span_pitch + row_length_used;
    if (bound_len <= xenos::kEdramTileCount - start) {
      return synchronize(start, start + uint32_t(bound_len));
    }
  }
  for (uint32_t row = 0; row < rows; ++row) {
    uint32_t start =
        (span_base + row * span_pitch) & (xenos::kEdramTileCount - 1u);
    uint32_t first_length =
        std::min(row_length_used, xenos::kEdramTileCount - start);
    if (!synchronize(start, start + first_length)) {
      return false;
    }
    if (first_length < row_length_used &&
        !synchronize(0u, row_length_used - first_length)) {
      return false;
    }
  }
  return true;
}

void MetalRenderTargetCache::MarkCurrentRasterTargetsWritten(
    uint32_t color_write_mask, bool depth_or_stencil_written,
    uint32_t host_y0, uint32_t host_y1, uint32_t host_x0,
    bool half_pixel_offset_fill_draw, bool half_pixel_offset_clears_origin,
    bool half_tile_x_hpo_fill, bool stencil_written) {
  if (!sample_edram_raster_enabled_) {
    return;
  }
  const bool census = MetalCommandProcessor::PassCensusEnabled();
  static const bool s_mark_skip =
      MetalSwitchEnabled(cvars::metal_raster_mark_skip,
                         std::getenv("XE_METAL_RASTER_MARK_SKIP"));
  const bool scaled =
      draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1;
  const uint8_t hpo_flags =
      scaled ? uint8_t((half_pixel_offset_fill_draw ? 1u : 0u) |
                       (half_pixel_offset_clears_origin ? 2u : 0u) |
                       (half_tile_x_hpo_fill ? 4u : 0u))
             : 0u;
  const uint64_t pre_mark_version = canonical_authority_.version();
  const bool stencil_clear_zero = draw_stencil_clear_zero_;
  draw_stencil_clear_zero_ = false;
  const uint32_t uniform_clear_slots = draw_uniform_clear_slots_;
  draw_uniform_clear_slots_ = 0;
  const bool fills_left = draw_filled_edges_ & 1u,
             fills_top = draw_filled_edges_ & 2u;
  draw_filled_edges_ = 0;
  if (stencil_clear_zero || uniform_clear_slots || fills_left || fills_top) {
    mark_fast_memo_.valid = false;
  }
  if (!census && s_mark_skip && !stencil_clear_zero && !uniform_clear_slots &&
      mark_fast_memo_.valid &&
      mark_fast_memo_.authority_version == pre_mark_version &&
      mark_fast_memo_.rt_update_generation == rt_update_generation_ &&
      mark_fast_memo_.color_write_mask == color_write_mask &&
      mark_fast_memo_.depth_or_stencil_written == depth_or_stencil_written &&
      mark_fast_memo_.stencil_written == stencil_written &&
      mark_fast_memo_.host_y0 == host_y0 &&
      mark_fast_memo_.host_y1 == host_y1 &&
      (!scaled || (mark_fast_memo_.host_x0 == host_x0 &&
                   mark_fast_memo_.hpo_flags == hpo_flags))) {
    ++pack_census_.mark_calls;
    return;
  }
  RenderTarget* const* used = last_update_used_render_targets();
  const uint32_t* lengths = last_update_used_render_target_lengths_tiles();
  const uint32_t* starts = last_update_used_render_target_starts_tiles();
  struct WrittenSlotSpan {
    uint32_t slot;
    uint64_t attachment;
    uint32_t start_tiles;
    uint32_t end_tiles;
  } written_spans[1 + xenos::kMaxColorRenderTargets];
  uint32_t written_span_count = 0;
  bool any_claimed = false;
  ++pack_census_.mark_calls;
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    bool written = slot == 0 ? depth_or_stencil_written
                             : (color_write_mask &
                                (uint32_t(0xFu) << ((slot - 1u) * 4u))) != 0;
    RenderTarget* render_target = used[slot];
    if (!written || !render_target || !lengths[slot]) {
      continue;
    }
    // The used span may start past the base (window offset in the EDRAM
    // bases); draw rows are still counted from the base (texture row 0).
    const uint32_t rt_base_tiles = render_target->key().base_tiles;
    uint32_t start_tiles = rt_base_tiles + starts[slot];
    uint32_t end_tiles = start_tiles + lengths[slot];
    const uint64_t attachment = GetCanonicalAttachmentId(render_target);
    if (claimed_tiles_[slot].valid) {
      if (scaled) {
        static_cast<MetalRenderTarget*>(render_target)
            ->UpdateHalfPixelOffsetFillAxes(
                host_x0 == 0 || fills_left, host_y0 == 0 || fills_top,
                half_pixel_offset_fill_draw, half_pixel_offset_clears_origin,
                slot > 0 && half_tile_x_hpo_fill);
      }
      MarkClaimedTilesWritten(slot, render_target->key(),
                              ((uniform_clear_slots >> slot) & 1u) != 0,
                              stencil_clear_zero, stencil_written);
      raster_mark_memo_[slot].valid = false;
      any_claimed = true;
      continue;
    }
    // Tile rows covered by the draw's host scissor rows (whole rows). The
    // raster views are real MSAA textures at PIXEL size (the scissor is in
    // host pixels), and an EDRAM tile is 80x16 samples: 16 pixel rows at 1x,
    // 8 at 2x and 4x (the same convention as RenderTargetKey::GetWidth for
    // the tile width), times the draw resolution scale. An unknown extent
    // (host_y1 == UINT32_MAX) covers everything.
    const uint32_t pitch = render_target->key().GetPitchTiles();
    auto [d0, d1] = HostRowTiles(render_target->key(), host_y0, host_y1,
                                 end_tiles);
    // The range may continue past the last tile, at tile 0: the tracker
    // wraps it.
    d0 = std::max(d0, start_tiles);
    d1 = std::min(d1, end_tiles);
    // Draw-row marking (2026-10-04 introduced for USF4, DEFAULT ON
    // 2026-10-18; metal_mark_draw_rows, XE_METAL_MARK_DRAW_ROWS=0/1): only the
    // draw-covered tile rows become host-authoritative, so a later pack to
    // canonical (before a resolve, or when another attachment takes a tile)
    // moves the rows a draw could have written instead of the whole bound
    // target. Tiles outside the draw's rows keep their previous state:
    // canonical and clean for this attachment (materialized at bind) or
    // already host-authoritative from an earlier draw. F.E.A.R.: resolve packs
    // 272 -> 220 a frame, the census's redundant pack tiles 15% -> 0.
    static const bool s_mark_draw_rows = MetalSwitchEnabled(
        cvars::metal_mark_draw_rows, std::getenv("XE_METAL_MARK_DRAW_ROWS"));
    const uint32_t mark_start = s_mark_draw_rows ? d0 : start_tiles;
    const uint32_t mark_end = s_mark_draw_rows ? d1 : end_tiles;
    if (mark_end <= mark_start) {
      continue;
    }
    if (scaled) {
      static_cast<MetalRenderTarget*>(render_target)
          ->UpdateHalfPixelOffsetFillAxes(
              host_x0 == 0 || fills_left, host_y0 == 0 || fills_top,
              half_pixel_offset_fill_draw, half_pixel_offset_clears_origin,
              slot > 0 && half_tile_x_hpo_fill);
    }
    RasterSyncMemo& memo = raster_mark_memo_[slot];
    ++pack_census_.mark_slots;
    bool cleared_stencil_to_zero = false;
    if (slot == 0u && stencil_clear_zero) {
      const RenderTargetKey& rt_key = render_target->key();
      const uint32_t rt_width = rt_key.GetWidth();
      const uint32_t tile_height =
          xenos::kEdramTileHeightSamples >>
          uint32_t(rt_key.msaa_samples >= xenos::MsaaSamples::k2X);
      if (pitch && mark_start >= rt_base_tiles) {
        const float y0 =
            float((mark_start - rt_base_tiles) / pitch * tile_height);
        const float y1 = float(
            (mark_end - rt_base_tiles + pitch - 1u) / pitch * tile_height);
        cleared_stencil_to_zero =
            draw_stencil_clear_rect_[0] <= 0.0f &&
            draw_stencil_clear_rect_[2] >= float(rt_width) &&
            draw_stencil_clear_rect_[1] <= y0 &&
            draw_stencil_clear_rect_[3] >= y1;
      }
    }
    bool is_uniform_clear_draw = false;
    const bool slot_uniform_bit =
        slot == 0u ? ((uniform_clear_slots & ((1u << 0u) | (1u << 5u))) != 0u)
                   : (((uniform_clear_slots >> slot) & 1u) != 0u);
    if (slot_uniform_bit) {
      const RenderTargetKey& rt_key = render_target->key();
      const uint32_t rt_width = rt_key.GetWidth();
      const uint32_t tile_height =
          xenos::kEdramTileHeightSamples >>
          uint32_t(rt_key.msaa_samples >= xenos::MsaaSamples::k2X);
      if (pitch && mark_start >= rt_base_tiles) {
        const float y0 =
            float((mark_start - rt_base_tiles) / pitch * tile_height);
        const float y1 = float(
            (mark_end - rt_base_tiles + pitch - 1u) / pitch * tile_height);
        is_uniform_clear_draw =
            draw_uniform_clear_rect_[0] <= 0.0f &&
            draw_uniform_clear_rect_[2] >= float(rt_width) &&
            draw_uniform_clear_rect_[1] <= y0 &&
            draw_uniform_clear_rect_[3] >= y1;
      }
    }
    const bool may_dirty_stencil =
        (slot > 0) || (stencil_written && !cleared_stencil_to_zero);
    if (s_mark_skip && !cleared_stencil_to_zero && !is_uniform_clear_draw &&
        memo.valid &&
        memo.attachment == attachment &&
        memo.start_tiles == mark_start && memo.end_tiles == mark_end &&
        memo.version == canonical_authority_.version() &&
        (!may_dirty_stencil || memo.stencil_marked)) {
      SetTileUniformClear(mark_start, mark_end, false);
      ++pack_census_.mark_memo_hits;
      continue;
    }
    const bool prev_stencil_marked =
        !cleared_stencil_to_zero &&
        memo.valid && memo.attachment == attachment &&
        memo.start_tiles == mark_start && memo.end_tiles == mark_end &&
        memo.version == canonical_authority_.version() && memo.stencil_marked;
    pack_census_.mark_tiles += mark_end - mark_start;
    canonical_authority_.MarkAttachment(attachment, mark_start, mark_end,
                                        ++canonical_authority_order_,
                                        /*keep_split=*/true);
    SetTileClear(mark_start, mark_end, false, 0, 0);
    SetTileUniformClear(mark_start, mark_end, is_uniform_clear_draw);
    if (cleared_stencil_to_zero) {
      SetTileStencilNonZero(mark_start, mark_end, false);
    } else if (may_dirty_stencil) {
      SetTileStencilNonZero(mark_start, mark_end, true);
    }
    if (census) {
      // Census: a lower bound on pack redundancy. Behind the memo: a draw
      // whose slot memo matched re-dirtied the same tiles, and the walk
      // itself (every tile of every bound target, every draw) was ~10% of
      // the command-processor thread in the attribution runs of GTA IV and
      // Burnout, inflating the very cost they measure (2026-10-17 samples).
      // The pack clears a tile's dirty bit through SynchronizeCanonical,
      // which bumps the authority version and so misses the memo.
      std::vector<uint8_t>& dirty = pack_dirty_tiles_[attachment];
      if (dirty.size() != xenos::kEdramTileCount) {
        dirty.assign(xenos::kEdramTileCount, 1);
      }
      for (uint32_t t = d0; t < d1; ++t) {
        dirty[t & (xenos::kEdramTileCount - 1)] = 1;
      }
      for (uint32_t t = mark_start; t < mark_end; ++t) {
        census_clear_tiles_[t & (xenos::kEdramTileCount - 1)] = 0;
      }
    }
    memo = {attachment, mark_start, mark_end, canonical_authority_.version(),
            true, may_dirty_stencil || prev_stencil_marked};
    written_spans[written_span_count++] = {slot, attachment, mark_start,
                                           mark_end};
  }
  // When MarkAttachment transitioned tiles from kCanonical(clean=A) to
  // kAttachment(auth=A) on pairwise-disjoint slots, neither slot invalidated
  // the other's raster sync memo (or its own). Advance matching memo versions
  // so the next draw hits O(1) memo skip instead of rescanning tiles_.
  if (written_span_count > 0 &&
      canonical_authority_.version() != pre_mark_version) {
    bool disjoint = true;
    for (uint32_t i = 0; i < written_span_count && disjoint; ++i) {
      if (written_spans[i].end_tiles > xenos::kEdramTileCount) {
        disjoint = false;
        break;
      }
      for (uint32_t j = i + 1; j < written_span_count; ++j) {
        if (written_spans[i].start_tiles < written_spans[j].end_tiles &&
            written_spans[j].start_tiles < written_spans[i].end_tiles) {
          disjoint = false;
          break;
        }
      }
    }
    if (disjoint) {
      const uint64_t final_version = canonical_authority_.version();
      for (uint32_t i = 0; i < written_span_count; ++i) {
        raster_mark_memo_[written_spans[i].slot].version = final_version;
      }
      for (uint32_t s = 0; s <= xenos::kMaxColorRenderTargets; ++s) {
        RasterSyncMemo& sm = raster_sync_memo_[s];
        if (!sm.valid || sm.version != pre_mark_version) {
          continue;
        }
        bool compatible = true;
        for (uint32_t i = 0; i < written_span_count; ++i) {
          const WrittenSlotSpan& w = written_spans[i];
          if (w.start_tiles < sm.end_tiles && sm.start_tiles < w.end_tiles) {
            if (w.attachment != sm.attachment) {
              compatible = false;
              break;
            }
          }
        }
        if (compatible) {
          sm.version = final_version;
        }
      }
    }
  }
  if (!census && s_mark_skip && !any_claimed) {
    mark_fast_memo_.valid = true;
    mark_fast_memo_.authority_version = canonical_authority_.version();
    mark_fast_memo_.rt_update_generation = rt_update_generation_;
    mark_fast_memo_.color_write_mask = color_write_mask;
    mark_fast_memo_.depth_or_stencil_written = depth_or_stencil_written;
    mark_fast_memo_.stencil_written = stencil_written;
    mark_fast_memo_.host_y0 = host_y0;
    mark_fast_memo_.host_y1 = host_y1;
    mark_fast_memo_.host_x0 = host_x0;
    mark_fast_memo_.hpo_flags = hpo_flags;
  }
}

uint64_t MetalRenderTargetCache::current_attachment_key() const {
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  uint64_t key = 0;
  for (uint32_t i = 0; i <= xenos::kMaxColorRenderTargets; ++i) {
    key = key * 1000003u ^
          (accumulated[i] ? uint64_t(accumulated[i]->key().key) + 1 : 0);
  }
  return key;
}

uint32_t MetalRenderTargetCache::current_msaa_samples() const {
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  uint32_t samples = 1;
  for (uint32_t i = 0; i <= xenos::kMaxColorRenderTargets; ++i) {
    if (accumulated[i]) {
      samples = std::max(
          samples, 1u << uint32_t(accumulated[i]->key().msaa_samples));
    }
  }
  return samples;
}

void MetalRenderTargetCache::NoteRasterPairs(
    uint64_t dest,
    const std::vector<MetalEdramAuthorityTracker::SyncOperation>& operations) {
  if (census_last_packer_.size() != xenos::kEdramTileCount) {
    census_last_packer_.assign(xenos::kEdramTileCount, 0);
  }
  for (const auto& op : operations) {
    const uint32_t start = std::min(op.start_tiles, xenos::kEdramTileCount);
    const uint32_t end = std::min(op.end_tiles, xenos::kEdramTileCount);
    if (end <= start) {
      continue;
    }
    if (op.kind ==
        MetalEdramAuthorityTracker::SyncKind::kMaterializeFromCanonical) {
      // Split the materialize by the attachment that last packed each run.
      uint32_t t = start;
      while (t < end) {
        const uint64_t source = census_last_packer_[t];
        uint32_t run_end = t + 1;
        while (run_end < end && census_last_packer_[run_end] == source) {
          ++run_end;
        }
        RasterPairCount& c = raster_pair_census_[{dest, source, true}];
        ++c.ops;
        c.tiles += run_end - t;
        t = run_end;
      }
    } else {
      RasterPairCount& c = raster_pair_census_[{dest, op.attachment, false}];
      ++c.ops;
      c.tiles += end - start;
      for (uint32_t t = start; t < end; ++t) {
        census_last_packer_[t] = op.attachment;
      }
    }
  }
}

std::string MetalRenderTargetCache::FormatRasterPairCensus(bool reset) {
  const double frames = double(std::max<uint64_t>(pack_census_.frames, 1));
  std::vector<std::pair<RasterPairKey, RasterPairCount>> rows(
      raster_pair_census_.begin(), raster_pair_census_.end());
  std::sort(rows.begin(), rows.end(), [](const auto& a, const auto& b) {
    return a.second.tiles > b.second.tiles;
  });
  auto describe = [this](uint64_t attachment) -> std::string {
    if (!attachment) {
      return "canonical";
    }
    const RenderTarget* rt = FindCanonicalAttachment(attachment);
    return rt ? rt->key().GetDebugName() : fmt::format("gone:{:X}", attachment);
  };
  std::string out = fmt::format("MetalRasterPairCensus frames={}", pack_census_.frames);
  for (size_t i = 0; i < rows.size() && i < 12; ++i) {
    const auto& [key, count] = rows[i];
    out += fmt::format(" | {} {} <- {}: {:.1f} ops {:.0f} tiles/frame",
                       key.materialize ? "mat" : "pack", describe(key.dest),
                       describe(key.source), double(count.ops) / frames,
                       double(count.tiles) / frames);
  }
  if (reset) {
    raster_pair_census_.clear();
  }
  return out;
}

void MetalRenderTargetCache::NoteMaterializeFate(uint32_t slot,
                                                 uint64_t attachment,
                                                 uint32_t start_tiles,
                                                 uint32_t end_tiles) {
  MaterializeFate& fate = materialize_fate_[slot];
  if (fate.pending.size() != xenos::kEdramTileCount) {
    fate.pending.assign(xenos::kEdramTileCount, 0);
  }
  if (fate.attachment != attachment) {
    pack_census_.fate_untouched += fate.pending_count;
    std::fill(fate.pending.begin(), fate.pending.end(), uint8_t(0));
    fate.pending_count = 0;
    fate.attachment = attachment;
  }
  end_tiles = std::min(end_tiles, uint32_t(xenos::kEdramTileCount));
  for (uint32_t t = start_tiles; t < end_tiles; ++t) {
    if (!fate.pending[t]) {
      fate.pending[t] = 1;
      ++fate.pending_count;
    } else {
      // Materialized again before any draw touched it.
      ++pack_census_.fate_untouched;
    }
    ++pack_census_.fate_tiles;
  }
}

void MetalRenderTargetCache::NoteMaterializeFirstUse(
    uint32_t color_write_mask, uint32_t color_read_mask, bool depth_written,
    bool depth_read, bool full_width, bool rect, uint32_t host_y0,
    uint32_t host_y1) {
  RenderTarget* const* used = last_update_used_render_targets();
  const uint32_t* lengths = last_update_used_render_target_lengths_tiles();
  const uint32_t* starts = last_update_used_render_target_starts_tiles();
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    MaterializeFate& fate = materialize_fate_[slot];
    RenderTarget* render_target = used[slot];
    if (!fate.pending_count || !render_target || !lengths[slot] ||
        GetCanonicalAttachmentId(render_target) != fate.attachment) {
      continue;
    }
    const uint32_t nibble =
        slot ? (color_write_mask >> ((slot - 1u) * 4u)) & 0xFu : 0u;
    const bool reads =
        slot ? ((color_read_mask >> (slot - 1u)) & 1u) != 0 : depth_read;
    const bool writes = slot ? nibble != 0 : depth_written;
    if (!reads && !writes) {
      continue;
    }
    const bool overwrites =
        !reads && full_width && (slot == 0 || nibble == 0xFu);
    // The tile rows the draw's scissor covers, as in
    // MarkCurrentRasterTargetsWritten.
    // The used span may start past the base (window offset in the EDRAM
    // bases); draw rows are still counted from the base (texture row 0).
    const uint32_t rt_base_tiles = render_target->key().base_tiles;
    const uint32_t start_tiles = rt_base_tiles + starts[slot];
    const uint32_t end_tiles = start_tiles + lengths[slot];
    const uint32_t pitch = render_target->key().GetPitchTiles();
    const uint32_t rows_per_tile = HostRowsPerTile(render_target->key());
    auto [d0, d1] = HostRowTiles(render_target->key(), host_y0, host_y1,
                                 end_tiles);
    // A partly covered first or last tile row counts as read.
    const uint32_t partial_first =
        host_y0 % rows_per_tile ? start_tiles + (host_y0 / rows_per_tile) * pitch
                                : UINT32_MAX;
    const uint32_t partial_last =
        host_y1 != UINT32_MAX && host_y1 % rows_per_tile
            ? start_tiles + (host_y1 / rows_per_tile) * pitch
            : UINT32_MAX;
    d0 = std::max(d0, start_tiles);
    d1 = std::min(d1, std::min(end_tiles, d0 + xenos::kEdramTileCount));
    for (uint32_t t = d0; t < d1; ++t) {
      const uint32_t phys = t & (xenos::kEdramTileCount - 1u);
      if (!fate.pending[phys]) {
        continue;
      }
      fate.pending[phys] = 0;
      --fate.pending_count;
      const uint32_t row = t - (t - start_tiles) % pitch;
      if (overwrites && row != partial_first && row != partial_last) {
        ++pack_census_.fate_overwritten;
        if (rect) {
          ++pack_census_.fate_overwritten_rect;
        }
      } else {
        ++pack_census_.fate_read;
      }
    }
  }
}

std::string MetalRenderTargetCache::FormatPackCensus(bool reset) {
  static const char* kNames[] = {"rasterviews", "readback", "resolve", "other"};
  PackCensus& c = pack_census_;
  const double frames = double(std::max<uint64_t>(c.frames, 1));
  const double tile_mb = double(xenos::kEdramTileWidthSamples * xenos::kEdramTileHeightSamples * 4u) *
                         draw_resolution_scale_x() * draw_resolution_scale_y() /
                         (1024.0 * 1024.0);
  std::string out = fmt::format("MetalPackCensus frames={}", c.frames);
  for (uint32_t r = 0; r < 4; ++r) {
    if (!c.pack_ops[r] && !c.materialize_ops[r]) {
      continue;
    }
    out += fmt::format(
        " | {}: pack {:.1f}/frame {:.1f} MB/frame redundant {:.1f}% "
        "(all-redundant ops {:.1f}/frame) materialize {:.1f}/frame {:.1f} "
        "MB/frame",
        kNames[r], double(c.pack_ops[r]) / frames,
        double(c.pack_tiles[r]) * tile_mb / frames,
        c.pack_tiles[r] ? 100.0 * double(c.pack_tiles_redundant[r]) /
                              double(c.pack_tiles[r])
                        : 0.0,
        double(c.pack_ops_all_redundant[r]) / frames,
        double(c.materialize_ops[r]) / frames,
        double(c.materialize_tiles[r]) * tile_mb / frames);
  }
  out += fmt::format(
      " | clears={} clear_tiles={} whole_tile_clears={} "
      "materialize_tiles_from_clear={} attachment_clears={}",
      c.clears, c.clear_tiles, c.clears_whole_tiles,
      c.materialize_tiles_from_clear, c.attachment_clears);
  out += fmt::format(
      " | mark: calls/frame {:.0f} slots/frame {:.0f} memo-hit {:.1f}% "
      "tiles/frame {:.0f}",
      double(c.mark_calls) / frames, double(c.mark_slots) / frames,
      c.mark_slots ? 100.0 * double(c.mark_memo_hits) / double(c.mark_slots)
                   : 0.0,
      double(c.mark_tiles) / frames);
  out += fmt::format(" | clear-load: {:.2f}/frame ({:.0f} tiles/frame) flushed {:.2f}/frame",
                     double(c.clear_loads) / frames,
                     double(c.clear_load_tiles) / frames,
                     double(c.clear_load_flushes) / frames);
  out += fmt::format(" | overwrite-skip: {:.2f}/frame ({:.0f} tiles/frame)",
                     double(c.overwrite_skips) / frames,
                     double(c.overwrite_skip_tiles) / frames);
  if (c.overwrite_packs_skipped || c.lazy_clears_deferred ||
      c.lazy_clears_flushed || c.attachment_clears_deferred ||
      c.direct_transfers_inpass || c.direct_transfers_outpass ||
      c.canonical_mat_inpass || c.inpass_mat_flushed) {
    out += fmt::format(
        " | perf12: ow_packs_skipped {:.2f}/frame lazy_clears {:.2f}/{:.2f} "
        "att_clears_def {:.2f}/frame direct_xfer in={:.2f} out={:.2f} "
        "inpass_mat={:.2f} flush={:.2f}",
        double(c.overwrite_packs_skipped) / frames,
        double(c.lazy_clears_deferred) / frames,
        double(c.lazy_clears_flushed) / frames,
        double(c.attachment_clears_deferred) / frames,
        double(c.direct_transfers_inpass) / frames,
        double(c.direct_transfers_outpass) / frames,
        double(c.canonical_mat_inpass) / frames,
        double(c.inpass_mat_flushed) / frames);
  }
  if (c.fate_tiles) {
    out += fmt::format(
        " | materialize fate: tiles/frame {:.0f} read {:.1f}% overwritten "
        "{:.1f}% (rect {:.1f}%) untouched {:.1f}%",
        double(c.fate_tiles) / frames,
        100.0 * double(c.fate_read) / double(c.fate_tiles),
        100.0 * double(c.fate_overwritten) / double(c.fate_tiles),
        100.0 * double(c.fate_overwritten_rect) / double(c.fate_tiles),
        100.0 * double(c.fate_untouched) / double(c.fate_tiles));
  }
  if (reset) {
    c = PackCensus{};
  }
  return out;
}

std::string MetalRenderTargetCache::DescribeCurrentAttachments() const {
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  std::string out;
  for (uint32_t i = 0; i <= xenos::kMaxColorRenderTargets; ++i) {
    // Index 0 is depth; 1..kMaxColorRenderTargets are colour (the same
    // indexing current_attachment_key hashes over).
    if (i) {
      out += ' ';
    }
    if (!accumulated[i]) {
      out += fmt::format("{}{}=none", i ? "color" : "depth", i ? i - 1 : 0);
      continue;
    }
    RenderTargetKey k = accumulated[i]->key();
    out += fmt::format(
        "{}{}=(key={:08X} base_tiles={} pitch32={} msaa={} is_depth={} fmt={})",
        i ? "color" : "depth", i ? i - 1 : 0, k.key, uint32_t(k.base_tiles),
        uint32_t(k.pitch_tiles_at_32bpp), uint32_t(k.msaa_samples),
        uint32_t(k.is_depth), uint32_t(k.resource_format));
  }
  return out;
}

void MetalRenderTargetCache::PerformTransfers(
    RenderTarget* const* render_targets,
    const std::vector<Transfer>* transfer_lists) {
  // Stage B: the explicit JOIN between the shared two-source plan and the
  // canonical operation stream. Ranges are recorded per two-source transfer
  // (RecordTransition) and consulted by the canonical depth materialize
  // encoders; the scope is THIS transfer batch only — 8551 proved that
  // reconciling ordinary materializes (out-of-plan lane state) corrupts
  // 1.5M EDRAM words while in-plan reconciliation is exact.
  two_source_records_.clear();
  bool any = false;
  for (uint32_t i = 0; i <= xenos::kMaxColorRenderTargets && !any; ++i) {
    any = render_targets[i] && !transfer_lists[i].empty();
  }
  if (!any) {
    return;
  }
  // Transfers are encoded as standalone blits at a pass boundary before the
  // draw's encoder opens. Acquire the transfer command buffer lazily when a
  // transfer actually falls past the canonical scheduler path so canonical-only
  // ownership flips (which are handled by PrepareCurrentRasterViews, often
  // in-pass via Wave 2) do not force an unnecessary render-pass close and
  // MetalEncodeStream::Drain().
  id<MTLCommandBuffer> cb = nil;
  id<MTLBlitCommandEncoder> blit = nil;
  for (uint32_t i = 0; i <= xenos::kMaxColorRenderTargets; ++i) {
    auto* dest = static_cast<MetalRenderTarget*>(render_targets[i]);
    if (!dest) {
      continue;
    }
    RenderTargetKey dest_key = dest->key();
    for (const Transfer& transfer : transfer_lists[i]) {
      auto* source = static_cast<MetalRenderTarget*>(transfer.source);
      if (!source) {
        continue;
      }
      RenderTargetKey src_key = source->key();
      uint32_t sxs, sys, dxs, dys;
      GetMsaaShifts(uint32_t(src_key.msaa_samples), sxs, sys);
      GetMsaaShifts(uint32_t(dest_key.msaa_samples), dxs, dys);
      // Classify the ownership transition with the shared, unit-tested decision
      // function (render_target_transfer_class.h) — the SAME predicates that
      // drive the branch cascade below. This labels the transition manifest and
      // gives the L2/L3b conformance rung an independent expected kind. Purely
      // observational: it does not change which branch runs.
      TransferClassInput tci;
      tci.src_is_depth = src_key.is_depth != 0;
      tci.dst_is_depth = dest_key.is_depth != 0;
      tci.src_is_64bpp = src_key.Is64bpp();
      tci.dst_is_64bpp = dest_key.Is64bpp();
      tci.src_msaa = uint32_t(src_key.msaa_samples);
      tci.dst_msaa = uint32_t(dest_key.msaa_samples);
      tci.host_format_equal = source->pixel_format() == dest->pixel_format();
      tci.src_is_color8888 = source->pixel_format() == kColorFormat;
      tci.dst_is_color8888 = dest->pixel_format() == kColorFormat;
      tci.src_is_r32f =
          source->pixel_format() == uint64_t(MTLPixelFormatR32Float);
      tci.dst_is_r32f =
          dest->pixel_format() == uint64_t(MTLPixelFormatR32Float);
      TransferKind kind = ClassifyTransfer(tci);
      RecordTransition(kind, src_key, dest_key, transfer);
      auto canonical_format_supported = [](const RenderTargetKey& key) {
        if (key.is_depth) {
          return true;
        }
        return IsCanonicalColorFormatSupported(key.GetColorFormat());
      };
      if (ShouldUseCanonicalTransferPath(sample_edram_raster_enabled_,
                                         canonical_format_supported(src_key),
                                         canonical_format_supported(dest_key))) {
        // Tasks 4.1/4.2: canonical raw words make exact-format copies,
        // cross-MSAA ownership, color-format reinterpretation, and
        // color<->depth/stencil aliasing the same operation. The scheduler
        // packs through the producer's interpretation, then materializes
        // through the consumer's, preserving the physical words in between.
        // Two-word 64bpp views use the same physical scheduler with wide
        // materialize/pack kernels.
        if (blit) {
          [blit endEncoding];
          blit = nil;
        }
        continue;
      }
      if (!cb) {
        cb = (__bridge id<MTLCommandBuffer>)
            command_processor_.PrepareTransferCommandBuffer(
                uint32_t(MetalTransferSite::kOwnershipTransfer));
        if (!cb) {
          return;
        }
      }
      if (source->pixel_format() == dest->pixel_format() && sxs == dxs &&
          sys == dys) {
        // Same host format + same MSAA (equal pixel block sizes): copy
        // tile-by-tile. An EDRAM tile is 80x16 SAMPLES = an
        // (80>>xs)x(16>>ys)-pixel block at a computable position per layout.
        if (!blit) {
          blit = [cb blitCommandEncoder];
          blit.label = @"rtcache:transfer-blit";
        }
        static uint32_t s_blit_logs = 0;
        if (s_blit_logs++ < 256) {
          XELOGW("MetalXferBlit @draw {}: {} -> {} tiles [{},{})",
                 command_processor_.trace_draw_index(),
                 src_key.GetDebugName(), dest_key.GetDebugName(),
                 transfer.start_tiles, transfer.end_tiles);
        }
        id<MTLTexture> src_tex = (__bridge id<MTLTexture>)source->texture();
        id<MTLTexture> dst_tex = (__bridge id<MTLTexture>)dest->texture();
        uint32_t tile_w_samples = src_key.Is64bpp() ? 40 : 80;
        uint32_t bw = tile_w_samples >> sxs, bh = 16 >> sys;
        uint32_t src_pitch = src_key.GetPitchTiles();
        uint32_t dst_pitch = dest_key.GetPitchTiles();
        for (uint32_t tile = transfer.start_tiles; tile < transfer.end_tiles;
             ++tile) {
          uint32_t sl = tile - src_key.base_tiles;
          uint32_t dl = tile - dest_key.base_tiles;
          uint32_t sx = ((sl % src_pitch) * tile_w_samples) >> sxs,
                   sy = ((sl / src_pitch) * 16) >> sys;
          uint32_t dx = ((dl % dst_pitch) * tile_w_samples) >> dxs,
                   dy = ((dl / dst_pitch) * 16) >> dys;
          if (sx + bw > src_tex.width || sy + bh > src_tex.height ||
              dx + bw > dst_tex.width || dy + bh > dst_tex.height) {
            continue;
          }
          [blit copyFromTexture:src_tex
                    sourceSlice:0
                    sourceLevel:0
                   sourceOrigin:MTLOriginMake(sx, sy, 0)
                     sourceSize:MTLSizeMake(bw, bh, 1)
                      toTexture:dst_tex
               destinationSlice:0
               destinationLevel:0
              destinationOrigin:MTLOriginMake(dx, dy, 0)];
        }
      } else if (source->pixel_format() == dest->pixel_format() &&
                 src_key.is_depth == dest_key.is_depth &&
                 !src_key.Is64bpp() && !dest_key.Is64bpp()) {
        // Same host format, different MSAA sample density: per-tile pixel
        // blocks have different sizes, so remap through a sampling pass.
        if (blit) {
          [blit endEncoding];
          blit = nil;
        }
        PerformCrossMsaaTransfer((__bridge const void*)cb, source, dest,
                                 transfer);
      } else if (dest_key.is_depth && !src_key.is_depth &&
                 source->pixel_format() == kColorFormat) {
        // Color (raw EDRAM bits in a BGRA8 texture, e.g. the restored
        // snapshot) reinterpreted as depth: unpack the 24-bit guest depth and
        // write host D32F via a depth-only pass.
        if (blit) {
          [blit endEncoding];
          blit = nil;
        }
        PerformColorToDepthTransfer((__bridge const void*)cb, source, dest,
                                    transfer);
        // Lineage (who lent these tiles) is recorded centrally in
        // RecordTransition, keyed by RenderTargetKey values.
      } else if (!dest_key.is_depth && src_key.is_depth &&
                 dest->pixel_format() == kColorFormat) {
        // Depth reinterpreted as raw-bits color: only proven same-frame
        // c2d->d2c ping-pong intersections transport real bits; the remainder
        // keeps key-local persistence.
        std::vector<MetalD2cSegment> segments = d2c_lineage_.Classify(
            src_key.key, dest_key.key, transfer.start_tiles, transfer.end_tiles,
            command_processor_.swap_count());
        for (const MetalD2cSegment& segment : segments) {
          if (segment.verdict != MetalD2cVerdict::kRealTransfer) {
            continue;
          }
          if (blit) {
            [blit endEncoding];
            blit = nil;
          }
          Transfer segment_transfer = transfer;
          segment_transfer.start_tiles = segment.start_tiles;
          segment_transfer.end_tiles = segment.end_tiles;
          PerformDepthToColorTransfer((__bridge const void*)cb, source, dest,
                                      segment_transfer, /*real_bits=*/true);
        }
        // Consume-once: this return (executed or skipped) is the tiles' next
        // ownership movement — an earlier lend can no longer prove a later
        // return without a fresh c2d.
        d2c_lineage_.SupersedeRange(transfer.start_tiles, transfer.end_tiles);
      } else if (!src_key.is_depth && !dest_key.is_depth &&
                 !src_key.Is64bpp() && !dest_key.Is64bpp() &&
                 ((source->pixel_format() == kColorFormat &&
                   dest->pixel_format() == uint64_t(MTLPixelFormatR32Float)) ||
                  (source->pixel_format() == uint64_t(MTLPixelFormatR32Float) &&
                   dest->pixel_format() == kColorFormat))) {
        // Color<->color 32bpp REINTERPRET: the EDRAM word is identical, only
        // the host container differs (BGRA8 bytes vs f32 bits). JC2's
        // auto-exposure pyramid renders into k_32_FLOAT-keyed tiles that then
        // alias k_8_8_8_8 keys (and vice versa); this was the last log-skipped
        // transfer class — the luminance content stayed stranded in the other
        // key's texture and the exposure loop read zeros (the black flicker).
        if (blit) {
          [blit endEncoding];
          blit = nil;
        }
        PerformColorReinterpretTransfer((__bridge const void*)cb, source, dest,
                                        transfer);
      } else if (!src_key.is_depth && !dest_key.is_depth &&
                 !src_key.Is64bpp() && !dest_key.Is64bpp()) {
        // General 32bpp color->color transfer: encode the source texel to the
        // raw EDRAM word (per source host format), decode per dest format,
        // with the full tile remap (handles reinterpret AND cross-MSAA in one
        // pass). Covers the combos the specific handlers don't — Sonic's HDR
        // chain runs on k_2_10_10_10_FLOAT (host RGBA16F, 7e3-packed words)
        // and every one of its ownership handoffs to/from 8888 was skipped,
        // so the bloom pyramid read stale content (the scrambled top band).
        if (blit) {
          [blit endEncoding];
          blit = nil;
        }
        PerformColorConvertTransfer((__bridge const void*)cb, source, dest,
                                    transfer);
      } else {
        // Stage D 5.2: BOUNDED, reason-coded residual report. This branch is
        // unreachable across the current corpus (all engaged classes route
        // canonically or through the legacy branches above) — if it EVER
        // fires, the report must carry everything triage needs without
        // replaying: source/destination formats + sample counts (the debug
        // names), exact tile range, and transition order. Deduplicated by
        // key pair, capped, unconditional (a residual gated behind a
        // diagnostic env is a silent skip with extra steps). A 64bpp key
        // pair appearing here is the reopening tripwire for the unclaimed
        // 64bpp transfer classes.
        static std::set<uint64_t> s_residual_pairs;
        static uint32_t s_residual_reports = 0;
        uint64_t pair_key =
            (uint64_t(src_key.key) << 32) | uint64_t(dest_key.key);
        if (s_residual_pairs.insert(pair_key).second &&
            s_residual_reports < 32) {
          ++s_residual_reports;
          XELOGE(
              "MetalXferResidual[{}]: {} -> {} tiles [{},{}) transition #{} "
              "@draw {}{}",
              s_residual_reports, src_key.GetDebugName(),
              dest_key.GetDebugName(), transfer.start_tiles,
              transfer.end_tiles, transition_counter_,
              command_processor_.trace_draw_index(),
              (src_key.Is64bpp() || dest_key.Is64bpp())
                  ? " [64BPP CLASS — unclaimed-coverage tripwire]"
                  : "");
          if (s_residual_reports == 32) {
            XELOGE("MetalXferResidual: report cap reached; further distinct "
                   "pairs suppressed");
          }
        }
      }
    }
  }
  if (blit) {
    [blit endEncoding];
  }
}

float MetalRenderTargetCache::CanonicalDepthTransferResult(
    float host_depth, xenos::DepthRenderTargetFormat format) const {
  if (format == xenos::DepthRenderTargetFormat::kD24S8) {
    // CPU mirrors of xe_f32_to_unorm24 / xe_unorm24_to_f32 (metal_edram_msl.h):
    // rint() rounds half to even under the default rounding mode, as MSL rint.
    float clamped = std::min(std::max(host_depth, 0.0f), 1.0f);
    uint32_t t = std::min(uint32_t(std::nearbyint(clamped * 16777216.0f)),
                          uint32_t(16777216u));
    uint32_t n24 = (t > 8388608u ? t - 1u : t) & 0xFFFFFFu;
    return float(n24 + (n24 >> 23)) * (1.0f / 16777216.0f);
  }
  // float24: pack = xe_f32_to_f20e4(d * 2) (truncating), materialize =
  // xe_f20e4_to_f32(d24) * 0.5, unless the lane reconcile restores the host
  // value (xe_host_depth_reconcile: the arm's rounding of d * 2 reproduces the
  // packed bits).
  uint32_t d24 = xenos::Float32To20e4(host_depth * 2.0f, false);
  uint32_t lane_mode = HostLaneMode(/*materialize=*/true);
  bool reconcile =
      lane_mode != 0 &&
      MetalDepthToDepthCarriesHostPrecision(
          host_depth_d2d_enabled_ && host_depth_gate_enabled_ &&
              !f24_ps_engaged_,
          /*has_planner_host_source=*/false, true, true,
          xenos::DepthRenderTargetFormat::kD24FS8,
          xenos::DepthRenderTargetFormat::kD24FS8);
  if (reconcile &&
      xenos::Float32To20e4(host_depth * 2.0f, (lane_mode & 4u) != 0) == d24) {
    return host_depth;
  }
  return xenos::Float20e4To32(d24) * 0.5f;
}

uint32_t MetalRenderTargetCache::HostLaneMode(bool materialize) const {
  if (!host_depth_gate_enabled_ || f24_ps_engaged_) {
    return 0;
  }
  uint32_t mode = materialize ? 2u : 1u;
  if (cvars::depth_float24_round) {
    mode |= 4u;
  }
  return mode;
}

void* MetalRenderTargetCache::EnsureHostLaneBuffer(void* device_handle) {
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_handle;
  if (host_depth_gate_enabled_ && !f24_ps_engaged_) {
    if (!host_depth_lane_) {
      // Same index space as the canonical words: one float per word.
      id<MTLBuffer> lane =
          [device newBufferWithLength:canonical_edram_size()
                              options:MTLResourceStorageModePrivate];
      lane.label = @"rtcache:host-depth-lane";
      host_depth_lane_ = (__bridge_retained void*)lane;
    }
    return host_depth_lane_;
  }
  if (!host_lane_dummy_) {
    id<MTLBuffer> dummy =
        [device newBufferWithLength:16
                            options:MTLResourceStorageModePrivate];
    dummy.label = @"rtcache:host-depth-lane-dummy";
    host_lane_dummy_ = (__bridge_retained void*)dummy;
  }
  return host_lane_dummy_;
}

// Stage B lane self-check + restore measurement (SAMPLE_EDRAM_SELF_CHECK):
// blit the refreshed lane and the canonical words over the exact two-source
void MetalRenderTargetCache::NoteLaneOwner(const void* owner,
                                           uint32_t start_tiles,
                                           uint32_t end_tiles) {
  if (lane_owner_.size() != xenos::kEdramTileCount) {
    lane_owner_.assign(xenos::kEdramTileCount, nullptr);
  }
  // The range may continue past the last tile, at tile 0.
  end_tiles = std::min(end_tiles, start_tiles + xenos::kEdramTileCount);
  for (uint32_t t = start_tiles; t < end_tiles; ++t) {
    lane_owner_[t & (xenos::kEdramTileCount - 1)] = owner;
  }
}

bool MetalRenderTargetCache::LaneOwnedBy(const void* owner,
                                         uint32_t start_tiles,
                                         uint32_t end_tiles) const {
  if (!owner || lane_owner_.size() != xenos::kEdramTileCount ||
      start_tiles >= end_tiles) {
    return false;
  }
  end_tiles = std::min(end_tiles, start_tiles + xenos::kEdramTileCount);
  for (uint32_t t = start_tiles; t < end_tiles; ++t) {
    if (lane_owner_[t & (xenos::kEdramTileCount - 1)] != owner) {
      return false;
    }
  }
  return true;
}

namespace {

// A colour range between canonical EDRAM and a texture, by a kernel.
void DispatchColorRange(id<MTLComputeCommandEncoder> encoder,
                        id<MTLComputePipelineState> pipeline,
                        id<MTLBuffer> canonical, id<MTLTexture> texture,
                        const EdramSurfaceParams& params, uint32_t format,
                        const RangeParams& range, uint32_t first_pixel,
                        MTLSize pixels, NSUInteger max_group_height) {
  [encoder setComputePipelineState:pipeline];
  [encoder setTexture:texture atIndex:0];
  [encoder setBuffer:canonical offset:0 atIndex:0];
  [encoder setBytes:&params length:sizeof(params) atIndex:1];
  [encoder setBytes:&format length:sizeof(format) atIndex:2];
  [encoder setBytes:&range length:sizeof(range) atIndex:3];
  [encoder setBytes:&first_pixel length:sizeof(first_pixel) atIndex:7];
  const NSUInteger width = pipeline.threadExecutionWidth;
  const NSUInteger height = std::clamp<NSUInteger>(
      pipeline.maxTotalThreadsPerThreadgroup / width, 1, max_group_height);
  [encoder dispatchThreads:pixels
      threadsPerThreadgroup:MTLSizeMake(width, height, 1)];
}

// A colour range from canonical EDRAM into a texture, by a fragment shader.
void DrawColorRange(id<MTLCommandBuffer> command,
                    id<MTLRenderPipelineState> pipeline,
                    id<MTLBuffer> canonical, id<MTLTexture> texture,
                    const EdramSurfaceParams& params, uint32_t format,
                    const RangeParams& range, uint32_t row_start,
                    uint32_t row_end, bool full_cover, NSString* label) {
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  pass.renderTargetWidth = texture.width;
  pass.renderTargetHeight = row_end;
  pass.colorAttachments[0].texture = texture;
  pass.colorAttachments[0].loadAction =
      full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> encoder = [command
      renderCommandEncoderWithDescriptor:MetalApplyXenosSamplePositions(pass)];
  encoder.label = label;
  [encoder setScissorRect:MTLScissorRect{0, row_start, texture.width,
                                         row_end - row_start}];
  [encoder setRenderPipelineState:pipeline];
  [encoder setFragmentBuffer:canonical offset:0 atIndex:0];
  [encoder setFragmentBytes:&params length:sizeof(params) atIndex:1];
  [encoder setFragmentBytes:&format length:sizeof(format) atIndex:2];
  [encoder setFragmentBytes:&range length:sizeof(range) atIndex:3];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [encoder endEncoding];
}

}  // namespace

EdramSurfaceParams MetalRenderTargetCache::SurfaceParams(
    const RenderTargetKey& key) const {
  const uint32_t depth_format =
      !key.is_depth ? 0u
      : key.GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8 ? 2u
                                                                        : 1u;
  return {key.base_tiles,
          key.GetPitchTiles(),
          uint32_t(key.msaa_samples),
          depth_format,
          uint32_t(key.Is64bpp()),
          canonical_edram_size() / uint32_t(sizeof(uint32_t))};
}

MetalRenderTargetCache::CanonicalRows MetalRenderTargetCache::RangeRows(
    const RenderTargetKey& key, uint32_t start_tiles, uint32_t end_tiles,
    size_t texture_height) const {
  const uint32_t msaa = uint32_t(key.msaa_samples);
  const NSUInteger end = GetCanonicalRangeTextureHeight(
      key.base_tiles, key.GetPitchTiles(), msaa, start_tiles, end_tiles,
      texture_height, draw_resolution_scale_y());
  if (!end) {
    return {};
  }
  CanonicalRows rows{
      uint32_t(GetCanonicalRangeTextureRowStart(
          key.base_tiles, key.GetPitchTiles(), msaa, start_tiles, end,
          texture_height, draw_resolution_scale_y())),
      uint32_t(end),
      CanonicalRangeCoversWorkArea(key.base_tiles, key.GetPitchTiles(), msaa,
                                   start_tiles, end_tiles, end, texture_height,
                                   draw_resolution_scale_y())};
  // A range within one row of tiles is dispatched only for its columns.
  const uint32_t pitch = key.GetPitchTiles();
  if (start_tiles >= key.base_tiles) {
    const uint32_t column = (start_tiles - key.base_tiles) % pitch;
    if (column + (end_tiles - start_tiles) <= pitch) {
      const uint32_t tile_width =
          key.GetWidth() / pitch * draw_resolution_scale_x();
      rows.column_start = column * tile_width;
      rows.column_end = (column + (end_tiles - start_tiles)) * tile_width;
    }
  }
  if (pack_split_x_) {
    rows.column_end =
        std::min(rows.column_end, pack_split_x_ * draw_resolution_scale_x());
  }
  return rows;
}

uint32_t MetalRenderTargetCache::ScaledFillAxes(
    const MetalRenderTarget& target) const {
  return draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1
             ? target.half_pixel_offset_fill_axes()
             : 0u;
}

bool MetalRenderTargetCache::EncodeLaneRefresh(
    const void* command_buffer, const MetalTwoSourceRecord& record) {
  if (!command_buffer || !record.host_source) {
    return false;
  }
  if (LaneOwnedBy(record.host_source, record.start_tiles,
                  record.end_tiles)) {
    // The lane still holds this source's floats over the whole range.
    return true;
  }
  auto* source = static_cast<MetalRenderTarget*>(
      static_cast<RenderTarget*>(const_cast<void*>(record.host_source)));
  const RenderTargetKey& key = source->key();
  // Only a float24 depth source has host precision worth carrying.
  if (!key.is_depth ||
      key.GetDepthFormat() != xenos::DepthRenderTargetFormat::kD24FS8) {
    return false;
  }
  bool ms =
      key.msaa_samples != xenos::MsaaSamples::k1X && source->msaa_texture() != nullptr;
  id<MTLTexture> texture =
      (__bridge id<MTLTexture>)(ms ? source->msaa_texture()
                                   : source->texture());
  if (!texture) {
    return false;
  }
  const ShadowDepthPipelines* pipelines =
      EnsureShadowDepthPipelines(ms ? source->sample_count() : 1u);
  if (!pipelines || !pipelines->lane_store) {
    return false;
  }
  id<MTLCommandBuffer> command = (__bridge id<MTLCommandBuffer>)command_buffer;
  const EdramSurfaceParams params = SurfaceParams(key);
  const RangeParams range{record.start_tiles, record.end_tiles};
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)pipelines->lane_store;
  id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
  encoder.label = @"rtcache:host-lane-refresh";
  [encoder setComputePipelineState:pipeline];
  [encoder setTexture:texture atIndex:0];
  [encoder setBuffer:(__bridge id<MTLBuffer>)EnsureHostLaneBuffer(
                         (__bridge void*)command.device)
              offset:0
             atIndex:0];
  [encoder setBytes:&params length:sizeof(params) atIndex:1];
  [encoder setBytes:&range length:sizeof(range) atIndex:2];
  // The kernel guards every thread by tile range; dispatch only the rows the
  // range can reach, as the pack and materialize kernels do.
  const CanonicalRows rows =
      RangeRows(key, record.start_tiles, record.end_tiles, texture.height);
  if (!rows.end) {
    [encoder endEncoding];
    return false;
  }
  const uint32_t first_pixel = rows.first_pixel();
  [encoder setBytes:&first_pixel length:sizeof(first_pixel) atIndex:7];
  [encoder dispatchThreads:MTLSizeMake(rows.width(texture.width),
                                       rows.end - rows.start,
                                       ms ? texture.sampleCount : 1)
      threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
  [encoder endEncoding];
  NoteLaneOwner(record.host_source, record.start_tiles, record.end_tiles);
  return true;
}

void MetalRenderTargetCache::RecordTransition(TransferKind kind,
                                              const RenderTargetKey& src_key,
                                              const RenderTargetKey& dst_key,
                                              const Transfer& transfer) {
  TransitionRecord rec;
  rec.transition_id = transition_counter_++;
  rec.draw_index = command_processor_.trace_draw_index();
  rec.src_key = src_key.key;
  rec.dst_key = dst_key.key;
  rec.kind = kind;
  rec.start_tiles = transfer.start_tiles;
  rec.end_tiles = transfer.end_tiles;
  // Stage C lineage maintenance (key identities, sequence = transition_id):
  // a c2d lend records; every OTHER kind supersedes its overlap — EXCEPT
  // kDepthToColor, whose branch consumes-then-supersedes itself so this
  // (earlier) call cannot destroy the lineage it is about to classify.
  if (kind == TransferKind::kColorToDepth) {
    d2c_lineage_.RecordColorToDepth(src_key.key, dst_key.key,
                                    transfer.start_tiles, transfer.end_tiles,
                                    command_processor_.swap_count(),
                                    rec.transition_id);
  } else if (kind != TransferKind::kDepthToColor) {
    d2c_lineage_.SupersedeRange(transfer.start_tiles, transfer.end_tiles);
  }
  if (transfer.host_depth_source) {
    two_source_records_.push_back({dst_key.key, transfer.host_depth_source,
                                   transfer.start_tiles, transfer.end_tiles});
  } else if (transfer.source &&
             MetalDepthToDepthCarriesHostPrecision(
                 host_depth_d2d_enabled_ && host_depth_gate_enabled_ &&
                     !f24_ps_engaged_,
                 /*has_planner_host_source=*/false, src_key.is_depth != 0,
                 dst_key.is_depth != 0, src_key.GetDepthFormat(),
                 dst_key.GetDepthFormat())) {
    two_source_records_.push_back({dst_key.key, transfer.source,
                                   transfer.start_tiles, transfer.end_tiles});
  }
}

// Writers of depth targets other than draws and materialization (transfers,
// resolve clears): every cached 2x/4x stencil may be stale after them.
void MetalRenderTargetCache::InvalidateMsaaStencilCache(
    void* msaa_texture, MsaaStencilInvalidation why) {
  if (!msaa_texture) {
    return;
  }
  auto it = msaa_stencil_caches_.find(msaa_texture);
  if (it != msaa_stencil_caches_.end() && it->second.valid) {
    it->second.valid = false;
    it->second.why = why;
  }
}

void MetalRenderTargetCache::InvalidateMsaaStencilCaches(
    MsaaStencilInvalidation why) {
  for (auto& pair : msaa_stencil_caches_) {
    if (pair.second.valid) {
      pair.second.valid = false;
      pair.second.why = why;
    }
  }
}

const MetalRenderTargetCache::ShadowDepthPipelines*
MetalRenderTargetCache::EnsureShadowDepthPipelines(uint32_t sample_count) {
  auto it = shadow_pipelines_.find(sample_count);
  if (it != shadow_pipelines_.end()) {
    const bool ready = (sample_count > 1)
                           ? (it->second.pack_ms_range_px != nullptr)
                           : (it->second.pack_range != nullptr);
    return ready ? &it->second : nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!shadow_depth_library_) {
    NSError* err = nil;
    static const char* kShadowAdapterMsl = R"MSL(
// --- Canonical DEPTH authority kernels (range-guarded 1x pack/materialize).
struct RangeParams { uint start_tiles; uint end_tiles; };
// Tile index for a host pixel (mirrors the toff math in xe_edram_offset_bytes;
// fmt_log2 = 0 for 32bpp depth, so the tile grid is the 32bpp tile, 80x16
// samples times the draw resolution scale).
inline uint xe_edram_tile_of(uint px, uint py, uint base, uint pitch, uint msaa,
                             uint sample) {
  uint2 s = uint2(px, py) << xe_edram_msaa_shifts(msaa);
  s += (uint2(sample, sample) >> uint2(1u, 0u)) & 1u;
  return base + (s.y / XE_EDRAM_TILE_HEIGHT_SAMPLES) * pitch +
         (s.x / XE_EDRAM_TILE_WIDTH_SAMPLES);
}
kernel void pack_depth_range(depth2d<float, access::read> tex [[texture(0)]],
                             texture2d<uint, access::read> sten [[texture(1)]],
                             device uint* canonical [[buffer(0)]],
                             constant SurfaceParams& sp [[buffer(1)]],
                             constant RangeParams& rp [[buffer(2)]],
                             constant HostLaneParams& hl [[buffer(3)]],
                             device float* lane [[buffer(4)]],
                             constant uint& first_pixel [[buffer(7)]],
                             constant uint& fill_axes [[buffer(8)]],
    uint2 xe_tid [[thread_position_in_grid]]) {
  // The dispatch starts at the range's first pixel (first_pixel).
  uint2 gid = xe_tid + xe_range_first_pixel(first_pixel);
  if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) return;
  uint tile = xe_edram_tile_of(gid.x, gid.y, sp.base, sp.pitch, sp.msaa, 0u);
  if (tile < rp.start_tiles || tile >= rp.end_tiles) return;
  uint2 rpx = xe_pack_fill_pixel(gid, fill_axes, tex.get_width(),
                                 tex.get_height());
  float d = tex.read(rpx);
  uint s = (hl.mode & 2u) ? 0u : (sten.read(rpx).r & 0xFFu);
  uint word =
      xe_pack_depth_stencil(xe_host_to_depth_d24(d, sp.is_depth), s);
  // Missing-sample reconstruction: the live host store is DECIMATED to one
  // sample per pixel, so a host pixel of a 2x/4x view stands for ALL samples of
  // its group. Replicate the word across the group's canonical slots (nearest
  // upscale, matching the legacy resample) so a later 1x view reading full-res
  // canonical gets a COHERENT depth instead of 3/4 stale slots -> no decimation
  // streaks, correct depth-based shading. 1x (msaa 0) writes exactly one slot.
  uint idx0 = xe_authority_offset_bytes(gid.x, gid.y, sp, sp.is_depth, 0u,
                                        0u) >> 2;
  uint nsamp = 1u << sp.msaa;
  for (uint sid = 0u; sid < nsamp; ++sid) {
    uint idx = xe_pixel_sample_word(idx0, sid, 0u);
    if (idx < sp.words) {
      canonical[idx] = word;
      // Stage B: host-precision lane beside every replicated slot, so a
      // later reconcile at ANY sample of the group can restore it.
      if ((hl.mode & 1u) && sp.is_depth == 2u) lane[idx] = d;
    }
  }
}
// Stage B provenance refresh (1x source): the SELECTED host source's depth
// into the lane over the exact intersection; canonical words untouched.
// Replicates across the sample group like pack_depth_range so a reconcile at
// any slot of the group reads the source's value.
kernel void lane_store_range(depth2d<float, access::read> tex [[texture(0)]],
                             device float* lane [[buffer(0)]],
                             constant SurfaceParams& sp [[buffer(1)]],
                             constant RangeParams& rp [[buffer(2)]],
                             constant uint& first_pixel [[buffer(7)]],
    uint2 xe_tid [[thread_position_in_grid]]) {
  // The dispatch starts at the range's first pixel (first_pixel).
  uint2 gid = xe_tid + xe_range_first_pixel(first_pixel);
  if (sp.is_depth != 2u) return;
  if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) return;
  uint tile = xe_edram_tile_of(gid.x, gid.y, sp.base, sp.pitch, sp.msaa, 0u);
  if (tile < rp.start_tiles || tile >= rp.end_tiles) return;
  float d = tex.read(gid);
  uint idx0 = xe_authority_offset_bytes(gid.x, gid.y, sp, sp.is_depth, 0u,
                                        0u) >> 2;
  uint nsamp = 1u << sp.msaa;
  for (uint sid = 0u; sid < nsamp; ++sid) {
    uint idx = xe_pixel_sample_word(idx0, sid, 0u);
    if (idx < sp.words) lane[idx] = d;
  }
}
fragment DepthFragOut materialize_depth_range_fs(
    DepthVOut in [[stage_in]],
    device const uint* canonical [[buffer(0)]],
    constant SurfaceParams& sp [[buffer(1)]],
    constant RangeParams& rp [[buffer(2)]],
    constant HostLaneParams& hl [[buffer(3)]],
    device const float* lane [[buffer(4)]]) {
  uint2 gid = uint2(in.pos.xy);
  uint tile = xe_edram_tile_of(gid.x, gid.y, sp.base, sp.pitch, sp.msaa, 0u);
  if (tile < rp.start_tiles || tile >= rp.end_tiles) discard_fragment();
  uint off = xe_authority_offset_bytes(gid.x, gid.y, sp, sp.is_depth, 0u, 0u);
  uint idx = off >> 2;
  uint w = (idx < sp.words) ? canonical[idx] : 0u;
  DepthFragOut o;
  if ((hl.mode & 2u) && sp.is_depth == 2u && idx < sp.words) {
    o.depth = xe_host_depth_reconcile(w, lane[idx], (hl.mode >> 2u) & 1u);
  } else {
    o.depth = xe_depth_word_to_host(w, sp.is_depth);
  }
  return o;
}
fragment void materialize_sten_range_fs(DepthVOut in [[stage_in]],
                                        device const uint* canonical [[buffer(0)]],
                                        constant SurfaceParams& sp [[buffer(1)]],
                                        constant RangeParams& rp [[buffer(2)]],
                                        constant uint& bit [[buffer(3)]]) {
  uint2 gid = uint2(in.pos.xy);
  uint tile = xe_edram_tile_of(gid.x, gid.y, sp.base, sp.pitch, sp.msaa, 0u);
  if (tile < rp.start_tiles || tile >= rp.end_tiles) discard_fragment();
  uint off = xe_authority_offset_bytes(gid.x, gid.y, sp, sp.is_depth, 0u, 0u);
  uint idx = off >> 2;
  uint w = (idx < sp.words) ? canonical[idx] : 0u;
  if ((xe_stencil(w) & bit) == 0u) discard_fragment();
}
// Single-pass 1x sibling of materialize_depth_sten_ms_range_fs.
fragment DepthStencilFragOut materialize_depth_sten_range_fs(
    DepthVOut in [[stage_in]],
    device const uint* canonical [[buffer(0)]],
    constant SurfaceParams& sp [[buffer(1)]],
    constant RangeParams& rp [[buffer(2)]],
    constant HostLaneParams& hl [[buffer(3)]],
    device const float* lane [[buffer(4)]]) {
  uint2 gid = uint2(in.pos.xy);
  uint tile = xe_edram_tile_of(gid.x, gid.y, sp.base, sp.pitch, sp.msaa, 0u);
  if (tile < rp.start_tiles || tile >= rp.end_tiles) discard_fragment();
  uint off = xe_authority_offset_bytes(gid.x, gid.y, sp, sp.is_depth, 0u, 0u);
  uint idx = off >> 2;
  uint w = (idx < sp.words) ? canonical[idx] : 0u;
  DepthStencilFragOut o;
  if ((hl.mode & 2u) && sp.is_depth == 2u && idx < sp.words) {
    o.depth = xe_host_depth_reconcile(w, lane[idx], (hl.mode >> 2u) & 1u);
  } else {
    o.depth = xe_depth_word_to_host(w, sp.is_depth);
  }
  o.stencil = xe_stencil(w);
  return o;
}
)MSL";
    // Only GPUs on the bit-plane pack compile this part; Apple GPUs never
    // build its pipelines.
    static const char* kShadowStencilExtractMsl = R"MSL(
// 2x/4x depth pack without the X32_Stencil8 view (MsaaStencilExtract): the
// target's stencil is cached per pixel (byte n = sample n) by one draw per
// stencil bit -- stencil EQUAL on that bit, early tests, at sample rate,
// ORing the bit into the pixel's word -- and the packs read it from there.
[[early_fragment_tests]] fragment void cache_stencil_bit_fs(
    DepthVOut in [[stage_in]],
    device atomic_uint* cache [[buffer(0)]],
    constant uint& width [[buffer(1)]],
    constant uint& bit [[buffer(3)]],
    uint sid [[sample_id]]) {
  uint2 px = uint2(in.pos.xy);
  atomic_fetch_or_explicit(&cache[px.y * width + px.x], bit << (8u * sid),
                           memory_order_relaxed);
}
kernel void pack_depth_ms_range_px_cached(
    depth2d_ms<float, access::read> tex [[texture(0)]],
    device uint* canonical [[buffer(0)]],
    constant SurfaceParams& sp [[buffer(1)]],
    constant AuthorityRangeParams& range [[buffer(2)]],
    constant HostLaneParams& hl [[buffer(3)]],
    device float* lane [[buffer(4)]],
    constant uint& first_pixel [[buffer(5)]],
    device const uint* cache [[buffer(7)]],
    constant uint& fill_axes [[buffer(8)]],
    uint2 tid [[thread_position_in_grid]]) {
  uint2 px = tid + xe_range_first_pixel(first_pixel);
  if (px.x >= tex.get_width() || px.y >= tex.get_height() ||
      !xe_authority_in_range(px.x, px.y, sp, 0u, range))
    return;
  uint idx0 = xe_authority_offset_bytes(px.x, px.y, sp, sp.is_depth, 0u,
                                        0u) >> 2;
  uint2 rpx = xe_pack_fill_pixel(px, fill_axes, tex.get_width(),
                                 tex.get_height());
  uint samples = tex.get_num_samples();
  uint cached = cache[rpx.y * tex.get_width() + rpx.x];
  for (uint ms = 0u; ms < samples; ++ms) {
    uint idx = xe_pixel_sample_word(
        idx0, xe_metal_sample_to_guest(sp.msaa, ms), 0u);
    if (idx >= sp.words) continue;
    float d = tex.read(rpx, ms);
    uint s = (cached >> (8u * ms)) & 0xFFu;
    canonical[idx] =
        xe_pack_depth_stencil(xe_host_to_depth_d24(d, sp.is_depth), s);
    if ((hl.mode & 1u) && sp.is_depth == 2u) lane[idx] = d;
  }
}
)MSL";
    std::string src = std::string(kEdramMsl) + kShadowAdapterMsl;
    if (MsaaStencilExtract(device)) {
      src += kShadowStencilExtractMsl;
    }
    id<MTLLibrary> lib = [device
        newLibraryWithSource:[NSString stringWithUTF8String:src.c_str()]
                     options:EdramMslCompileOptions(
                                 edram_tile_width_samples(),
                                 edram_tile_height_samples())
                       error:&err];
    if (!lib) {
      XELOGE("MetalShadow: kEdramMsl failed to compile: {}",
             err ? err.localizedDescription.UTF8String : "?");
      shadow_pipelines_[sample_count] = ShadowDepthPipelines{};  // poison
      return nullptr;
    }
    shadow_depth_library_ = (__bridge_retained void*)lib;
  }
  id<MTLLibrary> lib = (__bridge id<MTLLibrary>)shadow_depth_library_;
  bool ms = sample_count > 1;
  NSError* err = nil;
  MTLRenderPipelineDescriptor* rpd = [[MTLRenderPipelineDescriptor alloc] init];
  rpd.vertexFunction = [lib newFunctionWithName:@"xe_depth_vs"];
  rpd.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
  rpd.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
  rpd.rasterSampleCount = sample_count;
  id<MTLComputePipelineState> pack_range =
      ms ? nil
         : xe::ui::metal::NewComputePipeline(
             device, [lib newFunctionWithName:@"pack_depth_range"], &err);
  id<MTLRenderPipelineState> mat_depth_range = nil;
  id<MTLRenderPipelineState> mat_sten_range = nil;
  id<MTLComputePipelineState> pack_ms_range_px = nil;
  id<MTLRenderPipelineState> mat_depth_ms_range = nil;
  id<MTLRenderPipelineState> mat_sten_ms_range = nil;
  if (!ms) {
    rpd.fragmentFunction = [lib newFunctionWithName:@"materialize_depth_range_fs"];
    mat_depth_range = [device newRenderPipelineStateWithDescriptor:rpd
                                                             error:&err];
    rpd.fragmentFunction = [lib newFunctionWithName:@"materialize_sten_range_fs"];
    mat_sten_range = [device newRenderPipelineStateWithDescriptor:rpd
                                                            error:&err];
  } else {
    pack_ms_range_px = xe::ui::metal::NewComputePipeline(
        device, [lib newFunctionWithName:@"pack_depth_ms_range_px"], &err);
    rpd.fragmentFunction =
        [lib newFunctionWithName:@"materialize_depth_ms_range_fs"];
    mat_depth_ms_range =
        [device newRenderPipelineStateWithDescriptor:rpd error:&err];
    rpd.fragmentFunction =
        [lib newFunctionWithName:@"materialize_sten_ms_range_fs"];
    mat_sten_ms_range =
        [device newRenderPipelineStateWithDescriptor:rpd error:&err];
  }
  // Single-pass depth+stencil export materialize (warn-only: the encoders fall
  // back to the depth + bit-plane passes when absent).
  id<MTLRenderPipelineState> mat_depth_sten_range = nil;
  {
    NSError* export_err = nil;
    rpd.fragmentFunction = [lib
        newFunctionWithName:(ms ? @"materialize_depth_sten_ms_range_fs"
                                : @"materialize_depth_sten_range_fs")];
    mat_depth_sten_range =
        rpd.fragmentFunction
            ? [device newRenderPipelineStateWithDescriptor:rpd
                                                     error:&export_err]
            : nil;
    if (!mat_depth_sten_range) {
      XELOGW("MetalShadow: stencil-export materialize pipeline failed "
             "sc={}: {}",
             sample_count,
             export_err ? export_err.localizedDescription.UTF8String : "?");
    }
  }
  if ((!ms && (!pack_range || !mat_depth_range || !mat_sten_range)) ||
      (ms && (!pack_ms_range_px || !mat_depth_ms_range || !mat_sten_ms_range))) {
    XELOGE("MetalShadow: pipeline build failed sc={}: {}", sample_count,
           err ? err.localizedDescription.UTF8String : "?");
    shadow_pipelines_[sample_count] = ShadowDepthPipelines{};  // poison
    return nullptr;
  }
  // Stage B lane refresh (warn-only: reconciliation fails closed to the pure
  // materialize when the pipeline is absent).
  id<MTLComputePipelineState> lane_store = xe::ui::metal::NewComputePipeline(
      device,
      [lib newFunctionWithName:(ms ? @"lane_store_ms_range"
                                   : @"lane_store_range")],
      &err);
  if (!lane_store) {
    XELOGW("MetalShadow: lane_store pipeline build failed sc={}: {}",
           sample_count,
           err ? err.localizedDescription.UTF8String : "?");
  }
  // Stencil-view-free depth pack for MsaaStencilExtract (warn-only: the pack
  // falls back to the X32_Stencil8 view when absent).
  id<MTLRenderPipelineState> or_stencil = nil;
  id<MTLComputePipelineState> pack_cached_px = nil;
  if (ms && MsaaStencilExtract(device)) {
    NSError* extract_err = nil;
    MTLRenderPipelineDescriptor* epd =
        [[MTLRenderPipelineDescriptor alloc] init];
    epd.vertexFunction = [lib newFunctionWithName:@"xe_depth_vs"];
    epd.fragmentFunction = [lib newFunctionWithName:@"cache_stencil_bit_fs"];
    epd.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    epd.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    epd.rasterSampleCount = sample_count;
    or_stencil = [device newRenderPipelineStateWithDescriptor:epd
                                                        error:&extract_err];
    pack_cached_px = xe::ui::metal::NewComputePipeline(
        device,
        [lib newFunctionWithName:@"pack_depth_ms_range_px_cached"],
        &extract_err);
    if (!or_stencil || !pack_cached_px) {
      XELOGW("MetalShadow: MSAA stencil extraction pipelines failed sc={}: {}",
             sample_count,
             extract_err ? extract_err.localizedDescription.UTF8String : "?");
      or_stencil = nil;
      pack_cached_px = nil;
    }
  }
  ShadowDepthPipelines p;
  p.sample_count = sample_count;

  if (or_stencil) {
    p.extract_sten = (__bridge_retained void*)or_stencil;
    p.pack_ms_range_px_cached = (__bridge_retained void*)pack_cached_px;
    for (uint32_t b = 0; b < 8; ++b) {
      MTLDepthStencilDescriptor* eds = [[MTLDepthStencilDescriptor alloc] init];
      eds.depthCompareFunction = MTLCompareFunctionAlways;
      eds.depthWriteEnabled = NO;
      MTLStencilDescriptor* es = [[MTLStencilDescriptor alloc] init];
      es.stencilCompareFunction = MTLCompareFunctionEqual;
      es.readMask = 1u << b;
      es.writeMask = 0;
      eds.frontFaceStencil = es;
      eds.backFaceStencil = es;
      p.extract_states[b] = (__bridge_retained void*)[device
          newDepthStencilStateWithDescriptor:eds];
    }
  }
  p.lane_store = (__bridge_retained void*)lane_store;
  p.pack_range = pack_range ? (__bridge_retained void*)pack_range : nullptr;
  p.mat_depth_range =
      mat_depth_range ? (__bridge_retained void*)mat_depth_range : nullptr;
  p.mat_depth_sten_range = mat_depth_sten_range
                               ? (__bridge_retained void*)mat_depth_sten_range
                               : nullptr;
  p.mat_sten_range =
      mat_sten_range ? (__bridge_retained void*)mat_sten_range : nullptr;
  p.pack_ms_range_px =
      pack_ms_range_px ? (__bridge_retained void*)pack_ms_range_px : nullptr;
  p.mat_depth_ms_range = mat_depth_ms_range
                             ? (__bridge_retained void*)mat_depth_ms_range
                             : nullptr;
  p.mat_sten_ms_range = mat_sten_ms_range
                            ? (__bridge_retained void*)mat_sten_ms_range
                            : nullptr;
  // Depth pass writes depth AND REPLACEs stencil to 0 (stencilRef 0) so the
  // bit-plane passes fully replace stencil -- the partial-write lesson from the
  // conformance mixed-sequence test, kept here so the substrate behaves the same.
  MTLDepthStencilDescriptor* dsd = [[MTLDepthStencilDescriptor alloc] init];
  dsd.depthCompareFunction = MTLCompareFunctionAlways;
  dsd.depthWriteEnabled = YES;
  MTLStencilDescriptor* zs = [[MTLStencilDescriptor alloc] init];
  zs.stencilCompareFunction = MTLCompareFunctionAlways;
  zs.depthStencilPassOperation = MTLStencilOperationReplace;
  zs.writeMask = 0xFF;
  dsd.frontFaceStencil = zs;
  dsd.backFaceStencil = zs;
  p.depth_state =
      (__bridge_retained void*)[device newDepthStencilStateWithDescriptor:dsd];
  for (uint32_t b = 0; b < 8; ++b) {
    MTLDepthStencilDescriptor* bds = [[MTLDepthStencilDescriptor alloc] init];
    bds.depthCompareFunction = MTLCompareFunctionAlways;
    bds.depthWriteEnabled = NO;
    MTLStencilDescriptor* bs = [[MTLStencilDescriptor alloc] init];
    bs.stencilCompareFunction = MTLCompareFunctionAlways;
    bs.depthStencilPassOperation = MTLStencilOperationReplace;
    bs.writeMask = 1u << b;
    bds.frontFaceStencil = bs;
    bds.backFaceStencil = bs;
    p.bit_states[b] =
        (__bridge_retained void*)[device newDepthStencilStateWithDescriptor:bds];
  }
  auto ins = shadow_pipelines_.emplace(sample_count, p);
  return &ins.first->second;
}

// 2x/4x packs to canonical EDRAM run one thread per pixel, packing all of its
// samples (2026-10-29; GTA IV at 2x2 on the M4 mini 19.0 -> 21.3 fps).
// 2x/4x depth
// packs take stencil from stencil-test bit planes instead of an X32_Stencil8
// view on pre-Metal 3 GPUs: on the Radeon Pro 580X (Polaris) reading a
// multisampled stencil view (from compute or fragment shaders) intermittently
// wedges the GPU (~26 s command buffer ->
// kIOAccelCommandBufferCallbackErrorTimeout, then every frame; RDR ~90% of
// five-minute runs with texture heaps off). The bit planes need a render pass
// on the depth target, which costs like a decompression on AMD, so they fill a
// per-target stencil cache reused until the target is drawn to (USF4 packs ~220
// times a frame, 96% without a draw in between): USF4 60 fps (60 before), Gears
// 3 19.5 (20.4). The cache's rewrites wait on a fence the reading packs update:
// a reused intermediate was rewritten before an earlier pack read it on the RX
// 6900 XT. (The view read in an attachment-less
// fragment pass wedged the 580X too.)
enum class MsaaDepthPackMode { kCompute, kBits };
static MsaaDepthPackMode GetMsaaDepthPackMode(id<MTLDevice> device) {
  static const MsaaDepthPackMode mode = [device] {
    bool metal3 = false;
    if (@available(macOS 13.0, *)) {
      metal3 = [device supportsFamily:MTLGPUFamilyMetal3];
    }
    return !metal3 && ![device supportsFamily:MTLGPUFamilyApple7]
               ? MsaaDepthPackMode::kBits
               : MsaaDepthPackMode::kCompute;
  }();
  return mode;
}
bool MsaaStencilExtract(id<MTLDevice> device) {
  return GetMsaaDepthPackMode(device) == MsaaDepthPackMode::kBits;
}

// Depth materialize writes the stencil byte from the fragment shader
// ([[stencil]] export) in the depth pass instead of eight bit-plane passes.
// XE_METAL_STENCIL_EXPORT=0 is the exact rollback to the bit-plane passes.
bool MetalRenderTargetCache::EncodeCanonicalDepthMaterializeRange(
    const void* command_buffer, RenderTarget* render_target,
    void* target_texture, const ShadowDepthPipelines* pipelines, bool msaa,
    uint32_t start_tiles, uint32_t end_tiles) {
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  id<MTLTexture> texture = (__bridge id<MTLTexture>)target_texture;
  const EdramSurfaceParams params = SurfaceParams(target->key());
  const RangeParams range{start_tiles, end_tiles};
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  // Stage B provenance join: dest-keyed, intersection-clipped selection, and
  // a lane refresh from each SELECTED source encoded BEFORE the render pass
  // (compute cannot interleave with it). A failed refresh drops its record —
  // reconciliation fails closed to the pure materialize.
  std::vector<MetalTwoSourceRecord> two_source =
      MetalSelectTwoSourceIntersections(two_source_records_,
                                        target->key().key, start_tiles,
                                        end_tiles);
  if (HostLaneMode(/*materialize=*/true) == 0u) {
    two_source.clear();
  }
  if (MetalDropOverlappingTwoSourceRecords(&two_source)) {
    // The shared planner walks disjoint ownership ranges per destination, so
    // this is an invariant violation, not expected traffic. The overlapping
    // later records were dropped (their tiles materialize pure guest words).
    XELOGE(
        "MetalRenderTargetCache: overlapping same-destination two-source "
        "records dropped (planner disjointness invariant violated)");
    assert_always();
  }
  for (size_t i = 0; i < two_source.size();) {
    if (EncodeLaneRefresh(command_buffer, two_source[i])) {
      ++i;
    } else {
      two_source.erase(two_source.begin() + i);
    }
  }
  const CanonicalRows rows =
      RangeRows(target->key(), start_tiles, end_tiles, texture.height);
  if (!rows.end) {
    return false;
  }
  const bool stencil_export =
      CanonicalStencilExportEnabled() && pipelines->mat_depth_sten_range;
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  pass.renderTargetWidth = texture.width;
  pass.renderTargetHeight = rows.end;
  pass.depthAttachment.texture = texture;
  pass.depthAttachment.loadAction =
      rows.full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
  pass.depthAttachment.storeAction = MTLStoreActionStore;
  pass.stencilAttachment.texture = texture;
  pass.stencilAttachment.loadAction =
      (rows.full_cover && stencil_export) ? MTLLoadActionDontCare
                                     : MTLLoadActionLoad;
  pass.stencilAttachment.storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> encoder =
      [command renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  encoder.label = msaa ? @"rtcache:canonical-depth-materialize-msaa-range"
                       : @"rtcache:canonical-depth-materialize-range";
  [encoder setScissorRect:MTLScissorRect{0, rows.start, texture.width,
                                         rows.end - rows.start}];
  // With stencil export the first pass writes every depth sample and its
  // complete stencil byte. Otherwise it replaces stencil with zero and eight
  // masked REPLACE passes reconstruct the byte per sample.
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)(
                                      stencil_export
                                          ? pipelines->mat_depth_sten_range
                                      : msaa ? pipelines->mat_depth_ms_range
                                             : pipelines->mat_depth_range)];
  [encoder setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                    pipelines->depth_state];
  [encoder setStencilReferenceValue:0];
  [encoder setFragmentBuffer:canonical offset:0 atIndex:0];
  [encoder setFragmentBytes:&params length:sizeof(params) atIndex:1];
  [encoder setFragmentBytes:&range length:sizeof(range) atIndex:2];
  const bool single_two_source =
      two_source.size() == 1 &&
      two_source[0].start_tiles <= start_tiles &&
      two_source[0].end_tiles >= end_tiles;
  {
    // Base materialize is ALWAYS the pure guest-word path unless a single
    // two-source record covers the entire range, in which case folding its
    // hl_mode here avoids drawing the full-screen triangle twice.
    uint32_t hl_mode =
        single_two_source ? HostLaneMode(/*materialize=*/true) : 0u;
    [encoder setFragmentBytes:&hl_mode length:sizeof(hl_mode) atIndex:3];
    [encoder setFragmentBuffer:(__bridge id<MTLBuffer>)EnsureHostLaneBuffer(
                                   (__bridge void*)texture.device)
                        offset:0
                       atIndex:4];
  }
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  // Per-intersection reconcile draws: rp narrowed to the EXACT two-source
  // intersection (the fs discards outside rp), lane freshly holding the
  // selected source's provenance. Overwrites the base draw's depth there.
  if (!single_two_source) {
    for (const MetalTwoSourceRecord& ts : two_source) {
      RangeParams ts_range{ts.start_tiles, ts.end_tiles};
      uint32_t ts_mode = HostLaneMode(/*materialize=*/true);
      [encoder setFragmentBytes:&ts_range length:sizeof(ts_range) atIndex:2];
      [encoder setFragmentBytes:&ts_mode length:sizeof(ts_mode) atIndex:3];
      [encoder drawPrimitives:MTLPrimitiveTypeTriangle
                  vertexStart:0
                  vertexCount:3];
    }
  }
  if (stencil_export) {
    [encoder endEncoding];
    return true;
  }
  if (!two_source.empty() && !single_two_source) {
    // Restore the full-range rp for the stencil bit-plane passes.
    [encoder setFragmentBytes:&range length:sizeof(range) atIndex:2];
  }
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)(
                                      msaa ? pipelines->mat_sten_ms_range
                                           : pipelines->mat_sten_range)];
  [encoder setStencilReferenceValue:0xFF];
  for (uint32_t bit_index = 0; bit_index < 8u; ++bit_index) {
    uint32_t bit = 1u << bit_index;
    [encoder setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                      pipelines->bit_states[bit_index]];
    [encoder setFragmentBytes:&bit length:sizeof(bit) atIndex:3];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle
                 vertexStart:0
                 vertexCount:3];
  }
  [encoder endEncoding];
  return true;
}

bool MetalRenderTargetCache::EncodeCanonicalDepthMaterialize(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_buffer ||
      !render_target || !render_target->key().is_depth ||
      (render_target->key().msaa_samples != xenos::MsaaSamples::k1X &&
       static_cast<MetalRenderTarget*>(render_target)->msaa_texture() !=
           nullptr)) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  if (start_tiles <= target->key().base_tiles &&
      end_tiles > target->key().base_tiles) {
    target->set_half_pixel_offset_fill_axes(0);
  }
  id<MTLTexture> texture = (__bridge id<MTLTexture>)target->texture();
  const ShadowDepthPipelines* pipelines = EnsureShadowDepthPipelines(1u);
  if (!texture || !pipelines || !pipelines->mat_depth_range ||
      !pipelines->mat_sten_range) {
    return false;
  }
  return EncodeCanonicalDepthMaterializeRange(
      command_buffer, target, (__bridge void*)texture, pipelines,
      /*msaa=*/false, start_tiles, end_tiles);
}

bool MetalRenderTargetCache::EncodeCanonicalDepthPack(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_buffer ||
      !render_target || !render_target->key().is_depth ||
      (render_target->key().msaa_samples != xenos::MsaaSamples::k1X &&
       static_cast<MetalRenderTarget*>(render_target)->msaa_texture() !=
           nullptr)) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  id<MTLTexture> texture = (__bridge id<MTLTexture>)target->texture();
  const ShadowDepthPipelines* pipelines = EnsureShadowDepthPipelines(1u);
  if (!texture || !pipelines || !pipelines->pack_range) {
    return false;
  }
  id<MTLTexture> stencil = (__bridge id<MTLTexture>)target->EnsureStencilView(false);
  if (!stencil) {
    return false;
  }
  uint32_t depth_format =
      target->key().GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8
          ? 2u
          : 1u;
  const EdramSurfaceParams params = SurfaceParams(target->key());
  const RangeParams range{start_tiles, end_tiles};
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)pipelines->pack_range;
  void* const pack_encoder = BeginPackEncoder(command_buffer);
  id<MTLComputeCommandEncoder> encoder =
      (__bridge id<MTLComputeCommandEncoder>)pack_encoder;
  encoder.label = @"rtcache:canonical-depth-pack-range";
  [encoder setComputePipelineState:pipeline];
  [encoder setTexture:texture atIndex:0];
  [encoder setTexture:stencil atIndex:1];
  [encoder setBuffer:canonical offset:0 atIndex:0];
  [encoder setBytes:&params length:sizeof(params) atIndex:1];
  [encoder setBytes:&range length:sizeof(range) atIndex:2];
  {
    uint32_t hl_mode = HostLaneMode(/*materialize=*/false);
    const uint32_t count =
        std::min<uint32_t>(end_tiles - start_tiles, xenos::kEdramTileCount);
    uint32_t i = 0;
    while (i < count && !tile_stencil_nonzero_[(start_tiles + i) &
                                               (xenos::kEdramTileCount - 1u)]) {
      ++i;
    }
    if (i == count) {
      hl_mode |= 2u;  // The whole range's stencil is zero.
    }
    [encoder setBytes:&hl_mode length:sizeof(hl_mode) atIndex:3];
    [encoder setBuffer:(__bridge id<MTLBuffer>)EnsureHostLaneBuffer(
                           (__bridge void*)command.device)
                offset:0
               atIndex:4];
  }
  NSUInteger thread_width = pipeline.threadExecutionWidth;
  NSUInteger thread_height = std::min<NSUInteger>(
      std::max<NSUInteger>(1, pipeline.maxTotalThreadsPerThreadgroup /
                                  thread_width),
      8);
  const CanonicalRows rows =
      RangeRows(target->key(), start_tiles, end_tiles, texture.height);
  if (!rows.end) {
    EndPackEncoder(pack_encoder);
    return false;
  }
  const uint32_t fill_axes = ScaledFillAxes(*target);
  const uint32_t first_pixel = rows.first_pixel();
  [encoder setBytes:&first_pixel length:sizeof(first_pixel) atIndex:7];
  [encoder setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
  [encoder dispatchThreads:MTLSizeMake(rows.width(texture.width),
                                       rows.end - rows.start, 1)
      threadsPerThreadgroup:MTLSizeMake(thread_width, thread_height, 1)];
  EndPackEncoder(pack_encoder);
  if ((HostLaneMode(/*materialize=*/false) & 1u) && depth_format == 2u) {
    NoteLaneOwner(target, start_tiles, end_tiles);
  }
  return true;
}

const MetalRenderTargetCache::ShadowDepthPipelines*
MetalRenderTargetCache::MsaaDepthPipelines(const void* command_buffer,
                                           RenderTarget* render_target) {
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_buffer ||
      !render_target || !render_target->key().is_depth ||
      render_target->key().msaa_samples == xenos::MsaaSamples::k1X) {
    return nullptr;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  const uint32_t samples = target->sample_count();
  return target->msaa_texture() && (samples == 2u || samples == 4u)
             ? EnsureShadowDepthPipelines(samples)
             : nullptr;
}

bool MetalRenderTargetCache::EncodeCanonicalDepthMsaaMaterialize(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  if (render_target) {
    auto* materialized = static_cast<MetalRenderTarget*>(render_target);
    if (start_tiles <= materialized->key().base_tiles &&
        end_tiles > materialized->key().base_tiles) {
      materialized->set_half_pixel_offset_fill_axes(0);
    }
    InvalidateMsaaStencilCache(materialized->msaa_texture(),
                               kMsaaStencilMaterialize);
  }
  const ShadowDepthPipelines* pipelines =
      MsaaDepthPipelines(command_buffer, render_target);
  if (!pipelines) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  id<MTLTexture> texture = (__bridge id<MTLTexture>)target->msaa_texture();
  return EncodeCanonicalDepthMaterializeRange(
      command_buffer, target, (__bridge void*)texture, pipelines,
      /*msaa=*/true, start_tiles, end_tiles);
}

bool MetalRenderTargetCache::EncodeCanonicalDepthMsaaPack(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  const ShadowDepthPipelines* pipelines =
      MsaaDepthPipelines(command_buffer, render_target);
  if (!pipelines) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  id<MTLTexture> texture = (__bridge id<MTLTexture>)target->msaa_texture();
  uint32_t depth_format =
      target->key().GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8
          ? 2u
          : 1u;
  const EdramSurfaceParams params = SurfaceParams(target->key());
  const RangeParams range{start_tiles, end_tiles};
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  const CanonicalRows rows =
      RangeRows(target->key(), start_tiles, end_tiles, texture.height);
  if (!rows.end) {
    return false;
  }
  if (rows.start >= rows.end) {
    return true;
  }
  // Devices where reading a 2x/4x stencil view can wedge the GPU
  // (MsaaStencilExtract) read stencil from the target's bit-plane cache.
  const bool extract =
      MsaaStencilExtract(texture.device) && pipelines->extract_sten;
  id<MTLTexture> stencil = nil;
  id<MTLBuffer> stencil_cache = nil;
  id<MTLFence> stencil_cache_fence = nil;
  if (extract) {
    // The per-pixel stencil cache: rebuilt by the bit planes after the target
    // was drawn to or materialized, then read by every pack until then (USF4
    // packs a target ~220 times a frame, 96% with no draw in between, and the
    // bit-plane pass costs a render pass on the 2x/4x depth target).
    MsaaStencilCache& cache = msaa_stencil_caches_[(__bridge void*)texture];
    const uint64_t cache_bytes =
        uint64_t(texture.width) * texture.height * sizeof(uint32_t);
    if (!cache.buffer || cache.bytes < cache_bytes) {
      if (cache.buffer) {
        deferred_texture_releases_.emplace_back(
            command_processor_.CurrentEncodingSubmission(), cache.buffer);
      }
      id<MTLBuffer> created =
          [texture.device newBufferWithLength:cache_bytes
                                      options:MTLResourceStorageModePrivate];
      if (!created) {
        return false;
      }
      created.label = @"rtcache:msaa-stencil-cache";
      cache.buffer = (__bridge_retained void*)created;
      cache.bytes = cache_bytes;
      cache.valid = false;
      cache.why = kMsaaStencilNew;
      if (!cache.fence) {
        cache.fence = (__bridge_retained void*)[texture.device newFence];
      }
    }
    stencil_cache = (__bridge id<MTLBuffer>)cache.buffer;
    stencil_cache_fence = (__bridge id<MTLFence>)cache.fence;
    uint32_t rows_start = rows.start;
    uint32_t rows_end = uint32_t(rows.end);
    // The first pack since an invalidation that misses rows of a valid cache
    // rebuilds only the rows between the valid range and its own (at most two
    // segments); a second miss rebuilds the whole target. Rebuild cost scales
    // with area on the Radeon Pro 580X: CoD4 packs about twice per draw and ran
    // 57.3 fps with whole-target rebuilds, 60.0 with the partial one; USF4
    // sweeps a target in bands between draws, where partial rebuilds for every
    // band rose from 18k to 424k rebuilds, 2026-11-07.
    uint32_t seg_start[2], seg_end[2];
    uint32_t segs = 0;
    uint32_t new_valid_start = rows_start, new_valid_end = rows_end;
    bool extended = cache.extended;
    if (!cache.valid) {
      seg_start[0] = rows_start;
      seg_end[0] = rows_end;
      segs = 1;
      extended = false;
    } else if (rows_start < cache.valid_start ||
               rows_end > cache.valid_end) {
      if (cache.extended) {
        seg_start[0] = 0;
        seg_end[0] = uint32_t(texture.height);
        segs = 1;
        new_valid_start = 0;
        new_valid_end = uint32_t(texture.height);
      } else {
        new_valid_start = std::min(rows_start, cache.valid_start);
        new_valid_end = std::max(rows_end, cache.valid_end);
        if (new_valid_start < cache.valid_start) {
          seg_start[segs] = new_valid_start;
          seg_end[segs] = cache.valid_start;
          ++segs;
        }
        if (new_valid_end > cache.valid_end) {
          seg_start[segs] = cache.valid_end;
          seg_end[segs] = new_valid_end;
          ++segs;
        }
        extended = true;
      }
    }
    if (segs) {
      ++msaa_stencil_cache_rebuilds_;
      ++msaa_stencil_rebuild_why_[cache.valid ? kMsaaStencilRows : cache.why];
      // Earlier packs read the cache; Metal did not order a later write
      // after such reads on the RX 6900 XT, so the clear waits on the fence
      // they update.
      id<MTLBlitCommandEncoder> clear = [command blitCommandEncoder];
      clear.label = @"rtcache:msaa-stencil-cache-clear";
      [clear waitForFence:stencil_cache_fence];
      const NSUInteger row_bytes = texture.width * sizeof(uint32_t);
      for (uint32_t i = 0; i < segs; ++i) {
        [clear fillBuffer:stencil_cache
                    range:NSMakeRange(seg_start[i] * row_bytes,
                                      (seg_end[i] - seg_start[i]) * row_bytes)
                    value:0];
      }
      [clear endEncoding];
      MTLRenderPassDescriptor* pass =
          [MTLRenderPassDescriptor renderPassDescriptor];
      pass.depthAttachment.texture = texture;
      pass.depthAttachment.loadAction = MTLLoadActionLoad;
      pass.depthAttachment.storeAction = MTLStoreActionStore;
      pass.stencilAttachment.texture = texture;
      pass.stencilAttachment.loadAction = MTLLoadActionLoad;
      pass.stencilAttachment.storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> bits = [command
          renderCommandEncoderWithDescriptor:
              metal::MetalApplyXenosSamplePositions(pass)];
      bits.label = @"rtcache:msaa-stencil-cache-bits";
      [bits setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                       pipelines->extract_sten];
      [bits setStencilReferenceValue:0xFF];
      [bits setFragmentBuffer:stencil_cache offset:0 atIndex:0];
      const uint32_t width = uint32_t(texture.width);
      [bits setFragmentBytes:&width length:sizeof(width) atIndex:1];
      for (uint32_t i = 0; i < segs; ++i) {
        [bits setScissorRect:MTLScissorRect{0, seg_start[i], texture.width,
                                            seg_end[i] - seg_start[i]}];
        for (uint32_t b = 0; b < 8; ++b) {
          const uint32_t bit = 1u << b;
          [bits setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                         pipelines->extract_states[b]];
          [bits setFragmentBytes:&bit length:sizeof(bit) atIndex:3];
          [bits drawPrimitives:MTLPrimitiveTypeTriangle
                   vertexStart:0
                   vertexCount:3];
        }
      }
      [bits endEncoding];
      cache.valid_start = new_valid_start;
      cache.valid_end = new_valid_end;
      cache.valid = true;
      cache.extended = extended;
    } else {
      ++msaa_stencil_cache_hits_;
    }
  } else {
    stencil =
        [texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    if (!stencil) {
      return false;
    }
  }
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)(
          extract ? pipelines->pack_ms_range_px_cached
                  : pipelines->pack_ms_range_px);
  id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
  encoder.label = @"rtcache:canonical-depth-pack-msaa-range";
  [encoder setComputePipelineState:pipeline];
  [encoder setTexture:texture atIndex:0];
  if (stencil) {
    [encoder setTexture:stencil atIndex:1];
  }
  [encoder setBuffer:canonical offset:0 atIndex:0];
  [encoder setBytes:&params length:sizeof(params) atIndex:1];
  [encoder setBytes:&range length:sizeof(range) atIndex:2];
  {
    uint32_t hl_mode = HostLaneMode(/*materialize=*/false);
    [encoder setBytes:&hl_mode length:sizeof(hl_mode) atIndex:3];
    [encoder setBuffer:(__bridge id<MTLBuffer>)EnsureHostLaneBuffer(
                           (__bridge void*)command.device)
                offset:0
               atIndex:4];
  }
  if (extract) {
    [encoder setBuffer:stencil_cache offset:0 atIndex:7];
  }
  NSUInteger thread_width = pipeline.threadExecutionWidth;
  NSUInteger thread_height =
      pipeline.maxTotalThreadsPerThreadgroup / thread_width;
  const uint32_t fill_axes = ScaledFillAxes(*target);
  const uint32_t first_pixel = rows.first_pixel();
  [encoder setBytes:&first_pixel length:sizeof(first_pixel) atIndex:5];
  [encoder setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
  [encoder dispatchThreads:MTLSizeMake(rows.width(texture.width),
                                       rows.end - rows.start, 1)
      threadsPerThreadgroup:MTLSizeMake(thread_width, thread_height, 1)];
  if (stencil_cache_fence) {
    [encoder updateFence:stencil_cache_fence];
  }
  [encoder endEncoding];
  if (extract && (++msaa_stencil_cache_packs_ & 0xFFFFu) == 0) {
    static const char* const kWhy[kMsaaStencilInvalidationCount] = {
        "new", "draw", "rows", "materialize", "replace",
        "clear-load", "shadow-cross", "depth-transfer", "cross-msaa",
        "color-to-depth", "resolve-clear", "off"};
    std::string why;
    for (uint32_t i = 0; i < kMsaaStencilInvalidationCount; ++i) {
      if (msaa_stencil_rebuild_why_[i]) {
        why += fmt::format(" {}={}", kWhy[i], msaa_stencil_rebuild_why_[i]);
      }
    }
    XELOGI("MetalMsaaStencilCache: {} packs, {} rebuilds, {} hits; rebuilt "
           "after:{}",
           msaa_stencil_cache_packs_, msaa_stencil_cache_rebuilds_,
           msaa_stencil_cache_hits_, why);
  }
  if ((HostLaneMode(/*materialize=*/false) & 1u) && depth_format == 2u) {
    NoteLaneOwner(target, start_tiles, end_tiles);
  }
  return true;
}

void MetalRenderTargetCache::PerformCrossMsaaTransfer(
    const void* command_buffer, RenderTarget* source_rt, RenderTarget* dest_rt,
    const Transfer& transfer) {
  InvalidateMsaaStencilCaches(kMsaaStencilCrossMsaa);
  auto* source = static_cast<MetalRenderTarget*>(source_rt);
  auto* dest = static_cast<MetalRenderTarget*>(dest_rt);
  // The half-height double-stack forensics: which draw triggers a cross-MSAA
  // transfer over which tiles (throttled; replay has dozens per frame).
  static uint32_t s_x2x_logs = 0;
  if (s_x2x_logs++ < 256) {
    id<MTLTexture> st = (__bridge id<MTLTexture>)source->texture();
    id<MTLTexture> dt = (__bridge id<MTLTexture>)dest->texture();
    XELOGW("MetalX2X @draw {}: {} ({}x{} tex={}) -> {} ({}x{} tex={}) "
           "tiles [{},{})",
           command_processor_.trace_draw_index(),
           source->key().GetDebugName(), st.width, st.height,
           (void*)source->texture(), dest->key().GetDebugName(), dt.width,
           dt.height, (void*)dest->texture(), transfer.start_tiles,
           transfer.end_tiles);
  }
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  bool is_depth = dest->key().is_depth != 0;
  if (!transfer_x2x_library_) {
    // Host->host, so no raw-word decode and no depth 40-column swap.
    transfer_x2x_library_ = (__bridge_retained void*)NewTransferLibrary(
        device, @XE_TRANSFER_MSL_COMMON R"METAL(
      fragment float4 xe_x2x_col_fs(VOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    constant XferParams& p [[buffer(0)]]) {
        return src.read(xe_xfer_src(uint2(in.pos.xy), p, false), 0);
      }
      fragment DepthOut xe_x2x_dep_fs(VOut in [[stage_in]],
                                      depth2d<float> src [[texture(0)]],
                                      constant XferParams& p [[buffer(0)]]) {
        return {src.read(xe_xfer_src(uint2(in.pos.xy), p, false))};
      }
      // Stencil bit-plane pass (source stencil sampled via an X32_Stencil8
      // view bound as texture2d<uint>); same masked-REPLACE scheme as c2d.
      fragment void xe_x2x_sten_fs(VOut in [[stage_in]],
                                   texture2d<uint> src [[texture(0)]],
                                   constant XferParams& p [[buffer(0)]]) {
        uint2 sp = xe_xfer_src(uint2(in.pos.xy), p, false);
        if ((src.read(sp, 0).r & p.value) == 0u) {
          discard_fragment();
        }
      }
    )METAL", "x2x transfer");
    if (!transfer_x2x_library_) {
      return;
    }
  }
  id<MTLLibrary> lib = (__bridge id<MTLLibrary>)transfer_x2x_library_;
  void* pipeline = nullptr;
  if (is_depth) {
    if (!transfer_x2x_depth_pipeline_) {
      transfer_x2x_depth_pipeline_ =
          NewTransferPipeline(lib, @"xe_x2x_dep_fs", MTLPixelFormatInvalid);
      if (!transfer_x2x_depth_pipeline_) {
        return;
      }
      // The depth pass also zeroes the rect's stencil (REPLACE ref=0) as the
      // base the bit passes below OR the source stencil into.
      transfer_x2x_depth_state_ = NewReplaceDepthStencilState(device);
      transfer_x2x_sten_pipeline_ =
          NewTransferPipeline(lib, @"xe_x2x_sten_fs", MTLPixelFormatInvalid);
      EnsureStencilBitStates();
    }
    pipeline = transfer_x2x_depth_pipeline_;
  } else {
    uint64_t fmt = dest->pixel_format();
    auto it = transfer_x2x_color_pipelines_.find(fmt);
    if (it == transfer_x2x_color_pipelines_.end()) {
      it = transfer_x2x_color_pipelines_
               .emplace(fmt, NewTransferPipeline(lib, @"xe_x2x_col_fs",
                                                 (MTLPixelFormat)fmt))
               .first;
    }
    pipeline = it->second;
  }
  if (!pipeline) {
    return;
  }
  const TransferParams params =
      MakeTransferParams(source->key(), dest->key(), transfer.start_tiles,
                         transfer.end_tiles, 0);
  id<MTLRenderCommandEncoder> enc = [cb
      renderCommandEncoderWithDescriptor:MetalApplyXenosSamplePositions(
                                             NewTransferPass(dest->texture(), is_depth))];
  enc.label = @"rtcache:transfer-crossmsaa";
  if (is_depth) {
    [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                  transfer_x2x_depth_state_];
    [enc setStencilReferenceValue:0];  // depth pass zeroes the rect's stencil.
  }
  id<MTLTexture> src_tex = (__bridge id<MTLTexture>)source->texture();
  DrawTransfer(enc, pipeline, src_tex, params);
  if (is_depth && transfer_x2x_sten_pipeline_ && stencil_bit_states_[0]) {
    // Transfer the source stencil plane: 8 masked REPLACE passes reading an
    // X32_Stencil8 view of the source (texture2d<uint>, .r = stencil).
    id<MTLTexture> sten_view = [src_tex
        newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    static uint32_t s_view_logs = 0;
    if (!sten_view && s_view_logs++ < 4) {
      XELOGE("MetalX2X: X32_Stencil8 view creation FAILED (usage flags?)");
    }
    if (sten_view) {
      DrawTransferStencilBits(enc, transfer_x2x_sten_pipeline_,
                              stencil_bit_states_, sten_view, params);
    }
  }
  [enc endEncoding];
}

// General color->color transfer with format conversion through the raw EDRAM
// word. Source texel -> 32-bit word (per source host format) -> dest texel
// (per dest format), with the same dest-pixel -> tile -> source-pixel remap
// as the cross-MSAA pass, so one pipeline handles reinterpret, cross-MSAA,
// and both combined. Format values are the Xenos storage-format enum and the
// conversion itself comes from the shared canonical MSL: 0=RGBA8, 2=RGB10A2,
// 3=RGBA16F holding 7e3-packed k_2_10_10_10_FLOAT, 14=R32Float.
void MetalRenderTargetCache::PerformColorConvertTransfer(
    const void* command_buffer, RenderTarget* source_rt, RenderTarget* dest_rt,
    const Transfer& transfer) {
  auto* source = static_cast<MetalRenderTarget*>(source_rt);
  auto* dest = static_cast<MetalRenderTarget*>(dest_rt);
  auto fmt_class = [](uint64_t pf) -> int32_t {
    switch ((MTLPixelFormat)pf) {
      case MTLPixelFormatRGBA8Unorm:
        return uint32_t(xenos::ColorRenderTargetFormat::k_8_8_8_8);
      case MTLPixelFormatRGBA16Unorm:
        return uint32_t(xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA);
      case MTLPixelFormatR32Float:
        return uint32_t(xenos::ColorRenderTargetFormat::k_32_FLOAT);
      case MTLPixelFormatRGBA16Float:
        return uint32_t(xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT);
      case MTLPixelFormatRGB10A2Unorm:
        return uint32_t(xenos::ColorRenderTargetFormat::k_2_10_10_10);
      default:
        return -1;
    }
  };
  int32_t src_fmt = fmt_class(source->pixel_format());
  int32_t dst_fmt = fmt_class(dest->pixel_format());
  if (src_fmt < 0 || dst_fmt < 0) {
    static uint32_t s_conv_skips = 0;
    if (s_conv_skips++ < 8) {
      XELOGW("MetalRenderTargetCache: conv transfer unsupported format {} -> {}",
             source->pixel_format(), dest->pixel_format());
    }
    return;
  }
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!transfer_conv_library_) {
    NSString* shared = [NSString stringWithUTF8String:kEdramMsl];
    transfer_conv_library_ = (__bridge_retained void*)NewTransferLibrary(
        device, [shared stringByAppendingString:@XE_TRANSFER_MSL_COMMON R"METAL(
      fragment float4 xe_conv_fs(VOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 constant XferParams& p [[buffer(0)]],
                                 constant uint& dst_fmt [[buffer(1)]]) {
        float4 c = src.read(xe_xfer_src(uint2(in.pos.xy), p, false), 0);
        return xe_unpack_color32_working(
            xe_pack_color32_working(c, p.value), dst_fmt);
      }
    )METAL"], "conv transfer");
    if (!transfer_conv_library_) {
      return;
    }
  }
  uint64_t pipe_key = dest->pixel_format();
  auto it = transfer_conv_pipelines_.find(pipe_key);
  if (it == transfer_conv_pipelines_.end()) {
    it = transfer_conv_pipelines_
             .emplace(pipe_key,
                      NewTransferPipeline(
                          (__bridge id<MTLLibrary>)transfer_conv_library_,
                          @"xe_conv_fs", (MTLPixelFormat)pipe_key))
             .first;
  }
  if (!it->second) {
    return;
  }
  static uint32_t s_conv_logs = 0;
  if (s_conv_logs++ < 64) {
    XELOGW("MetalXferConv @draw {}: {} -> {} tiles [{},{}) fmt {}->{}",
           command_processor_.trace_draw_index(),
           source->key().GetDebugName(), dest->key().GetDebugName(),
           transfer.start_tiles, transfer.end_tiles, src_fmt, dst_fmt);
  }
  const TransferParams params =
      MakeTransferParams(source->key(), dest->key(), transfer.start_tiles,
                         transfer.end_tiles, uint32_t(src_fmt));
  uint32_t dst_fmt_u = uint32_t(dst_fmt);
  id<MTLRenderCommandEncoder> enc = [cb
      renderCommandEncoderWithDescriptor:MetalApplyXenosSamplePositions(
                                             NewTransferPass(dest->texture(), false))];
  enc.label = @"rtcache:transfer-convert";
  [enc setFragmentBytes:&dst_fmt_u length:sizeof(dst_fmt_u) atIndex:1];
  DrawTransfer(enc, it->second, (__bridge id<MTLTexture>)source->texture(),
               params);
  [enc endEncoding];
}

// Lazily creates the 8 per-bit stencil-write states shared by the c2d and x2x
// stencil rebuild passes: func ALWAYS, REPLACE on pass (the fragment shader
// discards where the source bit is clear), write mask = that bit.
void MetalRenderTargetCache::EnsureStencilBitStates() {
  if (stencil_bit_states_[0]) {
    return;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  for (uint32_t bit = 0; bit < 8; ++bit) {
    MTLDepthStencilDescriptor* bds = [[MTLDepthStencilDescriptor alloc] init];
    bds.depthCompareFunction = MTLCompareFunctionAlways;
    bds.depthWriteEnabled = NO;
    MTLStencilDescriptor* bsten = [[MTLStencilDescriptor alloc] init];
    bsten.stencilCompareFunction = MTLCompareFunctionAlways;
    bsten.depthStencilPassOperation = MTLStencilOperationReplace;
    bsten.stencilFailureOperation = MTLStencilOperationKeep;
    bsten.depthFailureOperation = MTLStencilOperationReplace;
    bsten.writeMask = 1u << bit;
    bds.frontFaceStencil = bsten;
    bds.backFaceStencil = bsten;
    stencil_bit_states_[bit] =
        (__bridge_retained void*)[device newDepthStencilStateWithDescriptor:bds];
  }
}

void MetalRenderTargetCache::PerformColorToDepthTransfer(
    const void* command_buffer, RenderTarget* source_rt, RenderTarget* dest_rt,
    const Transfer& transfer) {
  InvalidateMsaaStencilCaches(kMsaaStencilColorToDepth);
  auto* source = static_cast<MetalRenderTarget*>(source_rt);
  auto* dest = static_cast<MetalRenderTarget*>(dest_rt);
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!transfer_c2d_pipeline_) {
    id<MTLLibrary> lib = NewTransferLibrary(
        device, @XE_TRANSFER_MSL_COMMON XE_TRANSFER_MSL_DEPTH R"METAL(
      fragment DepthOut xe_xfer_c2d_fs(VOut in [[stage_in]],
                                       texture2d<float> src [[texture(0)]],
                                       constant XferParams& p [[buffer(0)]]) {
        float4 c = src.read(xe_xfer_src(uint2(in.pos.xy), p, true), 0);
        uint d24 = xe_rgba8_word(c) >> 8;  // Depth in bits [8,32).
        return {p.value != 0u ? xe_f20e4_to_f32(d24) * 0.5f
                              : xe_unorm24_to_f32(d24)};
      }
      // Stencil bit-plane pass: survives (and lets the stencil REPLACE op set
      // writemask's bit) only where the source word's stencil byte has the bit
      // p.value set. No depth/color output; Metal has no shader stencil
      // export, so the byte transfers as 8 masked REPLACE passes.
      fragment void xe_xfer_c2d_sten_fs(VOut in [[stage_in]],
                                        texture2d<float> src [[texture(0)]],
                                        constant XferParams& p [[buffer(0)]]) {
        float4 c = src.read(xe_xfer_src(uint2(in.pos.xy), p, true), 0);
        uint stencil = uint(round(c.r * 255.0));  // guest byte0 = stencil.
        if ((stencil & p.value) == 0u) {
          discard_fragment();
        }
      }
    )METAL", "c2d transfer");
    transfer_c2d_pipeline_ =
        NewTransferPipeline(lib, @"xe_xfer_c2d_fs", MTLPixelFormatInvalid);
    if (!transfer_c2d_pipeline_) {
      return;
    }
    // Depth pass state: also zeroes the transferred rect's stencil (REPLACE
    // ref=0, full write mask) as the base the bit passes OR into.
    transfer_c2d_depth_state_ = NewReplaceDepthStencilState(device);
    transfer_c2d_sten_pipeline_ =
        NewTransferPipeline(lib, @"xe_xfer_c2d_sten_fs", MTLPixelFormatInvalid);
    if (!transfer_c2d_sten_pipeline_) {
      return;
    }
    EnsureStencilBitStates();
  }
  if (!transfer_c2d_pipeline_ || !transfer_c2d_depth_state_ ||
      !transfer_c2d_sten_pipeline_) {
    return;
  }
  const TransferParams params = MakeTransferParams(
      source->key(), dest->key(), transfer.start_tiles, transfer.end_tiles,
      uint32_t(dest->key().GetDepthFormat() ==
               xenos::DepthRenderTargetFormat::kD24FS8));
  id<MTLRenderCommandEncoder> enc = [cb
      renderCommandEncoderWithDescriptor:MetalApplyXenosSamplePositions(
                                             NewTransferPass(dest->texture(), true))];
  enc.label = @"rtcache:transfer-c2d";
  [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                transfer_c2d_depth_state_];
  [enc setStencilReferenceValue:0];  // depth pass zeroes the rect's stencil.
  id<MTLTexture> src_tex = (__bridge id<MTLTexture>)source->texture();
  DrawTransfer(enc, transfer_c2d_pipeline_, src_tex, params);
  // Rebuild the guest stencil byte from the source color's byte0.
  DrawTransferStencilBits(enc, transfer_c2d_sten_pipeline_, stencil_bit_states_,
                          src_tex, params);
  [enc endEncoding];
}

void MetalRenderTargetCache::PerformDepthToColorTransfer(
    const void* command_buffer, RenderTarget* source_rt, RenderTarget* dest_rt,
    const Transfer& transfer, bool real_bits) {
  auto* source = static_cast<MetalRenderTarget*>(source_rt);
  auto* dest = static_cast<MetalRenderTarget*>(dest_rt);
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!transfer_d2c_pipeline_) {
    id<MTLLibrary> lib = NewTransferLibrary(
        device, @XE_TRANSFER_MSL_COMMON XE_TRANSFER_MSL_DEPTH R"METAL(
      fragment float4 xe_xfer_d2c_fs(VOut in [[stage_in]],
                                     depth2d<float> src [[texture(0)]],
                                     texture2d<uint> sten [[texture(1)]],
                                     constant XferParams& p [[buffer(0)]]) {
        uint2 sp = xe_xfer_src(uint2(in.pos.xy), p, true);
        uint d24 = xe_depth_to_d24(src.read(sp), p.value);
        // DEFAULT: zero words. Rationale: a color pass claiming depth-owned
        // tiles only ever CONSUMES this content when the real producer draws
        // were lost (trace replay's stale-VB degenerate quads) — live, the
        // guest overwrites the tiles before reading. The stable Vulkan
        // reference zero-fills this case, and real f20e4 depth bytes here
        // read as saturated blue fog in JC2's composite (81.9 vs 49.9 MAE).
        // p.shifts bit 17 = probe: encode the REAL depth bits (d24<<8, with
        // bit 16 setting stencil FF instead of 0).
        // Bit 18 (0x40000): transport the REAL stencil plane — in Sonic's
        // packed vector map the stencil byte is part of each vector's value
        // (packed formats center at 128; a zero byte decodes as a large
        // negative component = the horizontal echo drag).
        uint stencil = (p.shifts & 0x40000u) != 0u
                           ? (sten.read(sp).r & 0xFFu)
                           : ((p.shifts & 0x10000u) != 0u ? 0xFFu : 0u);
        uint bits = (p.shifts & 0x20000u) != 0u ? ((d24 << 8) | stencil) : 0u;
        return xe_word_rgba8(bits);
      }
    )METAL", "d2c transfer");
    transfer_d2c_pipeline_ = NewTransferPipeline(lib, @"xe_xfer_d2c_fs",
                                                 (MTLPixelFormat)kColorFormat);
  }
  if (!transfer_d2c_pipeline_) {
    return;
  }
  // Ping-pong bit transport: the caller proved this transfer returns tiles
  // the dest color key lent THIS frame — the guest wrote real payload bits
  // through the depth plane (Sonic's vector map).
  TransferParams params = MakeTransferParams(
      source->key(), dest->key(), transfer.start_tiles, transfer.end_tiles,
      uint32_t(source->key().GetDepthFormat() ==
               xenos::DepthRenderTargetFormat::kD24FS8));
  params.shifts |= real_bits ? (0x20000u | 0x40000u) : 0u;
  id<MTLRenderCommandEncoder> enc = [cb
      renderCommandEncoderWithDescriptor:MetalApplyXenosSamplePositions(
                                             NewTransferPass(dest->texture(), false))];
  enc.label = @"rtcache:transfer-d2c";
  id<MTLTexture> src_tex = (__bridge id<MTLTexture>)source->texture();
  // Stencil plane view (bit 18 real-stencil transport). The shader statically
  // references the texture, so bind it even when the bit is off.
  id<MTLTexture> sten_view =
      [src_tex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
  [enc setFragmentTexture:sten_view atIndex:1];
  DrawTransfer(enc, transfer_d2c_pipeline_, src_tex, params);
  [enc endEncoding];
}

void MetalRenderTargetCache::PerformColorReinterpretTransfer(
    const void* command_buffer, RenderTarget* source_rt, RenderTarget* dest_rt,
    const Transfer& transfer) {
  auto* source = static_cast<MetalRenderTarget*>(source_rt);
  auto* dest = static_cast<MetalRenderTarget*>(dest_rt);
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  bool to_float = dest->pixel_format() == uint64_t(MTLPixelFormatR32Float);
  if (!transfer_reint_c2f_pipeline_ || !transfer_reint_f2c_pipeline_) {
    // Color tiles have no 40-sample column swap; the EDRAM 32-bit word itself
    // is preserved.
    id<MTLLibrary> lib = NewTransferLibrary(
        device, @XE_TRANSFER_MSL_COMMON R"METAL(
      // RGBA8 raw bytes -> the same EDRAM word as f32 bits.
      fragment float4 xe_xfer_c2f_fs(VOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     constant XferParams& p [[buffer(0)]]) {
        uint2 sp = xe_xfer_src(uint2(in.pos.xy), p, false);
        if (sp.x >= src.get_width() || sp.y >= src.get_height()) {
          discard_fragment();
        }
        return float4(as_type<float>(xe_rgba8_word(src.read(sp, 0))), 0.0, 0.0,
                      0.0);
      }
      // f32 bits -> the same EDRAM word as RGBA8 raw bytes.
      fragment float4 xe_xfer_f2c_fs(VOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     constant XferParams& p [[buffer(0)]]) {
        uint2 sp = xe_xfer_src(uint2(in.pos.xy), p, false);
        if (sp.x >= src.get_width() || sp.y >= src.get_height()) {
          discard_fragment();
        }
        return xe_word_rgba8(as_type<uint>(src.read(sp, 0).x));
      }
    )METAL", "reinterpret transfer");
    if (!lib) {
      return;
    }
    transfer_reint_c2f_pipeline_ =
        NewTransferPipeline(lib, @"xe_xfer_c2f_fs", MTLPixelFormatR32Float);
    transfer_reint_f2c_pipeline_ = NewTransferPipeline(
        lib, @"xe_xfer_f2c_fs", (MTLPixelFormat)kColorFormat);
  }
  void* pipeline =
      to_float ? transfer_reint_c2f_pipeline_ : transfer_reint_f2c_pipeline_;
  if (!pipeline) {
    return;
  }
  id<MTLRenderCommandEncoder> enc = [cb
      renderCommandEncoderWithDescriptor:MetalApplyXenosSamplePositions(
                                             NewTransferPass(dest->texture(), false))];
  enc.label = @"rtcache:transfer-reinterpret";
  DrawTransfer(enc, pipeline, (__bridge id<MTLTexture>)source->texture(),
               MakeTransferParams(source->key(), dest->key(),
                                  transfer.start_tiles, transfer.end_tiles, 0));
  [enc endEncoding];
}

namespace {
struct DirectTransferShaderParams {
  uint32_t dst_base, dst_pitch, dst_msaa;
  uint32_t src_base, src_pitch, src_msaa;
  uint32_t start_tiles, end_tiles;
  uint32_t format;
  uint32_t fmt_log2;
  uint32_t src_fill_axes;
  uint32_t src_format;
  uint32_t flags;
  uint32_t src_pitch_mul;
};

template <typename KeyT>
DirectTransferShaderParams BuildDirectTransferShaderParams(
    const KeyT& sk, const KeyT& dk, uint32_t start_tiles,
    uint32_t end_tiles, uint32_t src_fill_axes, uint32_t host_lane_mode) {
  uint32_t src_fmt = 0;
  uint32_t dst_fmt = 0;
  uint32_t fmt_log2 = 0;
  if (sk.is_depth) {
    src_fmt =
        sk.GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8 ? 2u
                                                                       : 1u;
  } else {
    src_fmt = uint32_t(sk.GetColorFormat());
  }
  if (dk.is_depth) {
    const uint32_t dfmt =
        dk.GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8 ? 2u
                                                                       : 1u;
    const uint32_t preserve =
        (sk.is_depth && src_fmt == dfmt && dfmt == 2u && (host_lane_mode & 2u))
            ? 1u
            : 0u;
    dst_fmt = dfmt | (preserve << 8u);
  } else {
    dst_fmt = uint32_t(dk.GetColorFormat());
    fmt_log2 = uint32_t(dk.Is64bpp());
  }
  const uint32_t src_pitch = sk.GetPitchTiles();
  const uint32_t src_pitch_mul =
      src_pitch <= 1u
          ? 0u
          : uint32_t(((uint64_t(1) << 32u) + src_pitch - 1u) / src_pitch);
  const uint32_t flags = (sk.is_depth != dk.is_depth) ? 1u : 0u;
  return DirectTransferShaderParams{
      dk.base_tiles, dk.GetPitchTiles(), uint32_t(dk.msaa_samples),
      sk.base_tiles, src_pitch,          uint32_t(sk.msaa_samples),
      start_tiles,   end_tiles,          dst_fmt,
      fmt_log2,      src_fill_axes,      src_fmt,
      flags,         src_pitch_mul};
}

uint8_t DirectTransferFnId(bool src_is_depth, bool dst_is_depth, bool src_ms,
                           bool dst_ms, bool src_raw_color = false) {
  const uint32_t ms_idx = (src_ms ? 2u : 0u) + (dst_ms ? 1u : 0u);
  if (src_is_depth && dst_is_depth) {
    return uint8_t(0u + ms_idx);
  }
  if (!src_is_depth && !dst_is_depth) {
    return uint8_t((src_raw_color ? 20u : 4u) + ms_idx);
  }
  if (src_is_depth && !dst_is_depth) {
    return uint8_t(12u + ms_idx);
  }
  return uint8_t((src_raw_color ? 24u : 16u) + ms_idx);
}
}  // namespace

void* MetalRenderTargetCache::HostTexture(const RenderTarget* target) {
  auto* metal_target = static_cast<const MetalRenderTarget*>(target);
  return metal_target->msaa_texture() ? metal_target->msaa_texture()
                                      : metal_target->texture();
}

uint32_t MetalRenderTargetCache::PreciseDepthSource(
    const RenderTarget* target) {
  return !target                                                         ? 0
         : static_cast<const MetalRenderTarget*>(target)->msaa_texture() ? 2
                                                                         : 1;
}

bool MetalRenderTargetCache::CanReadPreciseDepth(
    const MetalTwoSourceRecord& record, uint32_t slot,
    const RenderTarget* dst) const {
  auto* source = static_cast<const MetalRenderTarget*>(
      static_cast<const RenderTarget*>(record.host_source));
  if (!source || source == dst || !HostTexture(source) ||
      source->active_vrs_map() || !source->key().is_depth ||
      source->key().GetDepthFormat() !=
          xenos::DepthRenderTargetFormat::kD24FS8) {
    return false;
  }
  RenderTarget* const* used = last_update_used_render_targets();
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  for (uint32_t other = 0; other <= xenos::kMaxColorRenderTargets; ++other) {
    if (other != slot &&
        (used[other] == source || accumulated[other] == source)) {
      return false;
    }
  }
  return !LaneOwnedBy(source, record.start_tiles, record.end_tiles);
}

bool MetalRenderTargetCache::DirectTransferCompatible(
    const RenderTarget* src, const RenderTarget* dst) const {
  if (!src || !dst || src == dst) {
    return false;
  }
  const RenderTargetKey& sk = src->key();
  const RenderTargetKey& dk = dst->key();
  auto* src_mrt = static_cast<const MetalRenderTarget*>(src);
  auto* dst_mrt = static_cast<const MetalRenderTarget*>(dst);
  const bool src_ms = src_mrt->msaa_texture() != nullptr;
  const bool dst_ms = dst_mrt->msaa_texture() != nullptr;
  void* src_tex = src_ms ? src_mrt->msaa_texture() : src_mrt->texture();
  void* dst_tex = dst_ms ? dst_mrt->msaa_texture() : dst_mrt->texture();
  if (!src_tex || !dst_tex) {
    return false;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (sk.is_depth && dk.is_depth) {
    if (MsaaStencilExtract(device) || !CanonicalStencilExportEnabled()) {
      return false;
    }
    return true;
  }
  if (!sk.is_depth && !dk.is_depth) {
    const auto scf = sk.GetColorFormat();
    const auto dcf = dk.GetColorFormat();
    if (!IsCanonicalColorFormatSupported(scf) ||
        !IsCanonicalColorFormatSupported(dcf)) {
      return false;
    }
    if (scf == dcf) {
      return true;
    }
    return sk.Is64bpp() == dk.Is64bpp();
  }
  if (sk.is_depth && !dk.is_depth) {
    // 32bpp depth -> 32bpp color (including raw float formats via Uint view).
    const auto dcf = dk.GetColorFormat();
    return !dk.Is64bpp() && IsCanonicalColorFormatSupported(dcf) &&
           (!src_ms || !MsaaStencilExtract(device));
  }
  // 32bpp color (including raw float formats via Uint view) -> 32bpp depth+stencil.
  const auto scf = sk.GetColorFormat();
  return !sk.Is64bpp() && IsCanonicalColorFormatSupported(scf) &&
         !MsaaStencilExtract(device) && CanonicalStencilExportEnabled();
}

bool MetalRenderTargetCache::EnsureInPassDepthStencilStates() {
  if (inpass_color_no_depth_state_ && inpass_depth_write_state_) {
    return true;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!inpass_color_no_depth_state_) {
    MTLDepthStencilDescriptor* dsd = [[MTLDepthStencilDescriptor alloc] init];
    dsd.depthCompareFunction = MTLCompareFunctionAlways;
    dsd.depthWriteEnabled = NO;
    MTLStencilDescriptor* sd = [[MTLStencilDescriptor alloc] init];
    sd.stencilCompareFunction = MTLCompareFunctionAlways;
    sd.writeMask = 0x00;
    dsd.frontFaceStencil = sd;
    dsd.backFaceStencil = sd;
    id<MTLDepthStencilState> st = [device newDepthStencilStateWithDescriptor:dsd];
    if (!st) {
      return false;
    }
    inpass_color_no_depth_state_ = (__bridge_retained void*)st;
  }
  if (!inpass_depth_write_state_) {
    MTLDepthStencilDescriptor* dsd = [[MTLDepthStencilDescriptor alloc] init];
    dsd.depthCompareFunction = MTLCompareFunctionAlways;
    dsd.depthWriteEnabled = YES;
    MTLStencilDescriptor* sd = [[MTLStencilDescriptor alloc] init];
    sd.stencilCompareFunction = MTLCompareFunctionAlways;
    sd.depthStencilPassOperation = MTLStencilOperationReplace;
    sd.writeMask = 0xFF;
    dsd.frontFaceStencil = sd;
    dsd.backFaceStencil = sd;
    id<MTLDepthStencilState> st = [device newDepthStencilStateWithDescriptor:dsd];
    if (!st) {
      return false;
    }
    inpass_depth_write_state_ = (__bridge_retained void*)st;
  }
  return true;
}

void* MetalRenderTargetCache::PrepareStencilClear(const float rect[4]) {
  if (!PrepareCurrentRasterViews() || HasAnyPendingPassLoad()) {
    return nullptr;
  }
  void* texture = current_depth_raster_texture();
  if (!texture || !DrawRectCoversLiveAttachment(0, texture, rect)) {
    return nullptr;
  }
  InvalidateMsaaStencilCache(texture, kMsaaStencilDraw);
  const float scale = float(draw_resolution_scale_y());
  MarkCurrentRasterTargetsWritten(0, true, 0, uint32_t(rect[3] * scale), 0,
                                  false, false, false, true);
  return texture;
}

bool MetalRenderTargetCache::EncodeStencilClearInPass(
    MetalEncodeStream& stream, const metal::MetalPassLayout& layout) {
  if (!inpass_stencil_clear_state_) {
    MTLStencilDescriptor* stencil = [[MTLStencilDescriptor alloc] init];
    stencil.stencilCompareFunction = MTLCompareFunctionAlways;
    stencil.depthStencilPassOperation = MTLStencilOperationZero;
    MTLDepthStencilDescriptor* descriptor =
        [[MTLDepthStencilDescriptor alloc] init];
    descriptor.depthCompareFunction = MTLCompareFunctionAlways;
    descriptor.frontFaceStencil = stencil;
    descriptor.backFaceStencil = stencil;
    inpass_stencil_clear_state_ =
        (__bridge_retained void*)[(__bridge id<MTLDevice>)device_
            newDepthStencilStateWithDescriptor:descriptor];
  }
  InPassMatPsoKey key;
  key.fn_id = kInPassNoFragmentFunction;
  key.sample_count = uint8_t(layout.sample_count);
  key.flags = uint8_t((layout.has_depth ? 1u : 0u) | 2u);
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    key.color_fmts[i] = uint32_t(layout.color_formats[i]);
  }
  void* pipeline = EnsureInPassMatPipeline(key);
  if (!pipeline || !inpass_stencil_clear_state_) {
    return false;
  }
  stream.SetCullMode(MTLCullModeNone);
  stream.SetTriangleFillMode(MTLTriangleFillModeFill);
  stream.SetDepthClipMode(MTLDepthClipModeClip);
  stream.SetViewport(MTLViewport{0.0, 0.0, double(layout.width),
                                 double(layout.height), 0.0, 1.0});
  stream.SetScissorRect(MTLScissorRect{0, 0, layout.width, layout.height});
  stream.SetRenderPipelineState((__bridge id<MTLRenderPipelineState>)pipeline);
  stream.SetDepthStencilState(
      (__bridge id<MTLDepthStencilState>)inpass_stencil_clear_state_);
  stream.DrawPrimitives(MTLPrimitiveTypeTriangle, 0, 3);
  return true;
}

void* MetalRenderTargetCache::EnsureInPassMatPipeline(
    const InPassMatPsoKey& key) {
  auto it = inpass_mat_pipelines_.find(key);
  if (it != inpass_mat_pipelines_.end()) {
    return it->second;
  }
  if (!EnsureCanonicalMaterializePipeline()) {
    return nullptr;
  }
  static NSString* const kFnNames[kInPassNoFragmentFunction] = {
      @"direct_transfer_depth_sten_1x_to_1x_fs",               // 0
      @"direct_transfer_depth_sten_1x_to_ms_fs",               // 1
      @"direct_transfer_depth_sten_ms_to_1x_fs",               // 2
      @"direct_transfer_depth_sten_ms_to_ms_fs",               // 3
      @"direct_transfer_color_1x_to_1x_fs",                    // 4
      @"direct_transfer_color_1x_to_ms_fs",                    // 5
      @"direct_transfer_color_ms_to_1x_fs",                    // 6
      @"direct_transfer_color_ms_to_ms_fs",                    // 7
      @"inpass_materialize_color_1x_fs",                       // 8
      @"inpass_materialize_color_ms_fs",                       // 9
      @"inpass_materialize_depth_sten_1x_fs",                  // 10
      @"inpass_materialize_depth_sten_ms_fs",                  // 11
      @"direct_transfer_depth_to_color_1x_to_1x_fs",           // 12
      @"direct_transfer_depth_to_color_1x_to_ms_fs",           // 13
      @"direct_transfer_depth_to_color_ms_to_1x_fs",           // 14
      @"direct_transfer_depth_to_color_ms_to_ms_fs",           // 15
      @"direct_transfer_color_to_depth_sten_1x_to_1x_fs",      // 16
      @"direct_transfer_color_to_depth_sten_1x_to_ms_fs",      // 17
      @"direct_transfer_color_to_depth_sten_ms_to_1x_fs",      // 18
      @"direct_transfer_color_to_depth_sten_ms_to_ms_fs",      // 19
      @"direct_transfer_raw_color_to_color_1x_to_1x_fs",       // 20
      @"direct_transfer_raw_color_to_color_1x_to_ms_fs",       // 21
      @"direct_transfer_raw_color_to_color_ms_to_1x_fs",       // 22
      @"direct_transfer_raw_color_to_color_ms_to_ms_fs",       // 23
      @"direct_transfer_raw_color_to_depth_sten_1x_to_1x_fs",  // 24
      @"direct_transfer_raw_color_to_depth_sten_1x_to_ms_fs",  // 25
      @"direct_transfer_raw_color_to_depth_sten_ms_to_1x_fs",  // 26
      @"direct_transfer_raw_color_to_depth_sten_ms_to_ms_fs",  // 27
  };
  if (key.fn_id > kInPassNoFragmentFunction) {
    return nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  id<MTLLibrary> lib = (__bridge id<MTLLibrary>)canonical_materialize_library_;
  id<MTLFunction> vs = [lib newFunctionWithName:@"xe_color_vs"];
  NSString* fs_name =
      key.fn_id < kInPassNoFragmentFunction ? kFnNames[key.fn_id] : nil;
  // Only what makes depth of colour has a source of precise depth.
  const bool has_precise_depth = (key.fn_id >= 16 && key.fn_id < 20) ||
                                 (key.fn_id >= 24 && key.fn_id < 28);
  id<MTLFunction> fs =
      has_precise_depth ? ShapedEdramFunction(lib, fs_name, 3,
                                              (key.flags >> 2u) & 3u, nullptr)
      : fs_name         ? [lib newFunctionWithName:fs_name]
                        : nil;
  if (!vs || (fs_name && !fs)) {
    XELOGE("MetalRenderTargetCache: missing in-pass materialize fn {}",
           fs_name.UTF8String);
    return nullptr;
  }
  MTLRenderPipelineDescriptor* rpd = [[MTLRenderPipelineDescriptor alloc] init];
  rpd.vertexFunction = vs;
  rpd.fragmentFunction = fs;
  rpd.rasterSampleCount = key.sample_count;
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    if (key.color_fmts[i]) {
      rpd.colorAttachments[i].pixelFormat = (MTLPixelFormat)key.color_fmts[i];
      rpd.colorAttachments[i].writeMask =
          (key.target_slot == i + 1u) ? MTLColorWriteMaskAll
                                      : MTLColorWriteMaskNone;
    }
  }
  if (key.flags & 1u) {
    rpd.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
  }
  if (key.flags & 2u) {
    rpd.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
  }
  NSError* err = nil;
  id<MTLRenderPipelineState> pso =
      [device newRenderPipelineStateWithDescriptor:rpd error:&err];
  if (!pso) {
    XELOGE("MetalRenderTargetCache: in-pass materialize PSO failed ({}): {}",
           fs_name ? fs_name.UTF8String : "stencil clear",
           err ? err.localizedDescription.UTF8String : "?");
    return nullptr;
  }
  void* retained = (__bridge_retained void*)pso;
  inpass_mat_pipelines_.emplace(key, retained);
  return retained;
}

bool MetalRenderTargetCache::EncodeDirectHostTransfer(
    const void* command_buffer, RenderTarget* src_rt, RenderTarget* dst_rt,
    uint32_t start_tiles, uint32_t end_tiles, uint32_t lane_mode,
    RenderTarget* precise_depth) {
  if (!command_buffer || !DirectTransferCompatible(src_rt, dst_rt) ||
      !EnsureCanonicalMaterializePipeline() ||
      !EnsureInPassDepthStencilStates()) {
    return false;
  }
  if (static_cast<MetalRenderTarget*>(src_rt)->active_vrs_map()) {
    ExpandVrsRenderTarget(command_buffer, src_rt);
  }
  if (static_cast<MetalRenderTarget*>(dst_rt)->active_vrs_map()) {
    ExpandVrsRenderTarget(command_buffer, dst_rt);
  }
  const RenderTargetKey& sk = src_rt->key();
  const RenderTargetKey& dk = dst_rt->key();
  auto* src_mrt = static_cast<MetalRenderTarget*>(src_rt);
  auto* dst_mrt = static_cast<MetalRenderTarget*>(dst_rt);
  const bool src_ms = src_mrt->msaa_texture() != nullptr;
  const bool dst_ms = dst_mrt->msaa_texture() != nullptr;
  id<MTLTexture> src_base_tex =
      src_ms ? (__bridge id<MTLTexture>)src_mrt->msaa_texture()
             : (__bridge id<MTLTexture>)src_mrt->texture();
  id<MTLTexture> dst_base_tex =
      dst_ms ? (__bridge id<MTLTexture>)dst_mrt->msaa_texture()
             : (__bridge id<MTLTexture>)dst_mrt->texture();
  if (!src_base_tex || !dst_base_tex) {
    return false;
  }
  const CanonicalRows rows =
      RangeRows(dk, start_tiles, end_tiles, dst_base_tex.height);
  if (!rows.end) {
    return false;
  }
  const uint32_t src_fill_axes = ScaledFillAxes(*src_mrt);
  if (start_tiles <= dk.base_tiles && end_tiles > dk.base_tiles) {
    dst_mrt->set_half_pixel_offset_fill_axes(0);
  }
  const DirectTransferShaderParams params = BuildDirectTransferShaderParams(
      sk, dk, start_tiles, end_tiles, src_fill_axes,
      HostLaneMode(/*materialize=*/true));
  id<MTLCommandBuffer> command = (__bridge id<MTLCommandBuffer>)command_buffer;
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.renderTargetWidth = dst_base_tex.width;
  pass.renderTargetHeight = rows.end;
  id<MTLRenderPipelineState> pso = nil;
  id<MTLTexture> src_tex = src_base_tex;
  id<MTLTexture> src_sten = nil;
  id<MTLTexture> dst_tex = dst_base_tex;
  if (sk.is_depth) {
    src_sten = (__bridge id<MTLTexture>)src_mrt->EnsureStencilView(src_ms);
    if (!src_sten) {
      return false;
    }
  }
  const bool src_raw_color =
      !sk.is_depth && IsCanonicalColorRawViewFormat(sk.GetColorFormat());
  if (src_raw_color) {
    src_tex = GetCanonicalColorSyncTexture(src_base_tex, sk.GetColorFormat());
    if (!src_tex) {
      return false;
    }
  }
  if (dk.is_depth) {
    InvalidateMsaaStencilCache(dst_mrt->msaa_texture(), kMsaaStencilMaterialize);
    InPassMatPsoKey pkey{};
    pkey.fn_id = DirectTransferFnId(sk.is_depth != 0, /*dst_is_depth=*/true,
                                    src_ms, dst_ms, src_raw_color);
    pkey.target_slot = 0;
    pkey.sample_count = uint8_t(dst_base_tex.sampleCount);
    pkey.flags = uint8_t(
        3u | (sk.is_depth ? 0u : PreciseDepthSource(precise_depth) << 2u));
    pso = (__bridge id<MTLRenderPipelineState>)EnsureInPassMatPipeline(pkey);
    if (!pso) {
      return false;
    }
    pass.depthAttachment.texture = dst_tex;
    pass.depthAttachment.loadAction =
        rows.full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.stencilAttachment.texture = dst_tex;
    pass.stencilAttachment.loadAction =
        rows.full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
    pass.stencilAttachment.storeAction = MTLStoreActionStore;
  } else if (IsCanonicalColorRawViewFormat(dk.GetColorFormat())) {
    dst_tex = GetCanonicalColorSyncTexture(dst_base_tex, dk.GetColorFormat());
    if (!src_tex || !dst_tex) {
      return false;
    }
    const uint32_t ms_idx = (src_ms ? 2u : 0u) + (dst_ms ? 1u : 0u);
    const uint32_t group = sk.is_depth ? 4u : (src_raw_color ? 0u : 8u);
    const uint32_t variant = group + ms_idx;
    const uint64_t rkey = uint64_t(dst_tex.pixelFormat) |
                          (uint64_t(dst_tex.sampleCount) << 32u) |
                          (uint64_t(variant) << 40u);
    void*& slot = direct_raw_color_pipelines_[rkey];
    if (!slot) {
      static NSString* const kRawFns[12] = {
          @"direct_transfer_color_raw_1x_to_1x_fs",
          @"direct_transfer_color_raw_1x_to_ms_fs",
          @"direct_transfer_color_raw_ms_to_1x_fs",
          @"direct_transfer_color_raw_ms_to_ms_fs",
          @"direct_transfer_depth_to_raw_color_1x_to_1x_fs",
          @"direct_transfer_depth_to_raw_color_1x_to_ms_fs",
          @"direct_transfer_depth_to_raw_color_ms_to_1x_fs",
          @"direct_transfer_depth_to_raw_color_ms_to_ms_fs",
          @"direct_transfer_color_to_raw_color_1x_to_1x_fs",
          @"direct_transfer_color_to_raw_color_1x_to_ms_fs",
          @"direct_transfer_color_to_raw_color_ms_to_1x_fs",
          @"direct_transfer_color_to_raw_color_ms_to_ms_fs",
      };
      id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
      id<MTLLibrary> lib =
          (__bridge id<MTLLibrary>)canonical_materialize_library_;
      MTLRenderPipelineDescriptor* rpd =
          [[MTLRenderPipelineDescriptor alloc] init];
      rpd.vertexFunction = [lib newFunctionWithName:@"xe_color_vs"];
      rpd.fragmentFunction = [lib newFunctionWithName:kRawFns[variant]];
      rpd.colorAttachments[0].pixelFormat = dst_tex.pixelFormat;
      rpd.rasterSampleCount = dst_tex.sampleCount;
      NSError* err = nil;
      id<MTLRenderPipelineState> built =
          [device newRenderPipelineStateWithDescriptor:rpd error:&err];
      if (!built) {
        direct_raw_color_pipelines_.erase(rkey);
        return false;
      }
      slot = (__bridge_retained void*)built;
    }
    pso = (__bridge id<MTLRenderPipelineState>)slot;
    pass.colorAttachments[0].texture = dst_tex;
    pass.colorAttachments[0].loadAction =
        rows.full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  } else {
    InPassMatPsoKey pkey{};
    pkey.fn_id = DirectTransferFnId(sk.is_depth != 0, /*dst_is_depth=*/false,
                                    src_ms, dst_ms, src_raw_color);
    pkey.target_slot = 1;
    pkey.sample_count = uint8_t(dst_tex.sampleCount);
    pkey.flags = 0;
    pkey.color_fmts[0] = uint32_t(dst_tex.pixelFormat);
    pso = (__bridge id<MTLRenderPipelineState>)EnsureInPassMatPipeline(pkey);
    if (!pso) {
      return false;
    }
    pass.colorAttachments[0].texture = dst_tex;
    pass.colorAttachments[0].loadAction =
        rows.full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  }
  id<MTLRenderCommandEncoder> encoder = [command
      renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(
                                             pass)];
  if (!encoder) {
    return false;
  }
  encoder.label = dk.is_depth ? @"rtcache:direct-transfer-depth"
                              : @"rtcache:direct-transfer-color";
  [encoder setScissorRect:MTLScissorRect{0, rows.start, dst_tex.width,
                                         rows.end - rows.start}];
  [encoder setRenderPipelineState:pso];
  if (dk.is_depth) {
    [encoder setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                      inpass_depth_write_state_];
    [encoder setStencilReferenceValue:0];
  }
  [encoder setFragmentTexture:src_tex atIndex:0];
  if (sk.is_depth) {
    [encoder setFragmentTexture:src_sten atIndex:1];
  }
  [encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
  if (!sk.is_depth && dk.is_depth) {
    const EdramSurfaceParams surface = SurfaceParams(dk);
    [encoder setFragmentBytes:&surface length:sizeof(surface) atIndex:1];
    [encoder setFragmentBytes:&lane_mode length:sizeof(lane_mode) atIndex:3];
    if (const uint32_t source = PreciseDepthSource(precise_depth)) {
      const DirectTransferShaderParams precise_params =
          BuildDirectTransferShaderParams(precise_depth->key(), dk, start_tiles,
                                          end_tiles, 0, lane_mode);
      [encoder setFragmentBytes:&precise_params
                         length:sizeof(precise_params)
                        atIndex:5];
      [encoder
          setFragmentTexture:(__bridge id<MTLTexture>)HostTexture(precise_depth)
                     atIndex:1 + source];
    } else {
      [encoder setFragmentBuffer:(__bridge id<MTLBuffer>)EnsureHostLaneBuffer(
                                     device_)
                          offset:0
                         atIndex:4];
    }
  }
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [encoder endEncoding];
  return true;
}

bool MetalRenderTargetCache::EncodeInPassMaterializeAlone(
    uint32_t slot, const void* command_buffer) {
  const PendingInPassMaterialize& pm = pending_in_pass_mat_[slot];
  auto* target = static_cast<MetalRenderTarget*>(
      FindCanonicalAttachment(pm.dst_attachment));
  if (!target || target->active_vrs_map() ||
      !EnsureInPassDepthStencilStates()) {
    return false;
  }
  for (const DirectSourceSpan& span : pm.direct_sources) {
    auto* source = static_cast<MetalRenderTarget*>(
        FindCanonicalAttachment(span.src_attachment));
    if (!source || source->active_vrs_map()) {
      return false;
    }
  }
  id<MTLTexture> texture =
      (__bridge id<MTLTexture>)(target->msaa_texture() ? target->msaa_texture()
                                                       : target->texture());
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  pass.renderTargetWidth = texture.width;
  pass.renderTargetHeight =
      std::min<NSUInteger>(pm.work_height, texture.height);
  uint64_t color_formats[xenos::kMaxColorRenderTargets] = {};
  auto attach = [&](MTLRenderPassAttachmentDescriptor* attachment) {
    attachment.texture = texture;
    attachment.loadAction =
        pm.full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
    attachment.storeAction = MTLStoreActionStore;
  };
  if (pm.is_depth) {
    attach(pass.depthAttachment);
    attach(pass.stencilAttachment);
  } else {
    attach(pass.colorAttachments[slot - 1]);
    color_formats[slot - 1] = uint64_t(texture.pixelFormat);
  }
  EndPackBatchEncoder();
  id<MTLRenderCommandEncoder> encoder = [(
      __bridge id<MTLCommandBuffer>)command_buffer
      renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(
                                             pass)];
  if (!encoder) {
    return false;
  }
  encoder.label = @"rtcache:mixed-transfer";
  MetalEncodeStream stream;
  stream.SetEncoder(encoder);
  // Only this slot's.
  std::array<bool, xenos::kMaxColorRenderTargets + 1> valid;
  for (uint32_t i = 0; i < valid.size(); ++i) {
    valid[i] = std::exchange(pending_in_pass_mat_[i].valid, i == slot);
  }
  const bool drawn = EncodePendingInPassMaterializes(
      stream, uint32_t(texture.sampleCount), color_formats, pm.is_depth,
      pm.is_depth, uint32_t(texture.width), uint32_t(pass.renderTargetHeight));
  for (uint32_t i = 0; i < valid.size(); ++i) {
    pending_in_pass_mat_[i].valid = i != slot && valid[i];
  }
  [encoder endEncoding];
  return drawn;
}

bool MetalRenderTargetCache::FlushPendingInPassMaterialize(
    uint32_t slot, const void* command_buffer) {
  PendingInPassMaterialize& pm = pending_in_pass_mat_[slot];
  if (!pm.valid) {
    return true;
  }
  pm.valid = false;
  ++pack_census_.inpass_mat_flushed;
  // The pass must not open with a clear that would replace this.
  bool ok =
      FlushPendingClearLoad(slot, command_buffer) && command_buffer != nullptr;
  if (ok && pm.is_direct && pm.has_hybrid_canonical &&
      !pm.direct_sources.empty() &&
      EncodeInPassMaterializeAlone(slot, command_buffer)) {
    return true;
  }
  if (ok && pm.is_direct && !pm.has_hybrid_canonical &&
      !pm.direct_sources.empty()) {
    RenderTarget* dst_rt = FindCanonicalAttachment(pm.dst_attachment);
    bool all_ok = dst_rt != nullptr;
    for (const auto& span : pm.direct_sources) {
      if (!all_ok) {
        break;
      }
      RenderTarget* src_rt = FindCanonicalAttachment(span.src_attachment);
      all_ok = EncodeDirectHostTransfer(
          command_buffer, src_rt, dst_rt, span.start_tiles, span.end_tiles,
          pm.hl_mode, FindCanonicalAttachment(pm.precise_depth_attachment));
    }
    if (all_ok) {
      canonical_authority_.MarkAttachment(pm.dst_attachment, pm.start_tiles,
                                          pm.end_tiles,
                                          ++canonical_authority_order_);
      SetTileClear(pm.start_tiles, pm.end_tiles, false, 0, 0);
      pack_census_.direct_transfers_outpass += pm.direct_sources.size();
      pm.direct_sources.clear();
      pm.canonical_spans.clear();
      pm.has_hybrid_canonical = false;
      pm.fallback_operations.clear();
      return true;
    }
  }
  pm.direct_sources.clear();
  pm.canonical_spans.clear();
  pm.has_hybrid_canonical = false;
  for (const auto& op : pm.fallback_operations) {
    if (!ok || !EncodeCanonicalAuthorityOperation(command_buffer, op)) {
      ok = false;
      break;
    }
  }
  pm.fallback_operations.clear();
  if (!ok) {
    XELOGE("MetalRenderTargetCache: flushed in-pass materialize failed for "
           "attachment {:016X}; forgetting authority",
           pm.dst_attachment);
    canonical_authority_.ResetUnknown();
    ResetTileClears();
  }
  return ok;
}

bool MetalRenderTargetCache::FlushAllPendingPassLoads(
    const void* command_buffer) {
  bool ok = true;
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    if (pending_clear_load_[slot].valid) {
      ok = FlushPendingClearLoad(slot, command_buffer) && ok;
    }
    if (pending_in_pass_mat_[slot].valid) {
      ok = FlushPendingInPassMaterialize(slot, command_buffer) && ok;
    }
  }
  return ok;
}

bool MetalRenderTargetCache::CanReadSourcesInPass(
    const PendingInPassMaterialize& pm,
    const void* const bound_textures[5]) const {
  auto can_read = [&](uint64_t attachment) {
    const RenderTarget* source = FindCanonicalAttachment(attachment);
    return source &&
           !static_cast<const MetalRenderTarget*>(source)->active_vrs_map() &&
           std::find(bound_textures, bound_textures + 5, HostTexture(source)) ==
               bound_textures + 5;
  };
  return (!pm.direct_sources.empty() || pm.has_hybrid_canonical) &&
         (!pm.precise_depth_attachment ||
          can_read(pm.precise_depth_attachment)) &&
         std::all_of(pm.direct_sources.begin(), pm.direct_sources.end(),
                     [&](const DirectSourceSpan& span) {
                       return can_read(span.src_attachment);
                     });
}

bool MetalRenderTargetCache::HasPendingInPassMaterializesToFlush(
    uint32_t bound_color_mask, bool depth_both_planes, uint32_t pass_width,
    uint32_t pass_height, const void* const bound_textures[5]) const {
  RenderTarget* const* used = last_update_used_render_targets();
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    const PendingInPassMaterialize& pm = pending_in_pass_mat_[slot];
    if (!pm.valid) {
      continue;
    }
    const bool slot_bound =
        slot == 0 ? depth_both_planes : ((bound_color_mask >> (slot - 1u)) & 1u) != 0;
    if (!slot_bound || GetCanonicalAttachmentId(used[slot]) != pm.dst_attachment ||
        pm.tex_width > pass_width || pm.work_height > pass_height) {
      return true;
    }
    if (pm.is_direct && !CanReadSourcesInPass(pm, bound_textures)) {
      return true;
    }
  }
  return false;
}

bool MetalRenderTargetCache::FlushPendingInPassMaterializesOutside(
    const void* command_buffer, uint32_t bound_color_mask,
    bool depth_both_planes, uint32_t pass_width, uint32_t pass_height,
    const void* const bound_textures[5]) {
  RenderTarget* const* used = last_update_used_render_targets();
  bool ok = true;
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    const PendingInPassMaterialize& pm = pending_in_pass_mat_[slot];
    if (!pm.valid) {
      continue;
    }
    bool can_run_in_pass =
        (slot == 0 ? depth_both_planes
                   : ((bound_color_mask >> (slot - 1u)) & 1u) != 0) &&
        GetCanonicalAttachmentId(used[slot]) == pm.dst_attachment &&
        pm.tex_width <= pass_width && pm.work_height <= pass_height;
    can_run_in_pass =
        can_run_in_pass &&
        (!pm.is_direct || CanReadSourcesInPass(pm, bound_textures));
    if (!can_run_in_pass) {
      ok = FlushPendingInPassMaterialize(slot, command_buffer) && ok;
    }
  }
  return ok;
}

bool MetalRenderTargetCache::PendingInPassMaterializeAllowsDontCare(
    uint32_t slot, uint32_t pass_width, uint32_t pass_height) const {
  if (slot > xenos::kMaxColorRenderTargets) {
    return false;
  }
  const PendingInPassMaterialize& pm = pending_in_pass_mat_[slot];
  return pm.valid && pm.full_cover && pm.tex_width == pass_width &&
         pm.tex_height == pass_height;
}

bool MetalRenderTargetCache::DrawRectCoversLiveAttachment(
    uint32_t slot, void* texture, const float rect[4]) const {
  if (!sample_edram_raster_enabled_ || !texture ||
      slot > xenos::kMaxColorRenderTargets) {
    return false;
  }
  RenderTarget* rt = last_update_accumulated_render_targets()[slot];
  if (!rt) {
    return false;
  }
  auto* mrt = static_cast<MetalRenderTarget*>(rt);
  void* active_tex = mrt->msaa_texture() ? mrt->msaa_texture() : mrt->texture();
  if (active_tex != texture) {
    return false;
  }
  const RenderTargetKey& rt_key = rt->key();
  const uint32_t rt_width = rt_key.GetWidth();
  const uint32_t rt_pitch = rt_key.GetPitchTiles();
  if (!rt_width || !rt_pitch || rect[0] > 0.0f || rect[1] > 0.0f ||
      rect[2] < float(rt_width) || rect[3] <= 0.0f) {
    return false;
  }
  const uint32_t tile_height =
      xenos::kEdramTileHeightSamples >>
      uint32_t(rt_key.msaa_samples >= xenos::MsaaSamples::k2X);
  const uint32_t covered_tile_rows =
      uint32_t(std::floor(rect[3])) / tile_height;
  if (!covered_tile_rows) {
    return false;
  }
  const uint32_t rt_base_tiles = rt_key.base_tiles;
  const uint32_t covered_end_tiles = std::min<uint32_t>(
      rt_base_tiles + covered_tile_rows * rt_pitch, xenos::kEdramTileCount);
  const uint32_t rt_tile_height_host = tile_height * draw_resolution_scale_y();
  const uint32_t rt_tex_tile_rows =
      rt_tile_height_host
          ? (mrt->texture_height() + rt_tile_height_host - 1u) /
                rt_tile_height_host
          : 0u;
  const uint32_t rt_tex_end_tiles = std::min<uint32_t>(
      rt_base_tiles + rt_tex_tile_rows * rt_pitch, xenos::kEdramTileCount);
  if (covered_end_tiles <= rt_base_tiles) {
    return false;
  }
  const MetalEdramAuthorityTracker::AttachmentId attachment =
      GetCanonicalAttachmentId(rt);
  return !AttachmentHasTilesOutside(attachment, rt_base_tiles, rt_tex_end_tiles,
                                    rt_base_tiles, covered_end_tiles);
}

bool MetalRenderTargetCache::EncodePendingInPassMaterializes(
    MetalEncodeStream& stream, uint32_t sample_count,
    const uint64_t color_pixel_formats[4], bool has_depth, bool has_stencil,
    uint32_t pass_width, uint32_t pass_height) {
  bool any = false;
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    PendingInPassMaterialize& pm = pending_in_pass_mat_[slot];
    if (!pm.valid) {
      continue;
    }
    RenderTarget* dst_rt = FindCanonicalAttachment(pm.dst_attachment);
    if (!dst_rt || !EnsureInPassDepthStencilStates()) {
      pm.valid = false;
      pm.direct_sources.clear();
      pm.fallback_operations.clear();
      continue;
    }
    const RenderTargetKey& dk = dst_rt->key();
    auto* dst_mrt = static_cast<MetalRenderTarget*>(dst_rt);
    if (pm.start_tiles <= dk.base_tiles && pm.end_tiles > dk.base_tiles) {
      dst_mrt->set_half_pixel_offset_fill_axes(0);
    }
    const bool dst_ms = dst_mrt->msaa_texture() != nullptr;
    InPassMatPsoKey pkey{};
    pkey.target_slot = uint8_t(slot);
    pkey.sample_count = uint8_t(sample_count);
    pkey.flags = uint8_t((has_depth ? 1u : 0u) | (has_stencil ? 2u : 0u));
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      pkey.color_fmts[i] = uint32_t(color_pixel_formats[i]);
    }
    const uint8_t attachment_flags = pkey.flags;
    if (pm.is_direct) {
      const RenderTarget* precise_depth =
          FindCanonicalAttachment(pm.precise_depth_attachment);
      const uint32_t hl_mode = HostLaneMode(/*materialize=*/true);
      const bool scale_gt_1 =
          draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1;
      MTLViewport vp{0.0, 0.0, double(pass_width), double(pass_height),
                     0.0, 1.0};
      bool emitted_any = false;
      for (const auto& span : pm.direct_sources) {
        RenderTarget* src_rt = FindCanonicalAttachment(span.src_attachment);
        if (!src_rt) {
          continue;
        }
        const RenderTargetKey& sk = src_rt->key();
        auto* src_mrt = static_cast<MetalRenderTarget*>(src_rt);
        const bool src_ms = src_mrt->msaa_texture() != nullptr;
        id<MTLTexture> src_base_tex =
            src_ms ? (__bridge id<MTLTexture>)src_mrt->msaa_texture()
                   : (__bridge id<MTLTexture>)src_mrt->texture();
        const bool src_raw_color =
            !sk.is_depth && IsCanonicalColorRawViewFormat(sk.GetColorFormat());
        id<MTLTexture> src_tex =
            src_raw_color
                ? GetCanonicalColorSyncTexture(src_base_tex, sk.GetColorFormat())
                : src_base_tex;
        id<MTLTexture> src_sten =
            sk.is_depth
                ? (__bridge id<MTLTexture>)src_mrt->EnsureStencilView(src_ms)
                : nil;
        if (!src_tex || (sk.is_depth && !src_sten)) {
          continue;
        }
        pkey.fn_id = DirectTransferFnId(sk.is_depth != 0, pm.is_depth, src_ms,
                                        dst_ms, src_raw_color);
        const uint32_t precise_source =
            !sk.is_depth && pm.is_depth ? PreciseDepthSource(precise_depth) : 0;
        pkey.flags = uint8_t(attachment_flags | (precise_source << 2u));
        id<MTLRenderPipelineState> pso =
            (__bridge id<MTLRenderPipelineState>)EnsureInPassMatPipeline(pkey);
        if (!pso) {
          continue;
        }
        const NSUInteger sc_h_end =
            std::min<NSUInteger>(span.work_height, pass_height);
        if (sc_h_end <= span.row_start) {
          continue;
        }
        const uint32_t src_fill_axes =
            (scale_gt_1)
                ? src_mrt->half_pixel_offset_fill_axes()
                : 0u;
        const DirectTransferShaderParams params =
            BuildDirectTransferShaderParams(sk, dk, span.start_tiles,
                                            span.end_tiles, src_fill_axes,
                                            hl_mode);
        MTLScissorRect sc{0, span.row_start,
                          std::min<NSUInteger>(pm.tex_width, pass_width),
                          sc_h_end - span.row_start};
        stream.SetCullMode(MTLCullModeNone);
        stream.SetDepthClipMode(MTLDepthClipModeClip);
        stream.SetViewport(vp);
        stream.SetScissorRect(sc);
        stream.SetRenderPipelineState(pso);
        stream.SetDepthStencilState(
            (__bridge id<MTLDepthStencilState>)(pm.is_depth
                                                    ? inpass_depth_write_state_
                                                    : inpass_color_no_depth_state_));
        stream.SetStencilReferenceValues(0, 0);
        stream.SetFragmentTexture(src_tex, 0, /*retain=*/true);
        if (sk.is_depth) {
          stream.SetFragmentTexture(src_sten, 1, /*retain=*/true);
        }
        stream.SetBytes(MetalEncodeStream::kStageFragment, &params,
                        sizeof(params), 0);
        if (!sk.is_depth && pm.is_depth) {
          const EdramSurfaceParams surface = SurfaceParams(dk);
          stream.SetBytes(MetalEncodeStream::kStageFragment, &surface,
                          sizeof(surface), 1);
          stream.SetBytes(MetalEncodeStream::kStageFragment, &pm.hl_mode,
                          sizeof(pm.hl_mode), 3);
          if (precise_source) {
            const DirectTransferShaderParams precise_params =
                BuildDirectTransferShaderParams(precise_depth->key(), dk,
                                                span.start_tiles,
                                                span.end_tiles, 0, pm.hl_mode);
            stream.SetBytes(MetalEncodeStream::kStageFragment, &precise_params,
                            sizeof(precise_params), 5);
            stream.SetFragmentTexture(
                (__bridge id<MTLTexture>)HostTexture(precise_depth),
                1 + precise_source,
                /*retain=*/true);
          } else {
            stream.SetBuffer(
                MetalEncodeStream::kStageFragment,
                (__bridge id<MTLBuffer>)EnsureHostLaneBuffer(device_), 0, 4);
          }
        }
        stream.DrawPrimitives(MTLPrimitiveTypeTriangle, 0, 3);
        ++pack_census_.direct_transfers_inpass;
        emitted_any = true;
      }
      if (emitted_any) {
        if (pm.is_depth) {
          InvalidateMsaaStencilCache(dst_mrt->msaa_texture(),
                                     kMsaaStencilMaterialize);
        }
        if (pm.has_hybrid_canonical) {
          for (const auto& span : pm.direct_sources) {
            canonical_authority_.MarkAttachment(pm.dst_attachment,
                                                span.start_tiles,
                                                span.end_tiles,
                                                ++canonical_authority_order_);
            SetTileClear(span.start_tiles, span.end_tiles, false, 0, 0);
          }
        } else {
          canonical_authority_.MarkAttachment(pm.dst_attachment, pm.start_tiles,
                                              pm.end_tiles,
                                              ++canonical_authority_order_);
          SetTileClear(pm.start_tiles, pm.end_tiles, false, 0, 0);
        }
        any = true;
      }
      if (pm.has_hybrid_canonical && !pm.canonical_spans.empty() &&
          canonical_edram_) {
        pkey.fn_id = uint8_t((pm.is_depth ? 10u : 8u) + (dst_ms ? 1u : 0u));
        pkey.flags = attachment_flags;
        id<MTLRenderPipelineState> cpso =
            (__bridge id<MTLRenderPipelineState>)EnsureInPassMatPipeline(pkey);
        if (cpso) {
          for (const auto& csp : pm.canonical_spans) {
            const NSUInteger sc_h_end =
                std::min<NSUInteger>(csp.work_height, pass_height);
            if (sc_h_end <= csp.row_start) {
              continue;
            }
            const uint32_t column_end =
                std::min(csp.column_end, std::min(pm.tex_width, pass_width));
            if (csp.column_start >= column_end) {
              continue;
            }
            MTLScissorRect sc{csp.column_start, csp.row_start,
                              column_end - csp.column_start,
                              sc_h_end - csp.row_start};
            stream.SetCullMode(MTLCullModeNone);
            stream.SetDepthClipMode(MTLDepthClipModeClip);
            stream.SetViewport(vp);
            stream.SetScissorRect(sc);
            stream.SetRenderPipelineState(cpso);
            stream.SetDepthStencilState(
                (__bridge id<MTLDepthStencilState>)(pm.is_depth
                                                        ? inpass_depth_write_state_
                                                        : inpass_color_no_depth_state_));
            stream.SetStencilReferenceValues(0, 0);
            stream.SetBuffer(MetalEncodeStream::kStageFragment,
                             (__bridge id<MTLBuffer>)canonical_edram_, 0, 0);
            const RangeParams range{csp.start_tiles, csp.end_tiles};
            if (pm.is_depth) {
              const EdramSurfaceParams params = SurfaceParams(dk);
              stream.SetBytes(MetalEncodeStream::kStageFragment, &params,
                              sizeof(params), 1);
              stream.SetBytes(MetalEncodeStream::kStageFragment, &range,
                              sizeof(range), 2);
              stream.SetBytes(MetalEncodeStream::kStageFragment,
                              &csp.host_lane_mode, sizeof(csp.host_lane_mode),
                              3);
              stream.SetBuffer(
                  MetalEncodeStream::kStageFragment,
                  (__bridge id<MTLBuffer>)EnsureHostLaneBuffer(device_), 0, 4);
              InvalidateMsaaStencilCache(dst_mrt->msaa_texture(),
                                         kMsaaStencilMaterialize);
            } else {
              const uint32_t fmt = uint32_t(dk.GetColorFormat());
              const EdramSurfaceParams params = SurfaceParams(dk);
              stream.SetBytes(MetalEncodeStream::kStageFragment, &params,
                              sizeof(params), 1);
              stream.SetBytes(MetalEncodeStream::kStageFragment, &fmt,
                              sizeof(fmt), 2);
              stream.SetBytes(MetalEncodeStream::kStageFragment, &range,
                              sizeof(range), 3);
            }
            stream.DrawPrimitives(MTLPrimitiveTypeTriangle, 0, 3);
            ++pack_census_.canonical_mat_inpass;
            any = true;
          }
        }
      }
    } else {
      // Canonical fragment materialize in-pass.
      pkey.fn_id = uint8_t((pm.is_depth ? 10u : 8u) + (dst_ms ? 1u : 0u));
      id<MTLRenderPipelineState> pso =
          (__bridge id<MTLRenderPipelineState>)EnsureInPassMatPipeline(pkey);
      if (!pso || !canonical_edram_) {
        pm.valid = false;
        pm.fallback_operations.clear();
        continue;
      }
      MTLViewport vp{0.0, 0.0, double(pass_width), double(pass_height),
                     0.0, 1.0};
      MTLScissorRect sc{0, pm.row_start,
                        std::min<NSUInteger>(pm.tex_width, pass_width),
                        std::min<NSUInteger>(pm.work_height, pass_height) -
                            pm.row_start};
      stream.SetCullMode(MTLCullModeNone);
      stream.SetDepthClipMode(MTLDepthClipModeClip);
      stream.SetViewport(vp);
      stream.SetScissorRect(sc);
      stream.SetRenderPipelineState(pso);
      stream.SetDepthStencilState(
          (__bridge id<MTLDepthStencilState>)(pm.is_depth
                                                  ? inpass_depth_write_state_
                                                  : inpass_color_no_depth_state_));
      stream.SetStencilReferenceValues(0, 0);
      stream.SetBuffer(MetalEncodeStream::kStageFragment,
                       (__bridge id<MTLBuffer>)canonical_edram_, 0, 0);
      const RangeParams range{pm.start_tiles, pm.end_tiles};
      if (pm.is_depth) {
        const EdramSurfaceParams params = SurfaceParams(dk);
        stream.SetBytes(MetalEncodeStream::kStageFragment, &params,
                        sizeof(params), 1);
        stream.SetBytes(MetalEncodeStream::kStageFragment, &range,
                        sizeof(range), 2);
        stream.SetBytes(MetalEncodeStream::kStageFragment, &pm.hl_mode,
                        sizeof(pm.hl_mode), 3);
        stream.SetBuffer(MetalEncodeStream::kStageFragment,
                         (__bridge id<MTLBuffer>)EnsureHostLaneBuffer(device_),
                         0, 4);
        InvalidateMsaaStencilCache(dst_mrt->msaa_texture(),
                                   kMsaaStencilMaterialize);
      } else {
        const uint32_t fmt = uint32_t(dk.GetColorFormat());
        const EdramSurfaceParams params = SurfaceParams(dk);
        stream.SetBytes(MetalEncodeStream::kStageFragment, &params,
                        sizeof(params), 1);
        stream.SetBytes(MetalEncodeStream::kStageFragment, &fmt, sizeof(fmt),
                        2);
        stream.SetBytes(MetalEncodeStream::kStageFragment, &range,
                        sizeof(range), 3);
      }
      stream.DrawPrimitives(MTLPrimitiveTypeTriangle, 0, 3);
      ++pack_census_.canonical_mat_inpass;
      any = true;
    }
    pm.valid = false;
    pm.has_hybrid_canonical = false;
    pm.direct_sources.clear();
    pm.canonical_spans.clear();
    pm.fallback_operations.clear();
  }
  return any;
}

bool MetalRenderTargetCache::IsEdramDepthCurrently1xOwner(
    uint32_t depth_base, uint32_t pitch_1x,
    xenos::DepthRenderTargetFormat depth_format) const {
  if (!sample_edram_enabled_ || depth_base >= xenos::kEdramTileCount) {
    return false;
  }
  const auto& st = canonical_authority_.tile(depth_base);
  const uint64_t owner_att = st.any_newest_attachment();
  if (!owner_att) {
    return false;
  }
  const RenderTarget* owner = FindCanonicalAttachment(owner_att);
  if (!owner) {
    return false;
  }
  const RenderTargetKey& k = owner->key();
  return k.is_depth && k.msaa_samples == xenos::MsaaSamples::k1X &&
         k.base_tiles == depth_base && k.GetDepthFormat() == depth_format &&
         k.GetWidth() == pitch_1x;
}

bool MetalRenderTargetCache::IsEdramDepthCurrently2xOwner(
    uint32_t depth_base, uint32_t pitch_2x,
    xenos::DepthRenderTargetFormat depth_format) const {
  if (!sample_edram_enabled_ || depth_base >= xenos::kEdramTileCount) {
    return false;
  }
  const auto& st = canonical_authority_.tile(depth_base);
  const uint64_t owner_att = st.any_newest_attachment();
  if (!owner_att) {
    return false;
  }
  const RenderTarget* owner = FindCanonicalAttachment(owner_att);
  if (!owner) {
    return false;
  }
  const RenderTargetKey& k = owner->key();
  return k.is_depth && k.msaa_samples == xenos::MsaaSamples::k2X &&
         k.base_tiles == depth_base && k.GetDepthFormat() == depth_format &&
         k.GetWidth() == pitch_2x;
}

int32_t MetalRenderTargetCache::GetEdramTileMsaaOwner(
    uint32_t base_tiles, bool is_depth, uint32_t pitch_1x) const {
  if (!sample_edram_enabled_ || base_tiles >= xenos::kEdramTileCount) {
    return -2;
  }
  const auto& st = canonical_authority_.tile(base_tiles);
  if (st.location == MetalEdramAuthorityTracker::Location::kUnknown) {
    return -1;
  }
  const uint64_t owner_att = st.any_newest_attachment();
  if (!owner_att) {
    return -1;
  }
  const RenderTarget* owner = FindCanonicalAttachment(owner_att);
  if (!owner) {
    return -1;
  }
  const RenderTargetKey& k = owner->key();
  // RenderTargetKey::GetWidth() is pitch_tiles_at_32bpp * (80 >> (msaa >= 4x)).
  // Shift 4x back by 1 to compare against 1x-equivalent pixel pitch.
  const uint32_t owner_pitch_1x =
      k.GetWidth() << (k.msaa_samples >= xenos::MsaaSamples::k4X ? 1u : 0u);
  if (bool(k.is_depth) != is_depth || k.base_tiles != base_tiles ||
      owner_pitch_1x != pitch_1x) {
    return -2;
  }
  return int32_t(k.msaa_samples);
}

void MetalRenderTargetCache::ClearCache() {
  update_memo_.valid = false;
  mark_fast_memo_.valid = false;
  ++rt_update_generation_;
  // Derived state keyed by render-target identity, dropped BEFORE the shared
  // clear can destroy the targets it names. Both are same-frame/per-present
  // records, so dropping them costs nothing but a recomputation.
  d2c_lineage_.InvalidateAll();
  presentable_color_target_ = nullptr;  // borrowed from a render target.
  presentable_color_rt_ = nullptr;
  // Deferred releases are held until the submissions encoded against them
  // complete. The clear runs only at a fully quiesced boundary, so every one
  // of them is now releasable, and leaving them queued against submissions
  // that will never be revisited is exactly the retire-list inconsistency the
  // clear must not leave behind.
  DrainDeferredReleases(UINT64_MAX);
  // Keeps every render target that currently owns EDRAM data; destroys the
  // rest. Canonical EDRAM, its pipelines, and the resolve snapshots are not
  // touched by it and are retained by design.
  RenderTargetCache::ClearCache();
}

void MetalRenderTargetCache::GetEdramOwnersForDump(
    std::vector<EdramOwnerDump>& out) {
  out.clear();
  // The whole EDRAM as one 16-tile-pitch span (matching the snapshot-restore
  // layout and the offline decoder's expectations).
  resolve_dump_rectangles_.clear();
  GetResolveCopyRectanglesToDump(0, 16, xenos::kEdramTileCount / 16, 16,
                                 resolve_dump_rectangles_);
  for (const ResolveCopyDumpRectangle& rect : resolve_dump_rectangles_) {
    auto* rt = static_cast<MetalRenderTarget*>(rect.render_target);
    if (!rt) {
      continue;
    }
    EdramOwnerDump dump;
    dump.texture = rt->texture();
    dump.base_tiles = rt->key().base_tiles;
    dump.pitch_tiles = rt->key().GetPitchTiles();
    dump.msaa_samples = uint32_t(rt->key().msaa_samples);
    dump.is_depth = rt->key().is_depth;
    dump.is_float24_depth =
        rt->key().is_depth &&
        rt->key().GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8;
    dump.pixel_format = rt->pixel_format();
    dump.is_64bpp = uint32_t(rt->key().Is64bpp());
    dump.row_first = rect.row_first;
    dump.rows = rect.rows;
    out.push_back(dump);
  }
}

uint32_t MetalRenderTargetCache::GetTraceDrawIndexForOwnershipTrace() const {
  return command_processor_.trace_draw_index();
}

bool MetalRenderTargetCache::EnsureCanonicalMaterializePipeline() {
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!canonical_materialize_library_) {
    // Compile the same shared source used by the Metal conformance harness.
    // This keeps live color materialize/pack, addressing, depth formats, and
    // stencil word helpers under one source contract.
    NSString* src = [NSString stringWithUTF8String:kEdramMsl];
    NSError* err = nil;
    id<MTLLibrary> lib =
        [device newLibraryWithSource:src
                             options:EdramMslCompileOptions(
                                         edram_tile_width_samples(),
                                         edram_tile_height_samples())
                               error:&err];
    if (!lib) {
      XELOGE("MetalRenderTargetCache: canonical materialize library failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return false;
    }
    canonical_materialize_library_ = (__bridge_retained void*)lib;
  }
  return true;
}

uint32_t MetalRenderTargetCache::SurfaceShape(RenderTargetKey key,
                                              uint32_t fill_axes) const {
  const EdramSurfaceParams params = SurfaceParams(key);
  return params.msaa | (params.is_depth << 2) | (params.format_ints_log2 << 4) |
         (key.resource_format << 5) | (fill_axes << 9);
}

void* MetalRenderTargetCache::ShapedKernel(std::string_view name,
                                           uint32_t constant_index,
                                           uint32_t shape) {
  auto [found, added] =
      shaped_kernels_.try_emplace({name, constant_index, shape}, nullptr);
  if (!added) {
    return found->second;
  }
  NSError* error = nil;
  id<MTLFunction> function = ShapedEdramFunction(
      (__bridge id<MTLLibrary>)canonical_materialize_library_,
      [NSString stringWithUTF8String:name.data()], constant_index, shape,
      &error);
  id<MTLComputePipelineState> pipeline =
      function ? xe::ui::metal::NewComputePipeline(
                     (__bridge id<MTLDevice>)device_, function, &error)
               : nil;
  if (pipeline) {
    found->second = (__bridge_retained void*)pipeline;
  } else {
    XELOGE("MetalRenderTargetCache: {} pipeline failed: {}", name,
           error ? error.localizedDescription.UTF8String : "?");
  }
  return found->second;
}

void* MetalRenderTargetCache::EnsureCanonicalColorMsaaMaterializePipeline(
    MetalRenderTarget* render_target) {
  if (!render_target || !render_target->msaa_texture() ||
      (render_target->sample_count() != 2u &&
       render_target->sample_count() != 4u) ||
      !EnsureCanonicalMaterializePipeline()) {
    return nullptr;
  }
  const xenos::ColorRenderTargetFormat format =
      render_target->key().GetColorFormat();
  const bool raw_view = IsCanonicalColorRawViewFormat(format);
  const bool is_64bpp = render_target->key().Is64bpp();
  const MTLPixelFormat sync_pixel_format = CanonicalColorSyncPixelFormat(
      format, (MTLPixelFormat)render_target->pixel_format());
  const uint32_t shape = SurfaceShape(render_target->key(), 0);
  const uint64_t key = uint64_t(sync_pixel_format) |
                       (uint64_t(render_target->sample_count()) << 32u) |
                       (uint64_t(shape) << 40u) | (uint64_t(raw_view) << 62u) |
                       (uint64_t(is_64bpp) << 63u);
  auto found = canonical_color_msaa_materialize_pipelines_.find(key);
  if (found != canonical_color_msaa_materialize_pipelines_.end()) {
    return found->second;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  id<MTLLibrary> library =
      (__bridge id<MTLLibrary>)canonical_materialize_library_;
  NSError* error = nil;
  MTLRenderPipelineDescriptor* descriptor =
      [[MTLRenderPipelineDescriptor alloc] init];
  descriptor.vertexFunction = [library newFunctionWithName:@"xe_color_vs"];
  NSString* materialize_name =
      raw_view ? (is_64bpp ? @"materialize_color64_raw_ms_range_fs"
                           : @"materialize_color_raw_ms_range_fs")
               : (is_64bpp ? @"materialize_color64_ms_range_fs"
                            : @"materialize_color_ms_range_fs");
  descriptor.fragmentFunction =
      ShapedEdramFunction(library, materialize_name, 1, shape, &error);
  descriptor.colorAttachments[0].pixelFormat = sync_pixel_format;
  descriptor.rasterSampleCount = render_target->sample_count();
  id<MTLRenderPipelineState> materialize =
      [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
  if (!materialize) {
    XELOGE(
        "MetalRenderTargetCache: {}x canonical color MSAA materialize "
        "pipeline failed for format {}: {}",
        render_target->sample_count(), uint32_t(sync_pixel_format),
        error ? error.localizedDescription.UTF8String : "?");
    return nullptr;
  }
  void* retained = (__bridge_retained void*)materialize;
  canonical_color_msaa_materialize_pipelines_.emplace(key, retained);
  return retained;
}

bool MetalRenderTargetCache::EncodeCanonicalColorRange(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles, bool pack) {
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_buffer ||
      !render_target || render_target->key().is_depth ||
      (render_target->key().msaa_samples != xenos::MsaaSamples::k1X &&
       static_cast<MetalRenderTarget*>(render_target)->msaa_texture() !=
           nullptr) ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  const RenderTargetKey key = target->key();
  const xenos::ColorRenderTargetFormat color_format = key.GetColorFormat();
  if (!IsCanonicalColorFormatSupported(color_format)) {
    return false;
  }
  if (!pack) {
    if (!(((__bridge id<MTLTexture>)target->texture()).usage &
          MTLTextureUsageShaderWrite)) {
      return EncodeCanonicalColorFragmentMaterialize(
          command_buffer, render_target, start_tiles, end_tiles);
    }
    if (start_tiles <= key.base_tiles && end_tiles > key.base_tiles) {
      target->set_half_pixel_offset_fill_axes(0);
    }
  }
  id<MTLTexture> texture = GetCanonicalColorSyncTexture(
      (__bridge id<MTLTexture>)target->texture(), color_format);
  if (!texture) {
    return false;
  }
  // [pack][64bpp][raw view]
  static constexpr const char* kKernels[2][2][2] = {
      {{"materialize_color_range", "materialize_color_raw_range"},
       {"materialize_color64_range", "materialize_color64_raw_range"}},
      {{"pack_color_range", "pack_color_raw_range"},
       {"pack_color64_range", "pack_color64_raw_range"}}};
  static NSString* const kLabels[2][2][2] = {
      {{@"rtcache:canonical-color-materialize-range",
        @"rtcache:canonical-color-raw-materialize-range"},
       {@"rtcache:canonical-color64-materialize-range",
        @"rtcache:canonical-color64-raw-materialize-range"}},
      {{@"rtcache:canonical-color-pack-range",
        @"rtcache:canonical-color-raw-pack-range"},
       {@"rtcache:canonical-color64-pack-range",
        @"rtcache:canonical-color64-raw-pack-range"}}};
  const bool raw_view = IsCanonicalColorRawViewFormat(color_format);
  const bool is_64bpp = key.Is64bpp();
  const CanonicalRows rows =
      RangeRows(key, start_tiles, end_tiles, texture.height);
  if (!rows.end) {
    return false;
  }
  const uint32_t fill_axes = pack ? ScaledFillAxes(*target) : 0u;
  void* const pipeline = ShapedKernel(kKernels[pack][is_64bpp][raw_view], 1,
                                      SurfaceShape(key, fill_axes));
  if (!pipeline) {
    return false;
  }
  void* const pack_encoder = BeginPackEncoder(command_buffer);
  id<MTLComputeCommandEncoder> encoder =
      (__bridge id<MTLComputeCommandEncoder>)pack_encoder;
  encoder.label = kLabels[pack][is_64bpp][raw_view];
  [encoder setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
  DispatchColorRange(
      encoder, (__bridge id<MTLComputePipelineState>)pipeline,
      (__bridge id<MTLBuffer>)canonical_edram_, texture, SurfaceParams(key),
      uint32_t(color_format), {start_tiles, end_tiles}, rows.first_pixel(),
      MTLSizeMake(rows.width(texture.width), rows.end - rows.start, 1),
      /*max_group_height=*/pack ? 8 : NSUIntegerMax);
  EndPackEncoder(pack_encoder);
  return true;
}

bool MetalRenderTargetCache::EncodeCanonicalColorFragmentMaterialize(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  if (start_tiles <= target->key().base_tiles &&
      end_tiles > target->key().base_tiles) {
    target->set_half_pixel_offset_fill_axes(0);
  }
  const xenos::ColorRenderTargetFormat color_format =
      target->key().GetColorFormat();
  if (target->key().msaa_samples != xenos::MsaaSamples::k1X &&
      target->msaa_texture() != nullptr) {
    return false;
  }
  const bool raw_view = IsCanonicalColorRawViewFormat(color_format);
  id<MTLTexture> texture = GetCanonicalColorSyncTexture(
      (__bridge id<MTLTexture>)target->texture(), color_format);
  if (!texture) {
    return false;
  }
  const bool is_64bpp = target->key().Is64bpp();
  const uint32_t shape = SurfaceShape(target->key(), 0);
  const uint64_t key = uint64_t(texture.pixelFormat) | (uint64_t(1) << 32u) |
                       (uint64_t(shape) << 40u) | (uint64_t(raw_view) << 62u) |
                       (uint64_t(is_64bpp) << 63u);
  id<MTLRenderPipelineState> pipeline = nil;
  auto found = canonical_color_msaa_materialize_pipelines_.find(key);
  if (found != canonical_color_msaa_materialize_pipelines_.end()) {
    pipeline = (__bridge id<MTLRenderPipelineState>)found->second;
  } else {
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
    id<MTLLibrary> library =
        (__bridge id<MTLLibrary>)canonical_materialize_library_;
    MTLRenderPipelineDescriptor* descriptor =
        [[MTLRenderPipelineDescriptor alloc] init];
    descriptor.vertexFunction = [library newFunctionWithName:@"xe_color_vs"];
    NSString* fn_name = raw_view
                            ? (is_64bpp ? @"materialize_color64_raw_ms_range_fs"
                                        : @"materialize_color_raw_ms_range_fs")
                            : (is_64bpp ? @"materialize_color64_ms_range_fs"
                                        : @"materialize_color_ms_range_fs");
    NSError* error = nil;
    descriptor.fragmentFunction =
        ShapedEdramFunction(library, fn_name, 1, shape, &error);
    descriptor.colorAttachments[0].pixelFormat = texture.pixelFormat;
    descriptor.rasterSampleCount = 1;
    pipeline = [device newRenderPipelineStateWithDescriptor:descriptor
                                                      error:&error];
    if (!pipeline) {
      XELOGE("MetalRenderTargetCache: single-sample fragment materialize "
             "pipeline failed: {}",
             error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    canonical_color_msaa_materialize_pipelines_.emplace(
        key, (__bridge_retained void*)pipeline);
  }
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  uint32_t format = uint32_t(color_format);
  const EdramSurfaceParams params = SurfaceParams(target->key());
  const RangeParams range{start_tiles, end_tiles};
  const CanonicalRows rows =
      RangeRows(target->key(), start_tiles, end_tiles, texture.height);
  if (!rows.end) {
    return false;
  }
  NSString* label = is_64bpp ? @"rtcache:canonical-color64-materialize-range-fs"
                           : @"rtcache:canonical-color-materialize-range-fs";
  DrawColorRange(command, pipeline, canonical, texture, params, format, range,
                 rows.start, rows.end, rows.full_cover, label);
  return true;
}

bool MetalRenderTargetCache::EncodeCanonicalColorMsaaMaterialize(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_buffer ||
      !render_target || render_target->key().is_depth ||
      render_target->key().msaa_samples == xenos::MsaaSamples::k1X) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  if (start_tiles <= target->key().base_tiles &&
      end_tiles > target->key().base_tiles) {
    target->set_half_pixel_offset_fill_axes(0);
  }
  const xenos::ColorRenderTargetFormat color_format =
      target->key().GetColorFormat();
  uint32_t format = uint32_t(color_format);
  if (!IsCanonicalColorFormatSupported(color_format)) {
    return false;
  }
  void* pipeline_opaque =
      EnsureCanonicalColorMsaaMaterializePipeline(target);
  if (!pipeline_opaque) {
    return false;
  }
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLTexture> texture = GetCanonicalColorSyncTexture(
      (__bridge id<MTLTexture>)target->msaa_texture(), color_format);
  if (!texture) {
    return false;
  }
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  id<MTLRenderPipelineState> pipeline =
      (__bridge id<MTLRenderPipelineState>)pipeline_opaque;
  const EdramSurfaceParams params = SurfaceParams(target->key());
  const RangeParams range{start_tiles, end_tiles};
  const CanonicalRows rows =
      RangeRows(target->key(), start_tiles, end_tiles, texture.height);
  if (!rows.end) {
    return false;
  }
  const bool raw_view = IsCanonicalColorRawViewFormat(color_format);
  const bool is_64bpp = target->key().Is64bpp();
  NSString* label =
      raw_view
          ? (is_64bpp
                 ? @"rtcache:canonical-color64-raw-materialize-msaa-range"
                 : @"rtcache:canonical-color-raw-materialize-msaa-range")
          : (is_64bpp
                 ? @"rtcache:canonical-color64-materialize-msaa-range"
                 : @"rtcache:canonical-color-materialize-msaa-range");
  DrawColorRange(command, pipeline, canonical, texture, params, format, range,
                 rows.start, rows.end, rows.full_cover, label);
  return true;
}

bool MetalRenderTargetCache::EncodeCanonicalColorMsaaPack(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_buffer ||
      !render_target || render_target->key().is_depth ||
      render_target->key().msaa_samples == xenos::MsaaSamples::k1X) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  const xenos::ColorRenderTargetFormat color_format =
      target->key().GetColorFormat();
  uint32_t format = uint32_t(color_format);
  if (!IsCanonicalColorFormatSupported(color_format) ||
      !EnsureCanonicalColorMsaaMaterializePipeline(target)) {
    return false;
  }
  id<MTLTexture> texture = GetCanonicalColorSyncTexture(
      (__bridge id<MTLTexture>)target->msaa_texture(), color_format);
  if (!texture) {
    return false;
  }
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  const bool raw_view = IsCanonicalColorRawViewFormat(color_format);
  const bool is_64bpp = target->key().Is64bpp();
  const EdramSurfaceParams params = SurfaceParams(target->key());
  const RangeParams range{start_tiles, end_tiles};
  NSString* label = raw_view
                      ? (is_64bpp
                             ? @"rtcache:canonical-color64-raw-pack-msaa-range"
                             : @"rtcache:canonical-color-raw-pack-msaa-range")
                      : (is_64bpp
                             ? @"rtcache:canonical-color64-pack-msaa-range"
                             : @"rtcache:canonical-color-pack-msaa-range");
  const CanonicalRows rows =
      RangeRows(target->key(), start_tiles, end_tiles, texture.height);
  if (!rows.end) {
    return false;
  }
  const uint32_t fill_axes = ScaledFillAxes(*target);
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)ShapedKernel(
          raw_view ? (is_64bpp ? "pack_color64_raw_ms_range_px"
                               : "pack_color_raw_ms_range_px")
                   : (is_64bpp ? "pack_color64_ms_range_px"
                               : "pack_color_ms_range_px"),
          1, SurfaceShape(target->key(), fill_axes));
  if (!pipeline) {
    return false;
  }
  void* const pack_encoder = BeginPackEncoder(command_buffer);
  id<MTLComputeCommandEncoder> encoder =
      (__bridge id<MTLComputeCommandEncoder>)pack_encoder;
  encoder.label = label;
  [encoder setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
  DispatchColorRange(
      encoder, pipeline, canonical, texture, params, format, range,
      rows.first_pixel(),
      MTLSizeMake(rows.width(texture.width), rows.end - rows.start, 1),
      /*max_group_height=*/NSUIntegerMax);
  EndPackEncoder(pack_encoder);
  return true;
}

void MetalRenderTargetCache::ExpandEdramSnapshotToScale(
    const uint32_t* snapshot, uint32_t* scaled) const {
  const uint32_t sx = draw_resolution_scale_x(), sy = draw_resolution_scale_y();
  const uint32_t tile_w = xenos::kEdramTileWidthSamples;
  const uint32_t tile_h = xenos::kEdramTileHeightSamples;
  const uint32_t scaled_tile_w = tile_w * sx;
  const size_t tile_words = size_t(tile_w) * tile_h;
  const size_t scaled_tile_words = tile_words * sx * sy;
  for (uint32_t tile = 0; tile < xenos::kEdramTileCount; ++tile) {
    const uint32_t* src = snapshot + tile * tile_words;
    uint32_t* dst = scaled + tile * scaled_tile_words;
    for (uint32_t y = 0; y < tile_h; ++y) {
      for (uint32_t x = 0; x < tile_w; ++x) {
        uint32_t word = src[y * tile_w + x];
        for (uint32_t j = 0; j < sy; ++j) {
          uint32_t* row = dst + size_t(y * sy + j) * scaled_tile_w + x * sx;
          for (uint32_t i = 0; i < sx; ++i) {
            row[i] = word;
          }
        }
      }
    }
  }
}

void MetalRenderTargetCache::CompactScaledEdramToSnapshot(
    const uint32_t* scaled, uint32_t* snapshot) const {
  const uint32_t sx = draw_resolution_scale_x(), sy = draw_resolution_scale_y();
  const uint32_t tile_w = xenos::kEdramTileWidthSamples;
  const uint32_t tile_h = xenos::kEdramTileHeightSamples;
  const uint32_t scaled_tile_w = tile_w * sx;
  const size_t tile_words = size_t(tile_w) * tile_h;
  const size_t scaled_tile_words = tile_words * sx * sy;
  for (uint32_t tile = 0; tile < xenos::kEdramTileCount; ++tile) {
    const uint32_t* src = scaled + tile * scaled_tile_words;
    uint32_t* dst = snapshot + tile * tile_words;
    for (uint32_t y = 0; y < tile_h; ++y) {
      const uint32_t* row = src + size_t(y * sy + (sy >> 1)) * scaled_tile_w;
      for (uint32_t x = 0; x < tile_w; ++x) {
        dst[y * tile_w + x] = row[x * sx + (sx >> 1)];
      }
    }
  }
}

bool MetalRenderTargetCache::RestoreCanonicalEdram(const void* snapshot) {
  if (!sample_edram_enabled_ || !canonical_edram_ || !snapshot) {
    return false;
  }
  @autoreleasepool {
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
    id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
    id<MTLBuffer> staging = nil;
    if (IsDrawResolutionScaled()) {
      // The snapshot is 1x. Each of its words is replicated into its sx x sy
      // block of the scaled tile, as raw single-sample words: exact for
      // single-sample and depth surfaces (the depth column swap commutes with
      // the replication), approximate for MSAA and 64bpp history, whose scaled
      // sample positions depend on the format that later reads them.
      staging = [device newBufferWithLength:canonical_edram_size()
                                    options:MTLResourceStorageModeShared];
      if (staging) {
        ExpandEdramSnapshotToScale(static_cast<const uint32_t*>(snapshot),
                                   static_cast<uint32_t*>(staging.contents));
      }
    } else {
      staging = [device newBufferWithBytes:snapshot
                                    length:kCanonicalEdramSize
                                   options:MTLResourceStorageModeShared];
    }
    id<MTLCommandQueue> queue = [device newCommandQueue];
    if (!staging || !queue) {
      XELOGE("MetalRenderTargetCache: canonical EDRAM restore allocation failed");
      return false;
    }
    id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
    blit.label = @"rtcache:canonical-restore";
    [blit copyFromBuffer:staging
             sourceOffset:0
                 toBuffer:canonical
        destinationOffset:0
                     size:canonical_edram_size()];
    [blit endEncoding];
    [command_buffer commit];
    [command_buffer waitUntilCompleted];
    if (command_buffer.error) {
      XELOGE("MetalRenderTargetCache: canonical EDRAM restore failed: {}",
             command_buffer.error.localizedDescription.UTF8String);
      return false;
    }
  }
  canonical_authority_.MarkCanonical(0, xenos::kEdramTileCount,
                                     ++canonical_authority_order_);
  census_clear_tiles_.fill(0);
  ResetTileClears();
  return true;
}

bool MetalRenderTargetCache::DumpCanonicalEdram(
    void* command_queue, std::vector<uint8_t>& edram_out) {
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_queue) {
    return false;
  }
  @autoreleasepool {
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
    id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
    id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)command_queue;
    id<MTLBuffer> staging =
        [device newBufferWithLength:canonical_edram_size()
                            options:MTLResourceStorageModeShared];
    if (!staging) {
      XELOGE("MetalRenderTargetCache: canonical EDRAM dump allocation failed");
      return false;
    }
    id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
    if (!FlushLazyCanonicalClears((__bridge const void*)command_buffer, 0,
                                  xenos::kEdramTileCount)) {
      return false;
    }
    id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
    blit.label = @"rtcache:canonical-dump";
    [blit copyFromBuffer:canonical
            sourceOffset:0
                toBuffer:staging
       destinationOffset:0
                    size:canonical_edram_size()];
    [blit endEncoding];
    [command_buffer commit];
    [command_buffer waitUntilCompleted];
    if (command_buffer.error) {
      XELOGE("MetalRenderTargetCache: canonical EDRAM dump failed: {}",
             command_buffer.error.localizedDescription.UTF8String);
      return false;
    }
    edram_out.resize(kCanonicalEdramSize);
    if (IsDrawResolutionScaled()) {
      // The dump keeps the 1x layout: each word is the representative word of
      // its sx x sy block, so restoring a dump and dumping again round-trips.
      CompactScaledEdramToSnapshot(
          static_cast<const uint32_t*>(staging.contents),
          reinterpret_cast<uint32_t*>(edram_out.data()));
    } else {
      std::memcpy(edram_out.data(), staging.contents, kCanonicalEdramSize);
    }
  }
  return true;
}

void MetalRenderTargetCache::RestoreEdramSnapshot(const void* snapshot) {
  // A snapshot restore replaces EDRAM content wholesale: no prior lend can
  // prove a return against it.
  d2c_lineage_.InvalidateAll();
  // Full-EDRAM 1280-pitch k_8_8_8_8 render target owning all tiles.
  RenderTarget* full_rt = PrepareFullEdram1280xRenderTargetForSnapshotRestoration(
      xenos::ColorRenderTargetFormat::k_8_8_8_8);
  if (!full_rt) {
    XELOGW("MetalRenderTargetCache: EDRAM snapshot restore RT unavailable");
    return;
  }
  auto* rt = static_cast<MetalRenderTarget*>(full_rt);
  // The restore target owns, and is uploaded, every tile.
  if (!GrowRenderTarget(rt, GetFullRenderTargetTextureHeight(rt->key()))) {
    XELOGW("MetalRenderTargetCache: EDRAM snapshot restore RT unavailable");
    return;
  }
  id<MTLTexture> texture = (__bridge id<MTLTexture>)rt->texture();
  if (IsDrawResolutionScaled()) {
    // The canonical restore below marks every tile canonical, so the host
    // render target is rematerialized from it before use; its 1x upload here
    // would be both superseded and laid out for a 1280-wide texture.
    if (sample_edram_enabled_ && canonical_edram_ &&
        RestoreCanonicalEdram(snapshot)) {
      XELOGI("MetalRenderTargetCache: EDRAM snapshot restored into the scaled "
             "canonical EDRAM");
    } else {
      XELOGW("MetalRenderTargetCache: EDRAM snapshot restore at a draw "
             "resolution scale requires canonical EDRAM");
    }
    return;
  }
  {
    // Diagnostic: sample the snapshot content (is it real data or a fill
    // pattern?). Words from the depth region (tiles ~16+) and a simple sum.
    const uint32_t* words = static_cast<const uint32_t*>(snapshot);
    uint64_t sum = 0;
    for (uint32_t i = 0; i < 4096; ++i) {
      sum += words[i * 512];
    }
    XELOGI(
        "MetalRenderTargetCache: EDRAM snapshot sample w[0]={:08X} "
        "w[20K]={:08X} w[500K]={:08X} w[2M]={:08X} sum16M={:016X}",
        words[0], words[20000], words[500000], words[2000000], sum);
  }
  // Reorder the tile-major snapshot (2048 tiles of 80x16 32bpp samples) into
  // the 1280-wide (16 tiles per row) row-major layout.
  uint32_t width = uint32_t(texture.width);    // 1280
  uint32_t height = uint32_t(texture.height);  // covers 2048 tiles
  const uint32_t tile_w = xenos::kEdramTileWidthSamples;    // 80
  const uint32_t tile_h = xenos::kEdramTileHeightSamples;   // 16
  uint32_t tiles_per_row = width / tile_w;                  // 16
  uint32_t row_bytes = width * 4;
  std::unique_ptr<uint8_t[]> reordered(new uint8_t[size_t(row_bytes) * height]);
  std::memset(reordered.get(), 0, size_t(row_bytes) * height);
  const uint8_t* src = static_cast<const uint8_t*>(snapshot);
  uint32_t tile_count = xenos::kEdramTileCount;
  for (uint32_t tile = 0; tile < tile_count; ++tile) {
    uint32_t tx = (tile % tiles_per_row) * tile_w;
    uint32_t ty = (tile / tiles_per_row) * tile_h;
    if (ty + tile_h > height) {
      break;
    }
    const uint8_t* tile_src = src + size_t(tile) * tile_w * tile_h * 4;
    for (uint32_t row = 0; row < tile_h; ++row) {
      std::memcpy(reordered.get() + size_t(ty + row) * row_bytes + tx * 4,
                  tile_src + size_t(row) * tile_w * 4, tile_w * 4);
    }
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  id<MTLBuffer> staging =
      [device newBufferWithBytes:reordered.get()
                          length:size_t(row_bytes) * height
                         options:MTLResourceStorageModeShared];
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)
      command_processor_.PrepareTransferCommandBuffer(uint32_t(MetalTransferSite::kSnapshotRestore));
  if (!staging || !cb) {
    return;
  }
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  blit.label = @"rtcache:edram-restore";
  [blit copyFromBuffer:staging
             sourceOffset:0
        sourceBytesPerRow:row_bytes
      sourceBytesPerImage:size_t(row_bytes) * height
               sourceSize:MTLSizeMake(width, height, 1)
                toTexture:texture
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
  [blit endEncoding];
  XELOGI("MetalRenderTargetCache: EDRAM snapshot restored into {}",
         full_rt->key().GetDebugName());
  if (sample_edram_enabled_ && canonical_edram_) {
    RestoreCanonicalEdram(snapshot);
  }
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe
