/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_xenos_sample_positions.h"
#include "xenia/gpu/metal/metal_render_target_cache.h"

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
#include "xenia/gpu/render_target_transfer_class.h"
#include "xenia/gpu/xenos.h"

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
}  // namespace

namespace {
// Sample-space -> pixel shifts for a key (Xenos MSAA: 2x doubles vertical
// samples, 4x doubles both).
void GetMsaaShifts(uint32_t msaa_samples, uint32_t& x_shift,
                   uint32_t& y_shift) {
  EdramMsaaShifts shifts = GetEdramMsaaShifts(msaa_samples);
  x_shift = shifts.x;
  y_shift = shifts.y;
}
// XE_METAL_RANGE_CENSUS=1: for every range operation, the rows it dispatched
// (clipped at the end tile) against the rows above its first tile row that it
// could also have skipped. Logged at shutdown.
struct RangeDispatchCensus {
  uint64_t dispatches = 0;
  uint64_t rows_full = 0;
  uint64_t rows_dispatched = 0;
  uint64_t rows_skippable = 0;
};
RangeDispatchCensus s_range_census;
const bool s_range_census_enabled =
    std::getenv("XE_METAL_RANGE_CENSUS") != nullptr;
NSUInteger GetCanonicalRangeTextureHeight(
    uint32_t base_tiles, uint32_t pitch_tiles, uint32_t msaa_samples,
    uint32_t start_tiles, uint32_t end_tiles, NSUInteger texture_height,
    uint32_t scale_y) {
  uint32_t x_shift, y_shift;
  GetMsaaShifts(msaa_samples, x_shift, y_shift);
  (void)x_shift;
  uint32_t height = ComputeCanonicalRangeTextureHeight(
      base_tiles, pitch_tiles, y_shift, end_tiles, uint32_t(texture_height),
      scale_y);
  if (s_range_census_enabled) {
    uint32_t row_start = std::min(
        height, ComputeCanonicalRangeTextureRowStart(
                    base_tiles, pitch_tiles, y_shift, start_tiles,
                    uint32_t(texture_height), scale_y));
    ++s_range_census.dispatches;
    s_range_census.rows_full += texture_height;
    s_range_census.rows_dispatched += height;
    s_range_census.rows_skippable += row_start;
  }
  return height;
}
// The first texture row a range operation can touch: every row above it lies
// in a tile row strictly above the one holding start_tiles, so the range
// shaders' in-range test rejects all of it. Range passes start their scissor
// here and range kernels their dispatch (XE_METAL_RANGE_ROW_START=0 restores
// row 0). FEAR: about 20 depth MSAA packs and 20 materializes a frame, each
// covering every row above its range (2026-10-18).
NSUInteger GetCanonicalRangeTextureRowStart(
    uint32_t base_tiles, uint32_t pitch_tiles, uint32_t msaa_samples,
    uint32_t start_tiles, NSUInteger work_height, NSUInteger texture_height,
    uint32_t scale_y) {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_RANGE_ROW_START");
    return !(v && v[0] == '0' && !v[1]);
  }();
  if (!s_enabled) {
    return 0;
  }
  uint32_t x_shift, y_shift;
  GetMsaaShifts(msaa_samples, x_shift, y_shift);
  (void)x_shift;
  uint32_t row_start = ComputeCanonicalRangeTextureRowStart(
      base_tiles, pitch_tiles, y_shift, start_tiles, uint32_t(texture_height),
      scale_y);
  return std::min<NSUInteger>(row_start, work_height);
}
// Tight materialize render passes (XE_METAL_MATERIALIZE_TIGHT_PASS=0 rolls
// back): bound pass.renderTargetWidth/Height to [0, work_height) so Apple TBDR
// never loads/stores rows below the materialized range, switch loadAction to
// DontCare only when work_height == texture_height and [start_tiles, end_tiles)
// covers every pixel in the full attachment (partial-height passes must keep
// Load so TBDR tiles spanning work_height do not clobber rows below the pass),
// and fold a full-span single two-source depth reconcile into the base draw.
bool MaterializeTightPassEnabled() {
  static const bool s_enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_MATERIALIZE_TIGHT_PASS"), true);
  return s_enabled;
}
bool DirectCrossMsaaEnabled() {
  static const bool s_enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_CROSS_MSAA"), true);
  return s_enabled;
}
bool InPassMaterializeEnabled() {
  static const bool s_enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_IN_PASS_MATERIALIZE"), true);
  return s_enabled;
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
  // XE_METAL_SCALED_MSAA_DEPTH=0: a scaled depth snapshot of a multisampled
  // surface keeps the selected sample's depth instead of the depth at the
  // guest-scaled sample offset (exact rollback; see xe_resolve_snapshot_depth).
  static const bool scaled_msaa_depth = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_SCALED_MSAA_DEPTH"), true);
  options.preprocessorMacros = @{
    @"XE_EDRAM_TILE_WIDTH_SAMPLES" :
        [NSString stringWithFormat:@"%uu", tile_width_samples],
    @"XE_EDRAM_TILE_HEIGHT_SAMPLES" :
        [NSString stringWithFormat:@"%uu", tile_height_samples],
    @"XE_RESOLVE_AVERAGE_FLOAT" : average_float ? @"1" : @"0",
    @"XE_SCALED_MSAA_DEPTH" : scaled_msaa_depth ? @"1" : @"0",
  };
  return options;
}
bool IsCanonicalColorFormatSupported(xenos::ColorRenderTargetFormat format) {
  switch (format) {
    case xenos::ColorRenderTargetFormat::k_8_8_8_8:
    case xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA:
    case xenos::ColorRenderTargetFormat::k_2_10_10_10:
    case xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT:
    case xenos::ColorRenderTargetFormat::k_16_16:
    case xenos::ColorRenderTargetFormat::k_16_16_16_16:
    case xenos::ColorRenderTargetFormat::k_16_16_FLOAT:
    case xenos::ColorRenderTargetFormat::k_16_16_16_16_FLOAT:
    case xenos::ColorRenderTargetFormat::k_32_FLOAT:
    case xenos::ColorRenderTargetFormat::k_32_32_FLOAT:
      return true;
    default:
      return false;
  }
}
bool IsCanonicalColorRawViewFormat(
    xenos::ColorRenderTargetFormat format) {
  switch (format) {
    case xenos::ColorRenderTargetFormat::k_16_16_FLOAT:
    case xenos::ColorRenderTargetFormat::k_16_16_16_16_FLOAT:
    case xenos::ColorRenderTargetFormat::k_32_FLOAT:
    case xenos::ColorRenderTargetFormat::k_32_32_FLOAT:
      return true;
    default:
      return false;
  }
}
MTLPixelFormat CanonicalColorSyncPixelFormat(
    xenos::ColorRenderTargetFormat format, MTLPixelFormat storage_format) {
  switch (format) {
    case xenos::ColorRenderTargetFormat::k_16_16_FLOAT:
      return MTLPixelFormatRG16Uint;
    case xenos::ColorRenderTargetFormat::k_16_16_16_16_FLOAT:
      return MTLPixelFormatRGBA16Uint;
    case xenos::ColorRenderTargetFormat::k_32_FLOAT:
      return MTLPixelFormatR32Uint;
    case xenos::ColorRenderTargetFormat::k_32_32_FLOAT:
      return MTLPixelFormatRG32Uint;
    default:
      return storage_format;
  }
}
id<MTLTexture> GetCanonicalColorSyncTexture(
    id<MTLTexture> storage_texture, xenos::ColorRenderTargetFormat format) {
  if (!storage_texture || !IsCanonicalColorRawViewFormat(format)) {
    return storage_texture;
  }
  return [storage_texture
      newTextureViewWithPixelFormat:CanonicalColorSyncPixelFormat(
                                        format, storage_texture.pixelFormat)];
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
      device_(device) {}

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
      sample_edram_enabled_ && !IsWindowOffsetInEdramSupported() &&
      IsMetalEnvironmentFlagEnabled("XE_METAL_RT_GROW", true);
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
  const bool canonical_restore_self_check_requested =
      IsMetalEnvironmentFlagEnabled("XE_METAL_SAMPLE_EDRAM_SELF_CHECK");
  const bool canonical_full_sync_requested =
      IsMetalEnvironmentFlagEnabled("XE_METAL_SAMPLE_EDRAM_FULL_SYNC");
  // Stage B (implement-metal-depth-semantics): host-depth ownership.
  // PROMOTED DEFAULT-ON 2026-08-01 (docs/dev/metal_depth_semantics_probe.md:
  // corpus + determinism + live gates green; matched-content perf gate shows
  // no regression with two valid samples per mode). Exact rollback:
  // XE_METAL_HOST_DEPTH=0. The predicate additionally fails closed while the
  // Stage A float24 PS conversion is engaged (both-gates arms self-disable).
  host_depth_gate_enabled_ =
      IsMetalEnvironmentFlagEnabled("XE_METAL_HOST_DEPTH", true);
  f24_ps_engaged_ = MetalF24PsEngaged(EffectiveMetalF24PsMode(
      std::getenv("XE_METAL_F24_PS"),
      cvars::depth_float24_convert_in_pixel_shader));
  if (host_depth_gate_enabled_ && f24_ps_engaged_) {
    XELOGW(
        "MetalRenderTargetCache: host-depth ownership self-disables while "
        "float24 pixel-shader conversion is engaged (PS-converted depth "
        "carries no extra host precision); set "
        "depth_float24_convert_in_pixel_shader=false or use "
        "XE_METAL_F24_PS=0 to run Stage B arms");
  } else if (host_depth_gate_enabled_) {
    XELOGI("MetalRenderTargetCache: host-depth ownership ENGAGED (stage B)");
  }
  // Depth-to-depth host precision (RDR speckle, 2026-09-17): a float24 depth
  // target re-bound at another MSAA count (or another key of the same
  // encoding) is planned as a depth->depth transfer WITHOUT a separate
  // host-depth source (the planner drops it when it equals the transfer
  // source). The reference performs that transfer as a direct host-float
  // copy; our canonical round trip packs the source to 20e4 words and
  // materializes the destination from them, so every EQUAL test of the
  // following pass fails against the quantized value. Treat the transfer
  // source as the host-precision source: same in-plan lane refresh and the
  // same pointwise pack(host)==guest predicate. Exact rollback:
  // XE_METAL_HOST_DEPTH_D2D=0.
  host_depth_d2d_enabled_ =
      IsMetalEnvironmentFlagEnabled("XE_METAL_HOST_DEPTH_D2D", true);
  const bool canonical_depth_requested =
      IsMetalEnvironmentFlagEnabled("XE_METAL_CANONICAL_DEPTH");
  canonical_depth_enabled_ = sample_edram_enabled_ && canonical_depth_requested;
  if (canonical_depth_requested && !sample_edram_enabled_) {
    XELOGW(
        "MetalRenderTargetCache: ignoring XE_METAL_CANONICAL_DEPTH=1 because "
        "XE_METAL_SAMPLE_EDRAM=1 is not active");
  }
  if (sample_edram_enabled_ || canonical_depth_enabled_) {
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
      canonical_depth_enabled_ = false;
    } else {
      buffer.label = @"xe_canonical_edram";
      canonical_edram_ = (__bridge_retained void*)buffer;
      XELOGI(
          "MetalRenderTargetCache: canonical per-sample EDRAM enabled "
          "({} MB private buffer){}",
          canonical_edram_size() / (1024 * 1024),
          canonical_depth_enabled_ ? " [depth authority]" : "");
      if (sample_edram_raster_enabled_) {
        XELOGI(
            "MetalRenderTargetCache: canonical real-MSAA raster authority "
            "enabled (default pipeline; XE_METAL_SAMPLE_EDRAM=0 rolls back)");
      }
    }
  }
  if (sample_edram_enabled_) {
    // Build both real-MSAA depth/stencil pipeline sets while the gate is
    // initialized. This makes a gated corpus run validate the exact live PSOs
    // task 3.5 will schedule, rather than deferring the first compile until an
    // authority transition is already in flight.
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
  canonical_restore_self_check_enabled_ =
      sample_edram_enabled_ && canonical_restore_self_check_requested;
  if (canonical_restore_self_check_enabled_) {
    XELOGW(
        "MetalRenderTargetCache: canonical restore SELF-CHECK diagnostic "
        "enabled (full 10 MiB dump/materialize/pack validation)");
  } else if (canonical_restore_self_check_requested) {
    XELOGW(
        "MetalRenderTargetCache: ignoring "
        "XE_METAL_SAMPLE_EDRAM_SELF_CHECK=1 because canonical EDRAM is not "
        "active");
  }
  canonical_full_sync_enabled_ =
      sample_edram_enabled_ && canonical_full_sync_requested;
  if (canonical_full_sync_enabled_) {
    XELOGW(
        "MetalRenderTargetCache: canonical FULL SYNC diagnostic enabled "
        "(commit+wait after every ownership-transfer batch)");
  } else if (canonical_full_sync_requested) {
    XELOGW(
        "MetalRenderTargetCache: ignoring XE_METAL_SAMPLE_EDRAM_FULL_SYNC=1 "
        "because XE_METAL_SAMPLE_EDRAM=1 is not active");
  }
  return true;
}

void MetalRenderTargetCache::Shutdown() {
  if (s_range_census_enabled && s_range_census.dispatches) {
    XELOGI(
        "MetalRangeCensus final: dispatches {} full_rows {} dispatched_rows {} "
        "({:.1f}% of full) skippable_above_start {} ({:.1f}% of dispatched)",
        s_range_census.dispatches, s_range_census.rows_full,
        s_range_census.rows_dispatched,
        100.0 * double(s_range_census.rows_dispatched) /
            double(s_range_census.rows_full),
        s_range_census.rows_skippable,
        100.0 * double(s_range_census.rows_skippable) /
            double(std::max<uint64_t>(s_range_census.rows_dispatched, 1)));
    s_range_census = RangeDispatchCensus();
  }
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
    }
  }
  resolve_snapshots_.clear();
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
    release_render_pipeline(pipelines.materialize_depth);
    release_render_pipeline(pipelines.materialize_sten);
    release_compute_pipeline(pipelines.pack);
    release_compute_pipeline(pipelines.pack_cov);
    release_compute_pipeline(pipelines.pack_range);
    release_compute_pipeline(pipelines.pack_ms_range_px);
    release_render_pipeline(pipelines.mat_depth_range);
    release_render_pipeline(pipelines.mat_sten_range);
    release_compute_pipeline(pipelines.pack_ms_range);
    release_compute_pipeline(pipelines.lane_store);
    release_render_pipeline(pipelines.mat_depth_ms_range);
    release_render_pipeline(pipelines.mat_sten_ms_range);
    release_render_pipeline(pipelines.mat_depth_sten_range);
    release_depth_state(pipelines.depth_state);
    for (void*& bit_state : pipelines.bit_states) {
      release_depth_state(bit_state);
    }
    release_render_pipeline(pipelines.extract_sten);
    release_compute_pipeline(pipelines.pack_ms_range_cached);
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
  if (msaa_stencil_verify_buffer_) {
    id<MTLBuffer> released =
        (__bridge_transfer id<MTLBuffer>)msaa_stencil_verify_buffer_;
    (void)released;
    msaa_stencil_verify_buffer_ = nullptr;
  }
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
  if (canonical_materialize_pipeline_) {
    id<MTLComputePipelineState> released =
        (__bridge_transfer id<MTLComputePipelineState>)canonical_materialize_pipeline_;
    (void)released;
    canonical_materialize_pipeline_ = nullptr;
  }
  if (canonical_pack_pipeline_) {
    id<MTLComputePipelineState> released =
        (__bridge_transfer id<MTLComputePipelineState>)canonical_pack_pipeline_;
    (void)released;
    canonical_pack_pipeline_ = nullptr;
  }
  release_compute_pipeline(canonical_materialize64_pipeline_);
  release_compute_pipeline(canonical_pack64_pipeline_);
  release_compute_pipeline(canonical_materialize_raw_pipeline_);
  release_compute_pipeline(canonical_pack_raw_pipeline_);
  release_compute_pipeline(canonical_materialize64_raw_pipeline_);
  release_compute_pipeline(canonical_pack64_raw_pipeline_);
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
  release_compute_pipeline(canonical_color_fused_fwd_pipeline_);
  release_compute_pipeline(canonical_depth_fused_pipeline_);
  release_compute_pipeline(canonical_depth_fused_fwd_pipeline_);
  release_compute_pipeline(snapshot_scatter_color_pipeline_);
  release_compute_pipeline(snapshot_scatter_depth_pipeline_);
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
  if (canonical_color_msaa_pack_pipeline_) {
    id<MTLComputePipelineState> released =
        (__bridge_transfer id<MTLComputePipelineState>)
            canonical_color_msaa_pack_pipeline_;
    (void)released;
    canonical_color_msaa_pack_pipeline_ = nullptr;
  }
  release_compute_pipeline(canonical_color64_msaa_pack_pipeline_);
  release_compute_pipeline(canonical_color_raw_msaa_pack_pipeline_);
  release_compute_pipeline(canonical_color64_raw_msaa_pack_pipeline_);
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
  return enabled && sample_edram_enabled && !is_depth && single_sample &&
         !IsCanonicalColorRawViewFormat(color_format);
}
bool PackFillHpoEnabled() {
  static const bool s_enabled =
      ParseMetalEnvironmentFlag(std::getenv("XE_METAL_PACK_FILL_HPO"), true);
  return s_enabled;
}
bool ResolveFillHpoEnabled() {
  static const bool s_enabled =
      ParseMetalEnvironmentFlag(std::getenv("XE_METAL_RESOLVE_FILL_HPO"), true);
  return s_enabled;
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
  ++render_target_growth_count_;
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
  // Wave 4B: Scale-Aware MSAA Demotion (XE_METAL_SCALED_MSAA_CAP):
  //   0 = off (keep full host 2x/4x MSAA at all scales)
  //   1 = default ON: demote host MSAA to 1x at >= 2x draw resolution scale
  //       (2x = 4x SSAA, 3x = 9x SSAA; keeps EDRAM tile layout 100% unchanged)
  //   2 = demote host MSAA to 1x only at >= 3x draw resolution scale
  //   3 = force demote host MSAA to 1x at all scales (conformance testing)
  static const uint32_t s_cap_mode = [] {
    const char* v = std::getenv("XE_METAL_SCALED_MSAA_CAP");
    if (!v || !v[0]) {
      return 1u;
    }
    return uint32_t(std::strtoul(v, nullptr, 10));
  }();
  if (s_cap_mode == 0u) {
    return false;
  }
  if (s_cap_mode >= 3u) {
    return true;
  }
  const uint32_t max_scale =
      std::max(draw_resolution_scale_x(), draw_resolution_scale_y());
  if (s_cap_mode == 2u) {
    return max_scale >= 3u;
  }
  return max_scale >= 2u;
}

bool MetalRenderTargetCache::EnsureCurrentMsaaCompanions(
    bool depth_always_writes) {
  if (!sample_edram_raster_enabled_) {
    return true;
  }

  RenderTarget* const* used = last_update_used_render_targets();
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  const uint32_t* lengths = last_update_used_render_target_lengths_tiles();
  const uint32_t* starts = last_update_used_render_target_starts_tiles();
  static const bool s_memo_enabled =
      IsMetalEnvironmentFlagEnabled("XE_METAL_MSAA_COMPANION_MEMO", true);
  constexpr size_t kSlots = xenos::kMaxColorRenderTargets + 1;
  MsaaCompanionMemo& memo = msaa_companion_memo_;
  const uint64_t auth_version = canonical_authority_.version();
  if (s_memo_enabled && memo.valid && memo.epoch == render_target_epoch_ &&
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
      // Never demote a depth MSAA surface whose EDRAM tiles hold non-uniform
      // live data from a strictly lower-MSAA surface (e.g. RDR's 2x float24
      // Z-prepass rebound at 4x for a stencil-only pass, or 1x color aliased
      // as 4x depth). Higher-MSAA surfaces have fewer pixels per tile, so
      // collapsing them to 1x merges distinct lower-MSAA pixels and destroys
      // odd-column / odd-row depth data. Skipping cleared tiles and
      // unrelated color-target reuse keeps main 2x scene targets demoted.
      bool aliases_lower_msaa = false;
      if (key.is_depth && !depth_always_writes &&
          !((draw_overwrite_slots_ >> slot) & 1u)) {
        const uint32_t start_tiles = key.base_tiles + starts[slot];
        const uint32_t end_tiles = std::min<uint32_t>(
            start_tiles + lengths[slot], xenos::kEdramTileCount);
        uint64_t last_checked_att = 0;
        for (uint32_t t = start_tiles; t < end_tiles; ++t) {
          if (tile_clear_[t].uniform) {
            continue;
          }
          const auto& st = canonical_authority_.tile(t);
          const uint64_t owner_att =
              st.location == MetalEdramAuthorityTracker::Location::kAttachment
                  ? st.authority_attachment
                  : (st.location ==
                             MetalEdramAuthorityTracker::Location::kCanonical
                         ? st.clean_attachment
                         : 0u);
          if (!owner_att || owner_att == last_checked_att) {
            continue;
          }
          last_checked_att = owner_att;
          if (const RenderTarget* owner = FindCanonicalAttachment(owner_att)) {
            if (owner->key().msaa_samples < key.msaa_samples &&
                (owner->key().is_depth ||
                 key.msaa_samples == xenos::MsaaSamples::k4X)) {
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
  if (!RenderTargetCache::Update(is_rasterization_done,
                                 normalized_depth_control,
                                 normalized_color_mask, vertex_shader,
                                 window_offset_tiles)) {
    return false;
  }
  const bool depth_always_writes =
      normalized_depth_control.z_enable &&
      normalized_depth_control.z_write_enable &&
      normalized_depth_control.zfunc == xenos::CompareFunction::kAlways;
  if (!EnsureCurrentRenderTargetHeights() ||
      !EnsureCurrentMsaaCompanions(depth_always_writes)) {
    return false;
  }
  static const bool s_rt_census = std::getenv("XE_METAL_RT_CENSUS") != nullptr;
  if (s_rt_census) {
    NoteRenderTargetCensus();
  }
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  {
    // Diagnostic census (XE_METAL_MSAA_STENCIL_CENSUS=1): how often 2x/4x
    // depth targets are drawn with stencil on, packed and materialized.
    static const bool s_census =
        std::getenv("XE_METAL_MSAA_STENCIL_CENSUS") != nullptr;
    if (s_census) {
      ++msaa_stencil_census_[0];
      if (accumulated[0] &&
          accumulated[0]->key().msaa_samples != xenos::MsaaSamples::k1X) {
        ++msaa_stencil_census_[1];
        msaa_census_last_draw_[accumulated[0]->key().key] =
            msaa_stencil_census_[0];
        if (normalized_depth_control.stencil_enable) {
          ++msaa_stencil_census_[2];
        }
      }
      if ((msaa_stencil_census_[0] & 0x3FFFFu) == 0) {
        XELOGI("MetalMsaaStencilCensus: updates {}, on 2x/4x depth {}, with "
               "stencil {}; 2x/4x depth packs {} (no draw to the target since "
               "a pack covering the range {}, since any pack {}), "
               "materializes {}",
               msaa_stencil_census_[0], msaa_stencil_census_[1],
               msaa_stencil_census_[2], msaa_stencil_census_[3],
               msaa_stencil_census_[5], msaa_stencil_census_[6],
               msaa_stencil_census_[4]);
      }
    }
  }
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
  return true;
}

void MetalRenderTargetCache::NoteRenderTargetCensus() {
  uint64_t now_ms = uint64_t(
      std::chrono::duration_cast<std::chrono::milliseconds>(
          std::chrono::steady_clock::now().time_since_epoch())
          .count());
  RenderTarget* const* used = last_update_used_render_targets();
  const uint32_t* lengths = last_update_used_render_target_lengths_tiles();
  const uint32_t* starts = last_update_used_render_target_starts_tiles();
  for (uint32_t slot = 0; slot <= xenos::kMaxColorRenderTargets; ++slot) {
    if (!used[slot] || !lengths[slot]) {
      continue;
    }
    RenderTargetCensusEntry& entry = rt_census_[used[slot]->key().key];
    entry.last_used_ms = now_ms;
    entry.max_end_tiles =
        std::max(entry.max_end_tiles, starts[slot] + lengths[slot]);
  }
  if (!rt_census_last_report_ms_) {
    rt_census_last_report_ms_ = now_ms;
  } else if (now_ms - rt_census_last_report_ms_ >= 10000) {
    rt_census_last_report_ms_ = now_ms;
    ReportRenderTargetCensus(now_ms);
  }
}

void MetalRenderTargetCache::ReportRenderTargetCensus(uint64_t now_ms) {
  struct Row {
    RenderTargetKey key;
    uint64_t bytes;
    uint64_t used_bytes;
    uint32_t owned_tiles;
    uint32_t width, height, used_height, owned_height, samples;
    // Seconds since a draw used it; UINT32_MAX if none has (transfers only).
    uint32_t idle_s;
  };
  std::vector<Row> rows;
  // Totals in bytes: all, without EDRAM ownership, not drawn to for 10 s and
  // 60 s, never drawn to, and what the rows draws have reached would take.
  uint64_t total = 0, unowned = 0, idle_10 = 0, idle_60 = 0, never = 0,
           reached = 0;
  // Targets whose texture is shorter than the rows of a range they were used
  // with or own: none, if growth keeps its invariant.
  uint32_t short_targets = 0;
  ForEachRenderTargetWithOwnedTiles(
      [&](RenderTarget* render_target, uint32_t owned_tiles,
          uint32_t owned_end_tiles) {
        auto* rt = static_cast<MetalRenderTarget*>(render_target);
        id<MTLTexture> texture = (__bridge id<MTLTexture>)rt->texture();
        id<MTLTexture> msaa = (__bridge id<MTLTexture>)rt->msaa_texture();
        RenderTargetKey key = rt->key();
        Row row = {};
        row.key = key;
        row.bytes = uint64_t(texture.allocatedSize) +
                    (msaa ? uint64_t(msaa.allocatedSize) : 0);
        row.owned_tiles = owned_tiles;
        row.width = uint32_t(texture.width);
        row.height = uint32_t(texture.height);
        row.samples = msaa ? rt->sample_count() : 1;
        row.idle_s = UINT32_MAX;
        const uint32_t full_height = GetFullRenderTargetTextureHeight(key);
        const uint32_t y_shift =
            uint32_t(key.msaa_samples >= xenos::MsaaSamples::k2X);
        row.owned_height = ComputeCanonicalRangeTextureHeight(
            key.base_tiles, key.GetPitchTiles(), y_shift,
            key.base_tiles + owned_end_tiles, full_height,
            draw_resolution_scale_y());
        auto found = rt_census_.find(key.key);
        if (found != rt_census_.end()) {
          row.idle_s = uint32_t((now_ms - found->second.last_used_ms) / 1000);
          row.used_height = ComputeCanonicalRangeTextureHeight(
              key.base_tiles, key.GetPitchTiles(), y_shift,
              key.base_tiles + found->second.max_end_tiles, full_height,
              draw_resolution_scale_y());
        }
        if (std::max(row.used_height, row.owned_height) > row.height) {
          ++short_targets;
        }
        row.used_bytes = row.height ? row.bytes *
                                          std::min(row.used_height, row.height) /
                                          row.height
                                    : 0;
        total += row.bytes;
        reached += row.used_bytes;
        if (!owned_tiles) {
          unowned += row.bytes;
        }
        if (row.idle_s == UINT32_MAX) {
          never += row.bytes;
        } else {
          if (row.idle_s >= 10) {
            idle_10 += row.bytes;
          }
          if (row.idle_s >= 60) {
            idle_60 += row.bytes;
          }
        }
        rows.push_back(row);
      });
  std::sort(rows.begin(), rows.end(),
            [](const Row& a, const Row& b) { return a.bytes > b.bytes; });
  constexpr double kMb = 1.0 / (1024.0 * 1024.0);
  XELOGI("MetalRtCensus {} targets {:.1f} MB | owning no EDRAM {:.1f} | not "
         "drawn to for 10 s {:.1f}, 60 s {:.1f}, ever {:.1f} | rows draws "
         "reached {:.1f} | {} shorter than their rows, {} grown",
         rows.size(), total * kMb, unowned * kMb, idle_10 * kMb, idle_60 * kMb,
         never * kMb, reached * kMb, short_targets,
         render_target_growth_count_);
  for (size_t i = 0; i < rows.size() && i < 48; ++i) {
    const Row& row = rows[i];
    XELOGI("MetalRtCensus #{} {:.1f} MB {}x{} x{} reached {} rows owns {}t "
           "to row {} idle {} | {}",
           i, row.bytes * kMb, row.width, row.height, row.samples,
           row.used_height, row.owned_tiles, row.owned_height,
           row.idle_s == UINT32_MAX ? std::string("never drawn")
                                    : fmt::format("{} s", row.idle_s),
           row.key.GetDebugName());
  }
}

bool MetalRenderTargetCache::IsWindowOffsetInEdramSupported() const {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_WINDOW_OFFSET_IN_EDRAM");
    return v && v[0] == '1' && !v[1];
  }();
  return s_enabled;
}

bool MetalRenderTargetCache::AreScissorRangeStartsSupported() const {
  static const bool s_enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_SCISSOR_RANGE_START"), true);
  return s_enabled;
}

bool MetalRenderTargetCache::AreAliasedDepthWritesSupported() const {
  static const bool s_enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_ALIASED_DEPTH_WRITES"), true);
  return s_enabled;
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
    NSString* src = @R"METAL(
      #include <metal_stdlib>
      using namespace metal;
      struct MergeParams {
        uint base_tiles; uint pitch_tiles; uint start_tiles; uint end_tiles;
        uint tile_width; uint tile_height; uint is_float24; uint pad;
      };
      struct VOut { float4 pos [[position]]; };
      vertex VOut xe_alias_merge_vs(uint vid [[vertex_id]]) {
        VOut o;
        float2 t = float2(float((vid << 1) & 2), float(vid & 2));
        o.pos = float4(t * 2.0 - 1.0, 0.0, 1.0);
        return o;
      }
      // float32 -> guest 20e4 float24 (truncating), as the d2c transfer.
      static uint xe_f32_to_f20e4(float f) {
        if (!(f > 0.0)) return 0u;
        uint u = as_type<uint>(f);
        if (u >= 0x40000000u) return 0xFFFFFFu;
        if (u < 0x38800000u) {
          uint shift = min(113u - (u >> 23), 24u);
          u = (0x800000u | (u & 0x7FFFFFu)) >> shift;
        } else {
          u -= 0x38000000u;
        }
        return (u >> 3) & 0xFFFFFFu;
      }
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
        float d = src.read(uint2(sx, dp.y));
        uint d24 = p.is_float24 != 0u ? xe_f32_to_f20e4(d * 2.0f)
                                      : uint(rint(saturate(d) * 16777215.0));
        return float4(0.0, float(d24 & 0xFFu), float((d24 >> 8) & 0xFFu),
                      float((d24 >> 16) & 0xFFu)) / 255.0;
      }
    )METAL";
    NSError* err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil
                                                error:&err];
    if (!lib) {
      XELOGE("MetalRenderTargetCache: aliased depth merge library failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    MTLRenderPipelineDescriptor* d = [[MTLRenderPipelineDescriptor alloc] init];
    d.vertexFunction = [lib newFunctionWithName:@"xe_alias_merge_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"xe_alias_merge_fs"];
    d.colorAttachments[0].pixelFormat = (MTLPixelFormat)kColorFormat;
    d.colorAttachments[0].writeMask = MTLColorWriteMaskGreen |
                                      MTLColorWriteMaskBlue |
                                      MTLColorWriteMaskAlpha;
    id<MTLRenderPipelineState> ps =
        [device newRenderPipelineStateWithDescriptor:d error:&err];
    if (!ps) {
      XELOGE("MetalRenderTargetCache: aliased depth merge pipeline failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    aliased_depth_merge_pipeline_ = (__bridge_retained void*)ps;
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
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = (__bridge id<MTLTexture>)color->texture();
  pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc =
      [cb renderCommandEncoderWithDescriptor:pass];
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
  // Diagnostic (XE_METAL_CANONICAL_SYNC_LOG=1): every pack into and
  // materialize out of canonical EDRAM, to find who reads tiles that a direct
  // colour resolve left stale (interleave with --replay_draw_log).
  static const bool s_sync_log =
      std::getenv("XE_METAL_CANONICAL_SYNC_LOG") != nullptr;
  if (s_sync_log) {
    XELOGW("MetalCanonicalSync {} req={} depth={} fmt={} msaa={} base={} "
           "pitch={} tiles=[{},{})",
           materialize ? "materialize" : "pack", uint32_t(sync_requester_),
           key.is_depth, key.resource_format, uint32_t(key.msaa_samples),
           key.base_tiles, key.GetPitchTiles(), operation.start_tiles,
           operation.end_tiles);
  }
  if (!materialize) {
    // Expand any hardware-VRS physical content to linear screen space before
    // canonical EDRAM pack reads texels at linear coordinates.
    if (static_cast<MetalRenderTarget*>(render_target)->active_vrs_map()) {
      ExpandVrsRenderTarget(command_buffer, render_target);
    }
    // A pack rewrites canonical: no longer an untouched clear.
    SetTileClear(operation.start_tiles, operation.end_tiles, false, 0, 0);
  } else {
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
                 ? EncodeCanonicalDepthMaterialize(
                       command_buffer, render_target, operation.start_tiles,
                       operation.end_tiles)
                 : EncodeCanonicalDepthPack(command_buffer, render_target,
                                            operation.start_tiles,
                                            operation.end_tiles);
    }
    return materialize
               ? EncodeCanonicalDepthMsaaMaterialize(
                     command_buffer, render_target, operation.start_tiles,
                     operation.end_tiles)
               : EncodeCanonicalDepthMsaaPack(command_buffer, render_target,
                                              operation.start_tiles,
                                              operation.end_tiles);
  }
  if (!use_host_msaa) {
    return materialize
               ? EncodeCanonicalColorMaterialize(
                     command_buffer, render_target, operation.start_tiles,
                     operation.end_tiles)
               : EncodeCanonicalColorPack(command_buffer, render_target,
                                          operation.start_tiles,
                                          operation.end_tiles);
  }
  return materialize
             ? EncodeCanonicalColorMsaaMaterialize(
                   command_buffer, render_target, operation.start_tiles,
                   operation.end_tiles)
             : EncodeCanonicalColorMsaaPack(command_buffer, render_target,
                                            operation.start_tiles,
                                            operation.end_tiles);
}

bool MetalRenderTargetCache::PrepareCurrentRasterViews() {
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
  static const bool s_memo_expand = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RASTER_SYNC_MEMO_EXPAND"), true);
  const uint64_t pre_sync_version = canonical_authority_.version();
  struct SyncedSlotSpan {
    uint32_t slot;
    uint32_t start_tiles;
    uint32_t end_tiles;
  } synced_spans[1 + xenos::kMaxColorRenderTargets];
  uint32_t synced_span_count = 0;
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
    const uint32_t start_tiles = aliased_depth_slot
                                     ? aliased_depth_sync_.start_tiles
                                     : rt_base_tiles + starts[slot];
    const uint32_t end_tiles = aliased_depth_slot
                                   ? aliased_depth_sync_.end_tiles
                                   : start_tiles + lengths[slot];
    const uint64_t attachment = GetCanonicalAttachmentId(render_target);
    static const bool s_sync_skip =
        MetalSwitchEnabled(cvars::metal_raster_sync_skip,
                           std::getenv("XE_METAL_RASTER_SYNC_SKIP"));
    RasterSyncMemo& memo = raster_sync_memo_[slot];
    const bool has_pending_load =
        pending_clear_load_[slot].valid || pending_in_pass_mat_[slot].valid;
    const bool memo_range_ok =
        (s_memo_expand && !has_pending_load)
            ? (start_tiles >= memo.start_tiles && end_tiles <= memo.end_tiles)
            : (memo.start_tiles == start_tiles && memo.end_tiles == end_tiles);
    if (s_sync_skip && memo.valid && memo.attachment == attachment &&
        memo_range_ok && memo.version == canonical_authority_.version()) {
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
    auto operations = canonical_authority_.SynchronizeAttachment(
        attachment, start_tiles, end_tiles, ++canonical_authority_order_);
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
    // XE_METAL_CLEAR_LOAD_LOG=1: why a materialize did not become a clear.
    static const bool s_clear_load_log =
        std::getenv("XE_METAL_CLEAR_LOAD_LOG") != nullptr;
    auto clear_load_decline = [&](const char* why, uint32_t a, uint32_t b) {
      static uint32_t s_logs = 0;
      if (s_clear_load_log && s_logs++ < 64) {
        XELOGW(
            "MetalClearLoad decline slot={} fmt={} depth={} tiles=[{},{}) "
            "ops={} first_mat={} why={} ({}, {})",
            slot, uint32_t(render_target->key().resource_format),
            render_target->key().is_depth ? 1 : 0, start_tiles, end_tiles,
            operations.size(), materialize_first, why, a, b);
      }
    };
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
    // arbitrary).
    bool overwrite = false;
    if (((draw_overwrite_slots_ >> slot) & 1) &&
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
        overwrite = draw_overwrite_rect_[0] <= 0.0f &&
                    draw_overwrite_rect_[2] >= float(rt_width) &&
                    draw_overwrite_rect_[1] <= y0 &&
                    draw_overwrite_rect_[3] >= y1;
        static const bool s_ow_log =
            std::getenv("XE_METAL_OVERWRITE_LOG") != nullptr;
        static uint32_t s_ow_logs[1 + xenos::kMaxColorRenderTargets] = {};
        if (s_ow_log && s_ow_logs[slot] < 100) {
          ++s_ow_logs[slot];
          XELOGW("MetalOverwrite slot={} {} rect=[{},{})x[{},{}) region "
                 "w={} rows=[{},{}) msaa={} ops={} first_mat={}",
                 slot, overwrite ? "COVERED" : "short", draw_overwrite_rect_[0],
                 draw_overwrite_rect_[2], draw_overwrite_rect_[1],
                 draw_overwrite_rect_[3], rt_width, y0, y1,
                 uint32_t(rt_key.msaa_samples), operations.size(),
                 materialize_first);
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
    if (covered && overwrite && safe_clear_load_texture) {
      static const bool s_overwrite_skip_pack = ParseMetalEnvironmentFlag(
          std::getenv("XE_METAL_OVERWRITE_SKIP_PACK"), true);
      bool can_defer_packs = s_overwrite_skip_pack && materialize_first > 0;
      for (size_t i = 0; i < materialize_first && can_defer_packs; ++i) {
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
        defer_value = PendingClearLoad{};
        defer_clear = true;
        defer_is_overwrite = true;
        defer_op_begin = 0;
        ++pack_census_.overwrite_skips;
        pack_census_.overwrite_skip_tiles += end_tiles - start_tiles;
        pack_census_.overwrite_packs_skipped += materialize_first;
      } else {
        for (size_t i = 0; i < materialize_first; ++i) {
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
        defer_op_begin = materialize_first;
        ++pack_census_.overwrite_skips;
        pack_census_.overwrite_skip_tiles += end_tiles - start_tiles;
      }
    }
    // Priority 2: Untouched whole-tile resolve clear -> MTLLoadActionClear.
    // Only possible when materialize_first == 0 (any preceding pack rewrites
    // canonical tiles to non-clear content).
    if (!defer_clear && ClearLoadEnabled() && clear_load_slot_ok &&
        safe_clear_load_texture && covered && materialize_first == 0) {
      const TileClear& first = tile_clear_[start_tiles];
      bool uniform = first.uniform != 0;
      uint32_t first_bad = start_tiles;
      for (uint32_t t = start_tiles + 1; t < end_tiles && uniform; ++t) {
        const TileClear& tc = tile_clear_[t];
        uniform = tc.uniform && tc.lo == first.lo && tc.hi == first.hi;
        if (!uniform) {
          first_bad = t;
        }
      }
      if (uniform) {
        if (ComputeClearLoadValue(render_target->key(), first.lo, first.hi,
                                  &defer_value)) {
          defer_clear = true;
          defer_lo = first.lo;
          defer_hi = first.hi;
          defer_op_begin = 0;
        } else {
          clear_load_decline("value", first.lo, first.hi);
        }
      } else {
        clear_load_decline("uniform", first_bad, first.uniform);
      }
    } else if (!defer_clear && ClearLoadEnabled() &&
               materialize_first < operations.size() && !covered) {
      clear_load_decline("coverage", cursor,
                         uint32_t(operations.size() - materialize_first));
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
    // Priority 3 (Wave 2.1 + 1.3 multi-pack): Direct host-to-host cross-MSAA /
    // same-format transfer (XE_METAL_DIRECT_CROSS_MSAA=0 rolls back). Skips
    // pack, canonical_edram_, and host_depth_lane_ completely! Supports single
    // or multi-interval contiguous pack coverage of [mat_start, mat_end).
    if (DirectCrossMsaaEnabled() && !aliased_depth_slot && mat_single_range &&
        materialize_first >= 1) {
      bool packs_cover_mat = true;
      bool single_src = true;
      uint64_t first_src_att = operations[0].attachment;
      uint32_t pack_cursor = mat_start;
      for (size_t i = 0; i < materialize_first; ++i) {
        const auto& op = operations[i];
        if (op.kind != MetalEdramAuthorityTracker::SyncKind::kPackToCanonical ||
            op.start_tiles != pack_cursor || op.end_tiles <= op.start_tiles ||
            op.end_tiles > mat_end) {
          packs_cover_mat = false;
          break;
        }
        RenderTarget* cand = FindCanonicalAttachment(op.attachment);
        if (!DirectTransferCompatible(cand, render_target)) {
          packs_cover_mat = false;
          break;
        }
        if (op.attachment != first_src_att) {
          single_src = false;
        }
        pack_cursor = op.end_tiles;
      }
      packs_cover_mat = packs_cover_mat && pack_cursor == mat_end;
      if (packs_cover_mat && single_src) {
        RenderTarget* src_rt = FindCanonicalAttachment(first_src_att);
        auto* dst_mrt = static_cast<MetalRenderTarget*>(render_target);
        const bool dst_ms = dst_mrt->msaa_texture() != nullptr;
        id<MTLTexture> dst_tex =
            dst_ms ? (__bridge id<MTLTexture>)dst_mrt->msaa_texture()
                   : (__bridge id<MTLTexture>)dst_mrt->texture();
        // Feedback-hazard guard: never sample src_rt in-pass (Draw 0) if the
        // same render pass also binds src_rt as an attachment in another slot.
        RenderTarget* const* accumulated =
            last_update_accumulated_render_targets();
        bool src_bound_in_pass = false;
        for (uint32_t other = 0; other <= xenos::kMaxColorRenderTargets;
             ++other) {
          if (other != slot &&
              (used[other] == src_rt || accumulated[other] == src_rt)) {
            src_bound_in_pass = true;
            break;
          }
        }
        const bool can_inpass =
            InPassMaterializeEnabled() && !src_bound_in_pass &&
            dst_tex != nil &&
            (rt_key.is_depth
                 ? (slot == 0)
                 : (slot != 0 &&
                    !IsCanonicalColorRawViewFormat(rt_key.GetColorFormat())));
        if (can_inpass) {
          const NSUInteger work_h = GetCanonicalRangeTextureHeight(
              rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
              mat_start, mat_end, dst_tex.height,
              draw_resolution_scale_y());
          if (work_h) {
            const NSUInteger rstart = GetCanonicalRangeTextureRowStart(
                rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
                mat_start, work_h, dst_tex.height,
                draw_resolution_scale_y());
            const bool fcover =
                covered && safe_clear_load_texture &&
                CanonicalRangeCoversWorkArea(
                    rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
                    mat_start, mat_end, work_h, dst_tex.height,
                    draw_resolution_scale_y()) &&
                work_h == dst_tex.height && rstart == 0;
            PendingInPassMaterialize& pm = pending_in_pass_mat_[slot];
            pm.valid = true;
            pm.is_direct = true;
            pm.is_depth = rt_key.is_depth != 0;
            pm.full_cover = fcover;
            pm.dst_attachment = attachment;
            pm.src_attachment = first_src_att;
            pm.start_tiles = mat_start;
            pm.end_tiles = mat_end;
            pm.row_start = uint32_t(rstart);
            pm.work_height = uint32_t(work_h);
            pm.tex_width = uint32_t(dst_tex.width);
            pm.tex_height = uint32_t(dst_tex.height);
            pm.hl_mode = 0;
            pm.fallback_operations = std::move(operations);
            memo = {attachment, start_tiles, end_tiles,
                    canonical_authority_.version(), true};
            synced_spans[synced_span_count++] = {slot, start_tiles, end_tiles};
            continue;
          }
        }
        // Out-of-pass direct host-to-host transfer (raw-view color or
        // XE_METAL_IN_PASS_MATERIALIZE=0).
        if (!command_buffer) {
          command_buffer = (__bridge id<MTLCommandBuffer>)
              command_processor_.PrepareTransferCommandBuffer(
                  uint32_t(MetalTransferSite::kRasterViews));
        }
        if (command_buffer &&
            EncodeDirectHostTransfer((__bridge const void*)command_buffer,
                                     src_rt, render_target, mat_start,
                                     mat_end)) {
          canonical_authority_.MarkAttachment(attachment, mat_start,
                                              mat_end,
                                              ++canonical_authority_order_);
          SetTileClear(mat_start, mat_end, false, 0, 0);
          ++pack_census_.direct_transfers_outpass;
          memo = {attachment, start_tiles, end_tiles,
                  canonical_authority_.version(), true};
          synced_spans[synced_span_count++] = {slot, start_tiles, end_tiles};
          continue;
        }
      } else if (packs_cover_mat && !single_src) {
        if (!command_buffer) {
          command_buffer = (__bridge id<MTLCommandBuffer>)
              command_processor_.PrepareTransferCommandBuffer(
                  uint32_t(MetalTransferSite::kRasterViews));
        }
        bool all_ok = command_buffer != nil;
        for (size_t i = 0; i < materialize_first && all_ok; ++i) {
          const auto& op = operations[i];
          RenderTarget* src_rt = FindCanonicalAttachment(op.attachment);
          all_ok = EncodeDirectHostTransfer(
              (__bridge const void*)command_buffer, src_rt, render_target,
              op.start_tiles, op.end_tiles);
        }
        if (all_ok) {
          canonical_authority_.MarkAttachment(attachment, mat_start,
                                              mat_end,
                                              ++canonical_authority_order_);
          SetTileClear(mat_start, mat_end, false, 0, 0);
          pack_census_.direct_transfers_outpass += materialize_first;
          memo = {attachment, start_tiles, end_tiles,
                  canonical_authority_.version(), true};
          synced_spans[synced_span_count++] = {slot, start_tiles, end_tiles};
          continue;
        }
      }
    }
    // Priority 4 (Wave 2.2): In-pass canonical fragment materialize
    // (XE_METAL_IN_PASS_MATERIALIZE=0 rolls back). Packs (if any) encode first,
    // then the materialize itself runs as Draw 0 inside the game's render pass.
    // Supports both full-span (`covered`) and single-interval partial sub-ranges
    // (as well as 1x ShaderWrite non-raw-view color targets).
    if (InPassMaterializeEnabled() && !aliased_depth_slot && mat_single_range) {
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
          const bool stencil_export =
              MetalSwitchEnabled(cvars::metal_stencil_export,
                                 std::getenv("XE_METAL_STENCIL_EXPORT")) &&
              sp && sp->mat_depth_sten_range != nullptr;
          if (stencil_export) {
            two_source_for_inpass = MetalSelectTwoSourceIntersections(
                two_source_records_, rt_key.key, mat_start, mat_end);
            if (HostLaneMode(/*materialize=*/true) == 0u) {
              two_source_for_inpass.clear();
            }
            if (two_source_for_inpass.empty()) {
              canon_inpass_ok = true;
              canon_hl_mode = 0;
            } else if (two_source_for_inpass.size() == 1 &&
                       two_source_for_inpass[0].start_tiles <= mat_start &&
                       two_source_for_inpass[0].end_tiles >= mat_end &&
                       !canonical_restore_self_check_enabled_) {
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
          const NSUInteger rstart = GetCanonicalRangeTextureRowStart(
              rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
              mat_start, work_h, dst_tex.height, draw_resolution_scale_y());
          const bool fcover =
              covered && safe_clear_load_texture &&
              CanonicalRangeCoversWorkArea(
                  rt_base_tiles, rt_pitch, uint32_t(rt_key.msaa_samples),
                  mat_start, mat_end, work_h, dst_tex.height,
                  draw_resolution_scale_y()) &&
              work_h == dst_tex.height && rstart == 0;
          PendingInPassMaterialize& pm = pending_in_pass_mat_[slot];
          pm.valid = true;
          pm.is_direct = false;
          pm.is_depth = rt_key.is_depth != 0;
          pm.full_cover = fcover;
          pm.dst_attachment = attachment;
          pm.src_attachment = 0;
          pm.start_tiles = mat_start;
          pm.end_tiles = mat_end;
          pm.row_start = uint32_t(rstart);
          pm.work_height = uint32_t(work_h);
          pm.tex_width = uint32_t(dst_tex.width);
          pm.tex_height = uint32_t(dst_tex.height);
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
    for (const auto& operation : operations) {
      if (MetalCommandProcessor::PassCensusEnabled() &&
          operation.kind == MetalEdramAuthorityTracker::SyncKind::
                                kMaterializeFromCanonical &&
          operation.attachment == attachment) {
        NoteMaterializeFate(slot, attachment, operation.start_tiles,
                            operation.end_tiles);
      }
      // Attribution probe (frame output is wrong):
      // XE_METAL_PROBE_SKIP_MATERIALIZE=1 drops raster-view materializes to
      // size their GPU cost (GTA IV M4 mini 55.5 -> 60 fps cap, 2026-10-29).
      static const bool s_skip_materialize =
          std::getenv("XE_METAL_PROBE_SKIP_MATERIALIZE") != nullptr;
      if (s_skip_materialize &&
          operation.kind == MetalEdramAuthorityTracker::SyncKind::
                                kMaterializeFromCanonical) {
        continue;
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
  // Refresh memo versions across pairwise-disjoint synced slots so Draw 2 of
  // a multi-slot pass hits every slot's memo in O(1) instead of rescanning
  // canonical_authority_.tiles_ because a sibling slot bumped version_.
  if (s_memo_expand && synced_span_count > 1 &&
      canonical_authority_.version() != pre_sync_version) {
    bool disjoint = true;
    for (uint32_t i = 0; i < synced_span_count && disjoint; ++i) {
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
  static const bool s_partial_coalesce = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RESOLVE_PARTIAL_COALESCE"), true);
  if (s_coalesce && s_partial_coalesce && rows >= 4u &&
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
    bool half_tile_x_hpo_fill) {
  if (!sample_edram_raster_enabled_) {
    return;
  }
  RenderTarget* const* used = last_update_used_render_targets();
  const uint32_t* lengths = last_update_used_render_target_lengths_tiles();
  const uint32_t* starts = last_update_used_render_target_starts_tiles();
  const bool census = MetalCommandProcessor::PassCensusEnabled();
  static const bool s_memo_expand = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RASTER_SYNC_MEMO_EXPAND"), true);
  const uint64_t pre_mark_version = canonical_authority_.version();
  struct WrittenSlotSpan {
    uint32_t slot;
    uint64_t attachment;
    uint32_t start_tiles;
    uint32_t end_tiles;
  } written_spans[1 + xenos::kMaxColorRenderTargets];
  uint32_t written_span_count = 0;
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
    // Tile rows covered by the draw's host scissor rows (whole rows). The
    // raster views are real MSAA textures at PIXEL size (the scissor is in
    // host pixels), and an EDRAM tile is 80x16 samples: 16 pixel rows at 1x,
    // 8 at 2x and 4x (the same convention as RenderTargetKey::GetWidth for
    // the tile width), times the draw resolution scale. An unknown extent
    // (host_y1 == UINT32_MAX) covers everything.
    const uint32_t pitch = render_target->key().GetPitchTiles();
    const uint32_t rows_per_tile =
        (xenos::kEdramTileHeightSamples >>
         uint32_t(render_target->key().msaa_samples >=
                  xenos::MsaaSamples::k2X)) *
        draw_resolution_scale_y();
    uint32_t d0 = rt_base_tiles + (host_y0 / rows_per_tile) * pitch;
    uint32_t d1 = host_y1 == UINT32_MAX
                      ? end_tiles
                      : rt_base_tiles + ((host_y1 + rows_per_tile - 1) /
                                         rows_per_tile) * pitch;
    d0 = std::max(d0, start_tiles);
    d1 = std::min(std::min(d1, end_tiles), uint32_t(xenos::kEdramTileCount));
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
    if (draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1) {
      static_cast<MetalRenderTarget*>(render_target)
          ->UpdateHalfPixelOffsetFillAxes(
              host_x0 == 0, host_y0 == 0, half_pixel_offset_fill_draw,
              half_pixel_offset_clears_origin,
              slot > 0 && half_tile_x_hpo_fill);
    }
    static const bool s_mark_skip =
        MetalSwitchEnabled(cvars::metal_raster_mark_skip,
                           std::getenv("XE_METAL_RASTER_MARK_SKIP"));
    RasterSyncMemo& memo = raster_mark_memo_[slot];
    ++pack_census_.mark_slots;
    if (s_mark_skip && memo.valid && memo.attachment == attachment &&
        memo.start_tiles == mark_start && memo.end_tiles == mark_end &&
        memo.version == canonical_authority_.version()) {
      ++pack_census_.mark_memo_hits;
      continue;
    }
    pack_census_.mark_tiles += mark_end - mark_start;
    canonical_authority_.MarkAttachment(attachment, mark_start, mark_end,
                                        ++canonical_authority_order_);
    SetTileClear(mark_start, mark_end, false, 0, 0);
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
        dirty[t] = 1;
      }
      for (uint32_t t = mark_start; t < mark_end && t < xenos::kEdramTileCount;
           ++t) {
        census_clear_tiles_[t] = 0;
      }
    }
    memo = {attachment, mark_start, mark_end, canonical_authority_.version(),
            true};
    written_spans[written_span_count++] = {slot, attachment, mark_start,
                                           mark_end};
  }
  // When MarkAttachment transitioned tiles from kCanonical(clean=A) to
  // kAttachment(auth=A) on pairwise-disjoint slots, neither slot invalidated
  // the other's raster sync memo (or its own). Advance matching memo versions
  // so the next draw hits O(1) memo skip instead of rescanning tiles_.
  if (s_memo_expand && written_span_count > 0 &&
      canonical_authority_.version() != pre_mark_version) {
    bool disjoint = true;
    for (uint32_t i = 0; i < written_span_count && disjoint; ++i) {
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
    const uint32_t rows_per_tile =
        (xenos::kEdramTileHeightSamples >>
         uint32_t(render_target->key().msaa_samples >=
                  xenos::MsaaSamples::k2X)) *
        draw_resolution_scale_y();
    uint32_t d0 = rt_base_tiles + (host_y0 / rows_per_tile) * pitch;
    uint32_t d1 = host_y1 == UINT32_MAX
                      ? end_tiles
                      : rt_base_tiles + ((host_y1 + rows_per_tile - 1) /
                                         rows_per_tile) * pitch;
    // A partly covered first or last tile row counts as read.
    const uint32_t partial_first =
        host_y0 % rows_per_tile ? start_tiles + (host_y0 / rows_per_tile) * pitch
                                : UINT32_MAX;
    const uint32_t partial_last =
        host_y1 != UINT32_MAX && host_y1 % rows_per_tile
            ? start_tiles + (host_y1 / rows_per_tile) * pitch
            : UINT32_MAX;
    d0 = std::max(d0, start_tiles);
    d1 = std::min(std::min(d1, end_tiles), uint32_t(xenos::kEdramTileCount));
    for (uint32_t t = d0; t < d1; ++t) {
      if (!fate.pending[t]) {
        continue;
      }
      fate.pending[t] = 0;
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
  // MetalEncodeStream::Drain() (XE_METAL_LAZY_XFER_CB=0 rolls back).
  static const bool s_lazy_xfer_cb = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_LAZY_XFER_CB"), true);
  id<MTLCommandBuffer> cb = nil;
  if (!s_lazy_xfer_cb) {
    cb = (__bridge id<MTLCommandBuffer>)
        command_processor_.PrepareTransferCommandBuffer(
            uint32_t(MetalTransferSite::kOwnershipTransfer));
    if (!cb) {
      return;
    }
  }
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
        if (canonical_depth_enabled_ && src_key.is_depth && dest_key.is_depth &&
            canonical_edram_) {
          // Option 1: route the depth ownership flip through the durable
          // canonical EDRAM authority (pack source -> canonical, materialize
          // dest <- canonical) instead of the lossy legacy spatial resample.
          CanonicalDepthTransfer((__bridge const void*)cb, source, dest,
                                 transfer);
        } else {
          PerformCrossMsaaTransfer((__bridge const void*)cb, source, dest,
                                   transfer);
        }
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
        // Depth reinterpreted as raw-bits color (a color pass reuses tiles a
        // depth RT last owned). DEFAULT: SKIP — the color key keeps its own
        // previous content ("key-local EDRAM persistence"). Both consumer
        // patterns want that: JC2's tonemap draws BLEND AGAINST DESTINATION
        // over these tiles (writing zeros here rendered the casino's dark
        // rectangles; real depth bits render as garbage the multiply
        // amplifies), and the composite's depth-owned resolve spans read
        // whatever the chain last produced, exactly like the mainline truth
        // leg. XE_METAL_D2C_REAL=1 encodes the real depth bits instead
        // (hardware-accurate raw reinterpret, for titles that genuinely
        // read them).
        static const bool s_d2c_real = std::getenv("XE_METAL_D2C_REAL");
        // Same-frame ping-pong rule, now through the key-identity classifier
        // (Sonic's DoF pass writes a packed motion-vector/CoC map as 4x
        // depth bits over the blur buffer's tiles and the composite decodes
        // the raw bits — skipping left stale scene pixels decoded as gather
        // vectors: the melted mip / white screen). Verdicts SPLIT: only the
        // proven intersections transport real bits; the remainder keeps
        // key-local persistence. XE_METAL_D2C_REAL=1 forces the whole range
        // real (unchanged legacy A/B override).
        std::vector<MetalD2cSegment> segments;
        if (s_d2c_real) {
          segments.push_back({transfer.start_tiles, transfer.end_tiles,
                              MetalD2cVerdict::kRealTransfer, "forced"});
        } else {
          segments = d2c_lineage_.Classify(
              src_key.key, dest_key.key, transfer.start_tiles,
              transfer.end_tiles, command_processor_.swap_count(),
              /*allow_cross_frame=*/false);
          // Review-mandated measurement BEFORE any cross-frame enablement.
          uint32_t cross_frame_tiles =
              d2c_lineage_.CountCrossFrameCandidateTiles(
                  src_key.key, dest_key.key, transfer.start_tiles,
                  transfer.end_tiles, command_processor_.swap_count());
          if (cross_frame_tiles) {
            static uint32_t s_cf_logs = 0;
            if (s_cf_logs++ < 32) {
              XELOGI("MetalD2C cross-frame candidate: {} tiles {} -> {} "
                     "(measured, not acted on)",
                     cross_frame_tiles, src_key.GetDebugName(),
                     dest_key.GetDebugName());
            }
          }
        }
        for (const MetalD2cSegment& segment : segments) {
          if (segment.verdict != MetalD2cVerdict::kRealTransfer) {
            continue;
          }
          if (blit) {
            [blit endEncoding];
            blit = nil;
          }
          static uint32_t s_pp_logs = 0;
          if (s_pp_logs++ < 16) {
            XELOGW("MetalXferD2C @draw {}: {} {} -> {} tiles [{},{}) — real "
                   "bit transport",
                   command_processor_.trace_draw_index(), segment.reason,
                   src_key.GetDebugName(), dest_key.GetDebugName(),
                   segment.start_tiles, segment.end_tiles);
          }
          Transfer segment_transfer = transfer;
          segment_transfer.start_tiles = segment.start_tiles;
          segment_transfer.end_tiles = segment.end_tiles;
          PerformDepthToColorTransfer((__bridge const void*)cb, source, dest,
                                      segment_transfer, !s_d2c_real);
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
  if (canonical_full_sync_enabled_) {
    ++canonical_full_sync_count_;
    if (canonical_full_sync_count_ <= 64 ||
        (canonical_full_sync_count_ & 255u) == 0) {
      XELOGW(
          "MetalCanonicalFullSync #{} @draw {}: ownership-transfer batch "
          "commit+wait",
          canonical_full_sync_count_, command_processor_.trace_draw_index());
    }
    command_processor_.EndFrameEncoderAndWait(
        metal::SeamBoundaryReason::kDebugProbe);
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
// intersections into a shared buffer, and analyze on the command buffer's
// completion handler with the PRODUCTION CPU oracle — counting host-wins,
// guest-wins, and PRECISION RESTORES (host won AND its float differs from the
// guest-decoded float). Zero EDRAM-word movement is only a regression result;
// these counts are the positive evidence promotion needs.
static void EncodeTwoSourceLaneDiagnostic(
    id<MTLCommandBuffer> command, id<MTLBuffer> canonical, id<MTLBuffer> lane,
    const std::vector<MetalTwoSourceRecord>& records, bool rne,
    uint32_t tile_bytes) {
  // 1280 words per tile at 1x, times the draw resolution scale.
  const uint32_t kTileBytes = tile_bytes;
  uint32_t total_bytes = 0;
  for (const MetalTwoSourceRecord& record : records) {
    total_bytes += (record.end_tiles - record.start_tiles) * kTileBytes;
  }
  if (!total_bytes) {
    return;
  }
  id<MTLBuffer> readback =
      [command.device newBufferWithLength:size_t(total_bytes) * 2
                                  options:MTLResourceStorageModeShared];
  if (!readback) {
    return;
  }
  id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
  blit.label = @"rtcache:host-lane-diagnostic";
  uint32_t cursor = 0;
  for (const MetalTwoSourceRecord& record : records) {
    uint32_t bytes = (record.end_tiles - record.start_tiles) * kTileBytes;
    [blit copyFromBuffer:canonical
             sourceOffset:size_t(record.start_tiles) * kTileBytes
                 toBuffer:readback
        destinationOffset:cursor
                     size:bytes];
    [blit copyFromBuffer:lane
             sourceOffset:size_t(record.start_tiles) * kTileBytes
                 toBuffer:readback
        destinationOffset:size_t(total_bytes) + cursor
                     size:bytes];
    cursor += bytes;
  }
  [blit endEncoding];
  std::vector<MetalTwoSourceRecord> records_copy = records;
  [command addCompletedHandler:^(id<MTLCommandBuffer> completed) {
    if (completed.status != MTLCommandBufferStatusCompleted) {
      return;
    }
    const uint32_t* words = static_cast<const uint32_t*>(readback.contents);
    const float* lane_values = reinterpret_cast<const float*>(
        static_cast<const uint8_t*>(readback.contents) + total_bytes);
    uint32_t offset_words = 0;
    for (const MetalTwoSourceRecord& record : records_copy) {
      uint32_t count = (record.end_tiles - record.start_tiles) *
                       (kTileBytes / uint32_t(sizeof(uint32_t)));
      uint64_t host_wins = 0, guest_wins = 0, precision_restores = 0;
      for (uint32_t i = 0; i < count; ++i) {
        uint32_t word = words[offset_words + i];
        float host = lane_values[offset_words + i];
        float reconciled = MetalHostDepthReconcile(word, host, rne);
        uint32_t reconciled_bits, host_bits;
        std::memcpy(&reconciled_bits, &reconciled, 4);
        std::memcpy(&host_bits, &host, 4);
        if (reconciled_bits == host_bits) {
          ++host_wins;
          float guest_decoded =
              xenos::Float20e4To32(word >> 8) * 0.5f;
          uint32_t guest_bits;
          std::memcpy(&guest_bits, &guest_decoded, 4);
          if (guest_bits != host_bits) {
            ++precision_restores;
          }
        } else {
          ++guest_wins;
        }
      }
      offset_words += count;
      XELOGI(
          "MetalHostDepthDiag tiles [{},{}): host-wins {} (precision "
          "restores {}), guest-wins {} of {}",
          record.start_tiles, record.end_tiles, host_wins, precision_restores,
          guest_wins, count);
    }
  }];
}

void MetalRenderTargetCache::NoteLaneOwner(const void* owner,
                                           uint32_t start_tiles,
                                           uint32_t end_tiles) {
  if (lane_owner_.size() != xenos::kEdramTileCount) {
    lane_owner_.assign(xenos::kEdramTileCount, nullptr);
  }
  end_tiles = std::min(end_tiles, xenos::kEdramTileCount);
  for (uint32_t t = start_tiles; t < end_tiles; ++t) {
    lane_owner_[t] = owner;
  }
}

bool MetalRenderTargetCache::LaneOwnedBy(const void* owner,
                                         uint32_t start_tiles,
                                         uint32_t end_tiles) const {
  static const bool s_always =
      std::getenv("XE_METAL_LANE_REFRESH_ALWAYS") != nullptr;
  if (s_always || !owner || lane_owner_.size() != xenos::kEdramTileCount ||
      start_tiles >= end_tiles) {
    return false;
  }
  end_tiles = std::min(end_tiles, xenos::kEdramTileCount);
  for (uint32_t t = start_tiles; t < end_tiles; ++t) {
    if (lane_owner_[t] != owner) {
      return false;
    }
  }
  return true;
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
  EdramSurfaceParams params{key.base_tiles, key.GetPitchTiles(),
                            uint32_t(key.msaa_samples), 2u, 0u,
                            canonical_edram_size() /
                                uint32_t(sizeof(uint32_t))};
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } range{record.start_tiles, record.end_tiles};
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
  NSUInteger work_height = GetCanonicalRangeTextureHeight(
      key.base_tiles, key.GetPitchTiles(), uint32_t(key.msaa_samples),
      record.start_tiles, record.end_tiles, texture.height,
      draw_resolution_scale_y());
  if (!work_height) {
    [encoder endEncoding];
    return false;
  }
  const uint32_t row_start = uint32_t(GetCanonicalRangeTextureRowStart(
      key.base_tiles, key.GetPitchTiles(), uint32_t(key.msaa_samples),
      record.start_tiles, work_height, texture.height,
      draw_resolution_scale_y()));
  [encoder setBytes:&row_start length:sizeof(row_start) atIndex:7];
  [encoder dispatchThreads:MTLSizeMake(texture.width, work_height - row_start,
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
  // Stage B 3.4: DIRECT measurement of the two host-depth transfer classes.
  // Generic color_to_depth counts do not prove kColorAndHostDepthToDepth —
  // only a transfer carrying host_depth_source does. Class is named by the
  // guest-word SOURCE type (the host-depth side is a depth RT by
  // construction). One-shot per class unconditionally (engagement evidence
  // must not depend on a diagnostic env), every occurrence in the manifest.
  const char* two_source_class = nullptr;
  if (transfer.host_depth_source) {
    two_source_class = src_key.is_depth ? "depth_and_host_depth_to_depth"
                                        : "color_and_host_depth_to_depth";
    two_source_records_.push_back({dst_key.key, transfer.host_depth_source,
                                   transfer.start_tiles, transfer.end_tiles});
  } else if (transfer.source &&
             MetalDepthToDepthCarriesHostPrecision(
                 host_depth_d2d_enabled_ && host_depth_gate_enabled_ &&
                     !f24_ps_engaged_,
                 /*has_planner_host_source=*/false, src_key.is_depth != 0,
                 dst_key.is_depth != 0, src_key.GetDepthFormat(),
                 dst_key.GetDepthFormat())) {
    // The source depth attachment still holds the host-precision floats the
    // canonical words were packed from (see the constructor note). A lane
    // refresh from it before the destination materialize lets the pointwise
    // predicate restore that precision exactly where the words are its
    // rounded shadow — and nowhere else.
    two_source_class = "depth_to_depth_host_precision";
    two_source_records_.push_back({dst_key.key, transfer.source,
                                   transfer.start_tiles, transfer.end_tiles});
  }
  static const bool s_manifest = std::getenv("XE_METAL_TRANSITION_MANIFEST");
  if (s_manifest && two_source_class) {
    XELOGW("MetalXferTwoSource[{}] @draw {}: {} -> {} tiles [{},{})",
           two_source_class, rec.draw_index, src_key.GetDebugName(),
           dst_key.GetDebugName(), rec.start_tiles, rec.end_tiles);
  }
  if (s_manifest) {
    // Warning level (not GPU/Debug): the sibling transfer logs use XELOGW and a
    // Release build filters Debug, so a Debug line here logs nothing on-device
    // (why the first M4 run showed zero MetalXfer lines). Env-gated, so this is
    // only noisy in an explicit diagnostic session.
    XELOGW("MetalXfer[{}] #{} @draw {}: {} -> {} tiles [{},{})",
           TransferKindName(kind), rec.transition_id, rec.draw_index,
           src_key.GetDebugName(), dst_key.GetDebugName(), rec.start_tiles,
           rec.end_tiles);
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

static bool MsaaStencilExtract(id<MTLDevice> device);

const MetalRenderTargetCache::ShadowDepthPipelines*
MetalRenderTargetCache::EnsureShadowDepthPipelines(uint32_t sample_count) {
  auto it = shadow_pipelines_.find(sample_count);
  if (it != shadow_pipelines_.end()) {
    return it->second.pack ? &it->second : nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!shadow_depth_library_) {
    NSError* err = nil;
    // Diagnostic legacy adapter for the LIVE half-res sc=1 store of 4x/2x depth:
    // it is NOT part of the canonical authority (kEdramMsl stays pristine),
    // but it shares the exact same addresser by being compiled in the SAME unit
    // (no duplication, no drift). pack_depth_cov is pack_depth plus a coverage
    // byte per written sample slot, so the round-trip can TRUTHFULLY separate
    // slots the collapsed store actually holds (known) from the samples
    // decimation discarded (missing) -- instead of conflating "missing" with a
    // zero depth value. For a 1x source every in-region slot is covered; for a
    // 4x collapsed source only 1 of every 4 (the sample-0 slot) is.
    static const char* kShadowAdapterMsl = R"MSL(
kernel void pack_depth_cov(depth2d<float, access::read> tex [[texture(0)]],
                           texture2d<uint, access::read> sten [[texture(1)]],
                           device uint* canonical [[buffer(0)]],
                           constant SurfaceParams& sp [[buffer(1)]],
                           device uchar* coverage [[buffer(2)]],
                           uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) return;
  uint off = xe_edram_offset_bytes(gid.x, gid.y, sp.base, sp.pitch, sp.msaa,
                                   sp.is_depth, 0u, 0u);
  uint idx = off >> 2;
  if (idx >= sp.words) return;
  float d = tex.read(gid);
  uint s = sten.read(gid).r & 0xFFu;
  canonical[idx] =
      xe_pack_depth_stencil(xe_host_to_depth_d24(d, sp.is_depth), s);
  coverage[idx] = 1u;
}
// --- Canonical DEPTH authority kernels (Option 1). Same addresser/helpers as
// the pristine canonical string (compiled in this unit), plus a tile-range guard
// so a whole-texture pass touches ONLY the transfer's tiles -- the source pack
// refreshes just its owned tiles in canonical, and the dest materialize replaces
// just those tiles, leaving every other tile of the real RT intact.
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
                             constant uint& row_start [[buffer(7)]],
                             constant uint& fill_axes [[buffer(8)]],
    uint2 xe_tid [[thread_position_in_grid]]) {
  // The dispatch starts at the range's first texture row (row_start).
  uint2 gid = uint2(xe_tid.x, xe_tid.y + row_start);
  if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) return;
  uint tile = xe_edram_tile_of(gid.x, gid.y, sp.base, sp.pitch, sp.msaa, 0u);
  if (tile < rp.start_tiles || tile >= rp.end_tiles) return;
  uint2 rpx = xe_pack_fill_pixel(gid, fill_axes, tex.get_width(),
                                 tex.get_height());
  float d = tex.read(rpx);
  uint s = sten.read(rpx).r & 0xFFu;
  uint word =
      xe_pack_depth_stencil(xe_host_to_depth_d24(d, sp.is_depth), s);
  // Missing-sample reconstruction: the live host store is DECIMATED to one
  // sample per pixel, so a host pixel of a 2x/4x view stands for ALL samples of
  // its group. Replicate the word across the group's canonical slots (nearest
  // upscale, matching the legacy resample) so a later 1x view reading full-res
  // canonical gets a COHERENT depth instead of 3/4 stale slots -> no decimation
  // streaks, correct depth-based shading. 1x (msaa 0) writes exactly one slot.
  uint nsamp = 1u << sp.msaa;
  for (uint sid = 0u; sid < nsamp; ++sid) {
    uint off = xe_edram_offset_bytes(gid.x, gid.y, sp.base, sp.pitch, sp.msaa,
                                     sp.is_depth, 0u, sid);
    uint idx = off >> 2;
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
                             constant uint& row_start [[buffer(7)]],
    uint2 xe_tid [[thread_position_in_grid]]) {
  // The dispatch starts at the range's first texture row (row_start).
  uint2 gid = uint2(xe_tid.x, xe_tid.y + row_start);
  if (sp.is_depth != 2u) return;
  if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) return;
  uint tile = xe_edram_tile_of(gid.x, gid.y, sp.base, sp.pitch, sp.msaa, 0u);
  if (tile < rp.start_tiles || tile >= rp.end_tiles) return;
  float d = tex.read(gid);
  uint nsamp = 1u << sp.msaa;
  for (uint sid = 0u; sid < nsamp; ++sid) {
    uint off = xe_edram_offset_bytes(gid.x, gid.y, sp.base, sp.pitch, sp.msaa,
                                     sp.is_depth, 0u, sid);
    uint idx = off >> 2;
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
  uint off = xe_edram_offset_bytes(gid.x, gid.y, sp.base, sp.pitch, sp.msaa,
                                   sp.is_depth, 0u, 0u);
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
  uint off = xe_edram_offset_bytes(gid.x, gid.y, sp.base, sp.pitch, sp.msaa,
                                   sp.is_depth, 0u, 0u);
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
  uint off = xe_edram_offset_bytes(gid.x, gid.y, sp.base, sp.pitch, sp.msaa,
                                   sp.is_depth, 0u, 0u);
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
// XE_METAL_MSAA_STENCIL_EXTRACT_VERIFY builds _verify variants that also
// compare each sample's cached byte with the X32_Stencil8 view (only where
// that read is safe): counts[0] compared, counts[1] differing.
#define XE_PACK_CACHED_STENCIL_KERNELS(SUFFIX, VERIFY_ARGS, VERIFY)           \
  kernel void pack_depth_ms_range_cached##SUFFIX(                             \
      depth2d_ms<float, access::read> tex [[texture(0)]],                     \
      device uint* canonical [[buffer(0)]],                                   \
      constant SurfaceParams& sp [[buffer(1)]],                               \
      constant AuthorityRangeParams& range [[buffer(2)]],                     \
      constant HostLaneParams& hl [[buffer(3)]],                              \
      device float* lane [[buffer(4)]],                                       \
      constant uint& row_start [[buffer(5)]],                                 \
      device const uint* cache [[buffer(7)]],                                 \
      constant uint& fill_axes [[buffer(8)]] VERIFY_ARGS,                     \
      uint3 tid [[thread_position_in_grid]]) {                                \
    uint3 gid = uint3(tid.x, tid.y + row_start, tid.z);                       \
    uint guest_sample = xe_metal_sample_to_guest(sp.msaa, gid.z);             \
    if (gid.x >= tex.get_width() || gid.y >= tex.get_height() ||             \
        gid.z >= tex.get_num_samples() ||                                     \
        !xe_authority_in_range(gid.x, gid.y, sp, guest_sample, range))        \
      return;                                                                 \
    uint idx = xe_edram_offset_bytes(gid.x, gid.y, sp.base, sp.pitch,         \
                                     sp.msaa, sp.is_depth, 0u,                \
                                     guest_sample) >> 2;                      \
    if (idx >= sp.words) return;                                              \
    uint2 rpx = xe_pack_fill_pixel(uint2(gid.x, gid.y), fill_axes,            \
                                   tex.get_width(), tex.get_height());        \
    uint ms = gid.z;                                                          \
    float d = tex.read(rpx, ms);                                              \
    uint s = (cache[rpx.y * tex.get_width() + rpx.x] >> (8u * ms)) & 0xFFu;   \
    VERIFY                                                                    \
    canonical[idx] =                                                          \
        xe_pack_depth_stencil(xe_host_to_depth_d24(d, sp.is_depth), s);       \
    if ((hl.mode & 1u) && sp.is_depth == 2u) lane[idx] = d;                   \
  }                                                                           \
  kernel void pack_depth_ms_range_px_cached##SUFFIX(                          \
      depth2d_ms<float, access::read> tex [[texture(0)]],                     \
      device uint* canonical [[buffer(0)]],                                   \
      constant SurfaceParams& sp [[buffer(1)]],                               \
      constant AuthorityRangeParams& range [[buffer(2)]],                     \
      constant HostLaneParams& hl [[buffer(3)]],                              \
      device float* lane [[buffer(4)]],                                       \
      constant uint& row_start [[buffer(5)]],                                 \
      device const uint* cache [[buffer(7)]],                                 \
      constant uint& fill_axes [[buffer(8)]] VERIFY_ARGS,                     \
      uint2 tid [[thread_position_in_grid]]) {                                \
    uint2 px = uint2(tid.x, tid.y + row_start);                               \
    if (px.x >= tex.get_width() || px.y >= tex.get_height() ||               \
        !xe_authority_in_range(px.x, px.y, sp, 0u, range))                    \
      return;                                                                 \
    uint idx0 = xe_edram_offset_bytes(px.x, px.y, sp.base, sp.pitch,          \
                                      sp.msaa, sp.is_depth, 0u, 0u) >> 2;     \
    uint2 rpx = xe_pack_fill_pixel(px, fill_axes, tex.get_width(),            \
                                   tex.get_height());                         \
    uint samples = tex.get_num_samples();                                     \
    uint cached = cache[rpx.y * tex.get_width() + rpx.x];                     \
    for (uint ms = 0u; ms < samples; ++ms) {                                  \
      uint idx = xe_pixel_sample_word(                                        \
          idx0, xe_metal_sample_to_guest(sp.msaa, ms), 0u);                   \
      if (idx >= sp.words) continue;                                          \
      float d = tex.read(rpx, ms);                                            \
      uint s = (cached >> (8u * ms)) & 0xFFu;                                 \
      VERIFY                                                                  \
      canonical[idx] =                                                        \
          xe_pack_depth_stencil(xe_host_to_depth_d24(d, sp.is_depth), s);     \
      if ((hl.mode & 1u) && sp.is_depth == 2u) lane[idx] = d;                 \
    }                                                                         \
  }
#define XE_NO_VERIFY_ARGS
#define XE_NO_VERIFY
#define XE_VERIFY_ARGS                                                        \
  , texture2d_ms<uint, access::read> view [[texture(1)]],                     \
      device atomic_uint* counts [[buffer(6)]]
#define XE_VERIFY                                                             \
  atomic_fetch_add_explicit(&counts[0], 1u, memory_order_relaxed);            \
  if (s != (view.read(rpx, ms).r & 0xFFu))                                    \
    atomic_fetch_add_explicit(&counts[1], 1u, memory_order_relaxed);
XE_PACK_CACHED_STENCIL_KERNELS(, XE_NO_VERIFY_ARGS, XE_NO_VERIFY)
XE_PACK_CACHED_STENCIL_KERNELS(_verify, XE_VERIFY_ARGS, XE_VERIFY)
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
  rpd.fragmentFunction = [lib
      newFunctionWithName:(ms ? @"materialize_depth_ms_fs" : @"materialize_depth_fs")];
  rpd.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
  rpd.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
  rpd.rasterSampleCount = sample_count;
  id<MTLRenderPipelineState> matd =
      [device newRenderPipelineStateWithDescriptor:rpd error:&err];
  rpd.fragmentFunction = [lib
      newFunctionWithName:(ms ? @"materialize_sten_ms_fs" : @"materialize_sten_fs")];
  id<MTLRenderPipelineState> mats =
      [device newRenderPipelineStateWithDescriptor:rpd error:&err];
  id<MTLComputePipelineState> pack = [device
      newComputePipelineStateWithFunction:[lib
          newFunctionWithName:(ms ? @"pack_depth_ms" : @"pack_depth")]
                                    error:&err];
  // Coverage-aware pack (sc=1 collapsed store only; the diagnostic legacy path).
  id<MTLComputePipelineState> pack_cov =
      ms ? nil
         : [device newComputePipelineStateWithFunction:
                       [lib newFunctionWithName:@"pack_depth_cov"]
                                                 error:&err];
  // Range-guarded canonical-authority pipelines (Option 1). sc=1 only: this path
  // renders single-sample and uses canonical EDRAM as the durable authority.
  id<MTLComputePipelineState> pack_range =
      ms ? nil
         : [device newComputePipelineStateWithFunction:
                       [lib newFunctionWithName:@"pack_depth_range"]
                                                 error:&err];
  id<MTLRenderPipelineState> mat_depth_range = nil;
  id<MTLRenderPipelineState> mat_sten_range = nil;
  id<MTLComputePipelineState> pack_ms_range = nil;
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
    pack_ms_range = [device
        newComputePipelineStateWithFunction:
            [lib newFunctionWithName:@"pack_depth_ms_range"]
                                      error:&err];
    pack_ms_range_px = [device
        newComputePipelineStateWithFunction:
            [lib newFunctionWithName:@"pack_depth_ms_range_px"]
                                      error:&err];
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
  if (!matd || !mats || !pack ||
      (!ms &&
       (!pack_cov || !pack_range || !mat_depth_range || !mat_sten_range)) ||
      (ms && (!pack_ms_range || !pack_ms_range_px || !mat_depth_ms_range ||
              !mat_sten_ms_range))) {
    XELOGE("MetalShadow: pipeline build failed sc={}: {}", sample_count,
           err ? err.localizedDescription.UTF8String : "?");
    shadow_pipelines_[sample_count] = ShadowDepthPipelines{};  // poison
    return nullptr;
  }
  // Stage B lane refresh (warn-only: reconciliation fails closed to the pure
  // materialize when the pipeline is absent).
  id<MTLComputePipelineState> lane_store = [device
      newComputePipelineStateWithFunction:
          [lib newFunctionWithName:(ms ? @"lane_store_ms_range"
                                       : @"lane_store_range")]
                                    error:&err];
  if (!lane_store) {
    XELOGW("MetalShadow: lane_store pipeline build failed sc={}: {}",
           sample_count,
           err ? err.localizedDescription.UTF8String : "?");
  }
  // Stencil-view-free depth pack for MsaaStencilExtract (warn-only: the pack
  // falls back to the X32_Stencil8 view when absent).
  id<MTLRenderPipelineState> or_stencil = nil;
  id<MTLComputePipelineState> pack_cached = nil;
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
    const bool verify =
        std::getenv("XE_METAL_MSAA_STENCIL_EXTRACT_VERIFY") != nullptr;
    auto compute = [&](NSString* name) {
      return [device
          newComputePipelineStateWithFunction:[lib newFunctionWithName:name]
                                        error:&extract_err];
    };
    pack_cached = compute(verify ? @"pack_depth_ms_range_cached_verify"
                                 : @"pack_depth_ms_range_cached");
    pack_cached_px = compute(verify ? @"pack_depth_ms_range_px_cached_verify"
                                    : @"pack_depth_ms_range_px_cached");
    if (!or_stencil || !pack_cached || !pack_cached_px) {
      XELOGW("MetalShadow: MSAA stencil extraction pipelines failed sc={}: {}",
             sample_count,
             extract_err ? extract_err.localizedDescription.UTF8String : "?");
      or_stencil = nil;
      pack_cached = nil;
      pack_cached_px = nil;
    } else if (verify && !msaa_stencil_verify_buffer_) {
      id<MTLBuffer> counts =
          [device newBufferWithLength:2 * sizeof(uint32_t)
                              options:MTLResourceStorageModeShared];
      std::memset(counts.contents, 0, 2 * sizeof(uint32_t));
      msaa_stencil_verify_buffer_ = (__bridge_retained void*)counts;
    }
  }
  ShadowDepthPipelines p;
  p.sample_count = sample_count;

  if (or_stencil) {
    p.extract_sten = (__bridge_retained void*)or_stencil;
    p.pack_ms_range_cached = (__bridge_retained void*)pack_cached;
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
  p.materialize_depth = (__bridge_retained void*)matd;
  p.materialize_sten = (__bridge_retained void*)mats;
  p.pack = (__bridge_retained void*)pack;
  p.pack_cov = pack_cov ? (__bridge_retained void*)pack_cov : nullptr;
  p.pack_range = pack_range ? (__bridge_retained void*)pack_range : nullptr;
  p.mat_depth_range =
      mat_depth_range ? (__bridge_retained void*)mat_depth_range : nullptr;
  p.mat_depth_sten_range = mat_depth_sten_range
                               ? (__bridge_retained void*)mat_depth_sten_range
                               : nullptr;
  p.mat_sten_range =
      mat_sten_range ? (__bridge_retained void*)mat_sten_range : nullptr;
  p.pack_ms_range =
      pack_ms_range ? (__bridge_retained void*)pack_ms_range : nullptr;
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
// Default on; XE_METAL_MSAA_PACK_PER_PIXEL=0 packs one thread per sample.
// 2x/4x depth packs take stencil from stencil-test bit planes instead of an
// X32_Stencil8 view on pre-Metal 3 GPUs: on the Radeon Pro 580X (Polaris)
// reading a multisampled stencil view (from compute or fragment shaders)
// intermittently wedges the GPU (~26 s command buffer ->
// kIOAccelCommandBufferCallbackErrorTimeout, then every frame; RDR ~90% of
// five-minute runs with texture heaps off). The bit planes need a render pass
// on the depth target, which costs like a decompression on AMD, so they fill
// a per-target stencil cache reused until the target is drawn to (USF4 packs
// ~220 times a frame, 96% without a draw in between): USF4 60 fps (60
// before), Gears 3 19.5 (20.4). The cache's rewrites wait on a fence the
// reading packs update: a reused intermediate was rewritten before an
// earlier pack read it on the RX 6900 XT.
// XE_METAL_MSAA_STENCIL_EXTRACT_VERIFY compares the packed stencil with the
// view where reading it is safe. XE_METAL_MSAA_STENCIL_EXTRACT=0/1 overrides.
// XE_METAL_MSAA_DEPTH_PACK=compute|bits picks the 2x/4x depth pack: the
// compute pack reading the X32_Stencil8 view, or the bit-plane stencil cache.
// (The view read in an attachment-less fragment pass wedged the 580X too.)
enum class MsaaDepthPackMode { kCompute, kBits };
static MsaaDepthPackMode GetMsaaDepthPackMode(id<MTLDevice> device) {
  static const MsaaDepthPackMode mode = [device] {
    if (const char* v = std::getenv("XE_METAL_MSAA_DEPTH_PACK")) {
      return !std::strcmp(v, "bits") ? MsaaDepthPackMode::kBits
                                     : MsaaDepthPackMode::kCompute;
    }
    if (const char* v = std::getenv("XE_METAL_MSAA_STENCIL_EXTRACT")) {
      return v[0] == '1' ? MsaaDepthPackMode::kBits
                         : MsaaDepthPackMode::kCompute;
    }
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
static bool MsaaStencilExtract(id<MTLDevice> device) {
  return GetMsaaDepthPackMode(device) == MsaaDepthPackMode::kBits;
}
static bool MsaaPackPerPixel() {
  static const bool enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_MSAA_PACK_PER_PIXEL"), true);
  return enabled;
}

// Depth materialize writes the stencil byte from the fragment shader
// ([[stencil]] export) in the depth pass instead of eight bit-plane passes.
// XE_METAL_STENCIL_EXPORT=0 is the exact rollback to the bit-plane passes.
static bool CanonicalStencilExportEnabled() {
  static const bool enabled = MetalSwitchEnabled(
      cvars::metal_stencil_export, std::getenv("XE_METAL_STENCIL_EXPORT"));
  return enabled;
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
  uint32_t depth_format =
      target->key().GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8
          ? 2u
          : 1u;
  EdramSurfaceParams params{
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), depth_format, 0u,
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } range{start_tiles, end_tiles};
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
  if (!two_source.empty() && canonical_restore_self_check_enabled_ &&
      host_depth_lane_) {
    EncodeTwoSourceLaneDiagnostic(
        command, canonical, (__bridge id<MTLBuffer>)host_depth_lane_,
        two_source, cvars::depth_float24_round,
        5120u * draw_resolution_scale_x() * draw_resolution_scale_y());
  }
  NSUInteger work_height = GetCanonicalRangeTextureHeight(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, end_tiles,
      texture.height, draw_resolution_scale_y());
  if (!work_height) {
    return false;
  }
  const NSUInteger row_start = GetCanonicalRangeTextureRowStart(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, work_height,
      texture.height, draw_resolution_scale_y());
  const bool stencil_export =
      CanonicalStencilExportEnabled() && pipelines->mat_depth_sten_range;
  const bool tight_pass = MaterializeTightPassEnabled();
  const bool full_cover =
      tight_pass &&
      CanonicalRangeCoversWorkArea(target->key().base_tiles,
                                   target->key().GetPitchTiles(),
                                   uint32_t(target->key().msaa_samples),
                                   start_tiles, end_tiles, work_height,
                                   texture.height, draw_resolution_scale_y());
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  if (tight_pass) {
    pass.renderTargetWidth = texture.width;
    pass.renderTargetHeight = work_height;
  }
  pass.depthAttachment.texture = texture;
  pass.depthAttachment.loadAction =
      full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
  pass.depthAttachment.storeAction = MTLStoreActionStore;
  pass.stencilAttachment.texture = texture;
  pass.stencilAttachment.loadAction =
      (full_cover && stencil_export) ? MTLLoadActionDontCare
                                     : MTLLoadActionLoad;
  pass.stencilAttachment.storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> encoder =
      [command renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  encoder.label = @"rtcache:canonical-depth-materialize-range";
  [encoder setScissorRect:MTLScissorRect{0, row_start, texture.width,
                                         work_height - row_start}];
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)(
                                      stencil_export
                                          ? pipelines->mat_depth_sten_range
                                          : pipelines->mat_depth_range)];
  [encoder setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                    pipelines->depth_state];
  [encoder setStencilReferenceValue:0];
  [encoder setFragmentBuffer:canonical offset:0 atIndex:0];
  [encoder setFragmentBytes:&params length:sizeof(params) atIndex:1];
  [encoder setFragmentBytes:&range length:sizeof(range) atIndex:2];
  const bool single_two_source =
      tight_pass && two_source.size() == 1 &&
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
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      pipelines->mat_sten_range];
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
  id<MTLTexture> stencil =
      [texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
  if (!stencil) {
    return false;
  }
  uint32_t depth_format =
      target->key().GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8
          ? 2u
          : 1u;
  EdramSurfaceParams params{
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), depth_format, 0u,
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } range{start_tiles, end_tiles};
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)pipelines->pack_range;
  id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
  encoder.label = @"rtcache:canonical-depth-pack-range";
  [encoder setComputePipelineState:pipeline];
  [encoder setTexture:texture atIndex:0];
  [encoder setTexture:stencil atIndex:1];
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
  NSUInteger thread_width = pipeline.threadExecutionWidth;
  NSUInteger thread_height =
      pipeline.maxTotalThreadsPerThreadgroup / thread_width;
  NSUInteger work_height = GetCanonicalRangeTextureHeight(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, end_tiles,
      texture.height, draw_resolution_scale_y());
  if (!work_height) {
    [encoder endEncoding];
    return false;
  }
  const uint32_t row_start = uint32_t(GetCanonicalRangeTextureRowStart(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, work_height,
      texture.height, draw_resolution_scale_y()));
  const uint32_t fill_axes =
      (PackFillHpoEnabled() &&
       (draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1))
          ? target->half_pixel_offset_fill_axes()
          : 0u;
  [encoder setBytes:&row_start length:sizeof(row_start) atIndex:7];
  [encoder setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
  [encoder dispatchThreads:MTLSizeMake(texture.width, work_height - row_start, 1)
      threadsPerThreadgroup:MTLSizeMake(thread_width, thread_height, 1)];
  [encoder endEncoding];
  if ((HostLaneMode(/*materialize=*/false) & 1u) && depth_format == 2u) {
    NoteLaneOwner(target, start_tiles, end_tiles);
  }
  return true;
}

bool MetalRenderTargetCache::EncodeCanonicalDepthMsaaMaterialize(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  ++msaa_stencil_census_[4];
  if (render_target) {
    auto* materialized = static_cast<MetalRenderTarget*>(render_target);
    if (start_tiles <= materialized->key().base_tiles &&
        end_tiles > materialized->key().base_tiles) {
      materialized->set_half_pixel_offset_fill_axes(0);
    }
    InvalidateMsaaStencilCache(materialized->msaa_texture(),
                               kMsaaStencilMaterialize);
  }
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_buffer ||
      !render_target || !render_target->key().is_depth ||
      render_target->key().msaa_samples == xenos::MsaaSamples::k1X) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  id<MTLTexture> texture =
      (__bridge id<MTLTexture>)target->msaa_texture();
  if (!texture || (target->sample_count() != 2u &&
                   target->sample_count() != 4u)) {
    return false;
  }
  const ShadowDepthPipelines* pipelines =
      EnsureShadowDepthPipelines(target->sample_count());
  if (!pipelines) {
    return false;
  }
  uint32_t depth_format =
      target->key().GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8
          ? 2u
          : 1u;
  EdramSurfaceParams params{
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), depth_format, 0u,
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } range{start_tiles, end_tiles};
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  // Stage B provenance join (see the 1x sibling for the contract).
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
  if (!two_source.empty() && canonical_restore_self_check_enabled_ &&
      host_depth_lane_) {
    EncodeTwoSourceLaneDiagnostic(
        command, canonical, (__bridge id<MTLBuffer>)host_depth_lane_,
        two_source, cvars::depth_float24_round,
        5120u * draw_resolution_scale_x() * draw_resolution_scale_y());
  }
  NSUInteger work_height = GetCanonicalRangeTextureHeight(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, end_tiles,
      texture.height, draw_resolution_scale_y());
  if (!work_height) {
    return false;
  }
  const NSUInteger row_start = GetCanonicalRangeTextureRowStart(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, work_height,
      texture.height, draw_resolution_scale_y());
  const bool stencil_export =
      CanonicalStencilExportEnabled() && pipelines->mat_depth_sten_range;
  const bool tight_pass = MaterializeTightPassEnabled();
  const bool full_cover =
      tight_pass &&
      CanonicalRangeCoversWorkArea(target->key().base_tiles,
                                   target->key().GetPitchTiles(),
                                   uint32_t(target->key().msaa_samples),
                                   start_tiles, end_tiles, work_height,
                                   texture.height, draw_resolution_scale_y());
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  if (tight_pass) {
    pass.renderTargetWidth = texture.width;
    pass.renderTargetHeight = work_height;
  }
  pass.depthAttachment.texture = texture;
  pass.depthAttachment.loadAction =
      full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
  pass.depthAttachment.storeAction = MTLStoreActionStore;
  pass.stencilAttachment.texture = texture;
  pass.stencilAttachment.loadAction =
      (full_cover && stencil_export) ? MTLLoadActionDontCare
                                     : MTLLoadActionLoad;
  pass.stencilAttachment.storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> encoder =
      [command renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  encoder.label = @"rtcache:canonical-depth-materialize-msaa-range";
  [encoder setScissorRect:MTLScissorRect{0, row_start, texture.width,
                                         work_height - row_start}];

  // With stencil export the first pass writes every depth sample and its
  // complete stencil byte. Otherwise it replaces stencil with zero and eight
  // masked REPLACE passes reconstruct the byte per sample.
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)(
                                      stencil_export
                                          ? pipelines->mat_depth_sten_range
                                          : pipelines->mat_depth_ms_range)];
  [encoder setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                    pipelines->depth_state];
  [encoder setStencilReferenceValue:0];
  [encoder setFragmentBuffer:canonical offset:0 atIndex:0];
  [encoder setFragmentBytes:&params length:sizeof(params) atIndex:1];
  [encoder setFragmentBytes:&range length:sizeof(range) atIndex:2];
  const bool single_two_source =
      tight_pass && two_source.size() == 1 &&
      two_source[0].start_tiles <= start_tiles &&
      two_source[0].end_tiles >= end_tiles;
  {
    uint32_t hl_mode =
        single_two_source ? HostLaneMode(/*materialize=*/true) : 0u;
    [encoder setFragmentBytes:&hl_mode length:sizeof(hl_mode) atIndex:3];
    [encoder setFragmentBuffer:(__bridge id<MTLBuffer>)EnsureHostLaneBuffer(
                                   (__bridge void*)texture.device)
                        offset:0
                       atIndex:4];
  }
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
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
    [encoder setFragmentBytes:&range length:sizeof(range) atIndex:2];
  }
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      pipelines->mat_sten_ms_range];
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

bool MetalRenderTargetCache::EncodeCanonicalDepthMsaaPack(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  ++msaa_stencil_census_[3];
  static const bool s_census =
      std::getenv("XE_METAL_MSAA_STENCIL_CENSUS") != nullptr;
  if (s_census && render_target) {
    const uint32_t key = render_target->key().key;
    const uint64_t last_draw = msaa_census_last_draw_[key];
    auto& last = msaa_census_last_pack_[key];
    if (last.serial && last.serial >= last_draw) {
      ++msaa_stencil_census_[6];
      if (start_tiles >= last.start && end_tiles <= last.end) {
        ++msaa_stencil_census_[5];
      }
    }
    if (last.serial >= last_draw && last.serial) {
      last.start = std::min(last.start, start_tiles);
      last.end = std::max(last.end, end_tiles);
    } else {
      last.start = start_tiles;
      last.end = end_tiles;
    }
    last.serial = msaa_stencil_census_[0] ? msaa_stencil_census_[0] : 1;
  }
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_buffer ||
      !render_target || !render_target->key().is_depth ||
      render_target->key().msaa_samples == xenos::MsaaSamples::k1X) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  id<MTLTexture> texture =
      (__bridge id<MTLTexture>)target->msaa_texture();
  if (!texture || (target->sample_count() != 2u &&
                   target->sample_count() != 4u)) {
    return false;
  }
  const ShadowDepthPipelines* pipelines =
      EnsureShadowDepthPipelines(target->sample_count());
  if (!pipelines) {
    return false;
  }
  uint32_t depth_format =
      target->key().GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8
          ? 2u
          : 1u;
  EdramSurfaceParams params{
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), depth_format, 0u,
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } range{start_tiles, end_tiles};
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  NSUInteger work_height = GetCanonicalRangeTextureHeight(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, end_tiles,
      texture.height, draw_resolution_scale_y());
  if (!work_height) {
    return false;
  }
  const uint32_t row_start = uint32_t(GetCanonicalRangeTextureRowStart(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, work_height,
      texture.height, draw_resolution_scale_y()));
  if (row_start >= work_height) {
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
    // A stale cache rebuilds the pack's rows; a valid one missing them (more
    // packs with no draw in between) rebuilds more rows, as below.
    // XE_METAL_MSAA_STENCIL_CACHE=0: rebuild for every pack.
    static const bool s_cache_off = [] {
      const char* v = std::getenv("XE_METAL_MSAA_STENCIL_CACHE");
      return v && v[0] == '0';
    }();
    if (s_cache_off) {
      cache.valid = false;
      cache.why = kMsaaStencilOff;
    }
    uint32_t rows_start = row_start;
    uint32_t rows_end = uint32_t(work_height);
    // The first pack since an invalidation that misses rows of a valid cache
    // rebuilds only the rows between the valid range and its own (at most two
    // segments); a second miss rebuilds the whole target. Rebuild cost scales
    // with area on the Radeon Pro 580X: CoD4 packs about twice per draw and
    // ran 57.3 fps with whole-target rebuilds, 60.0 with the partial one;
    // USF4 sweeps a target in bands between draws, where partial rebuilds for
    // every band rose from 18k to 424k rebuilds, 2026-11-07.
    // XE_METAL_MSAA_STENCIL_EXTEND=0: every miss rebuilds the whole target.
    static const bool s_extend = [] {
      const char* v = std::getenv("XE_METAL_MSAA_STENCIL_EXTEND");
      return !(v && v[0] == '0');
    }();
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
      if (!s_extend || cache.extended) {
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
    if (msaa_stencil_verify_buffer_) {
      stencil =
          [texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    }
  } else {
    stencil =
        [texture newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    if (!stencil) {
      return false;
    }
  }
  const bool per_pixel = MsaaPackPerPixel();
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)(
          extract ? (per_pixel ? pipelines->pack_ms_range_px_cached
                               : pipelines->pack_ms_range_cached)
                  : (per_pixel ? pipelines->pack_ms_range_px
                               : pipelines->pack_ms_range));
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
    if (msaa_stencil_verify_buffer_) {
      [encoder setBuffer:(__bridge id<MTLBuffer>)msaa_stencil_verify_buffer_
                  offset:0
                 atIndex:6];
    }
  }
  NSUInteger thread_width = pipeline.threadExecutionWidth;
  NSUInteger thread_height =
      pipeline.maxTotalThreadsPerThreadgroup / thread_width;
  const uint32_t fill_axes =
      (PackFillHpoEnabled() &&
       (draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1))
          ? target->half_pixel_offset_fill_axes()
          : 0u;
  [encoder setBytes:&row_start length:sizeof(row_start) atIndex:5];
  [encoder setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
  [encoder dispatchThreads:MTLSizeMake(texture.width, work_height - row_start,
                                       per_pixel ? 1 : texture.sampleCount)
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
  if (extract && msaa_stencil_verify_buffer_ &&
      (++msaa_stencil_verify_packs_ & 1023u) == 0) {
    const uint32_t* counts = static_cast<const uint32_t*>(
        [(__bridge id<MTLBuffer>)msaa_stencil_verify_buffer_ contents]);
    XELOGI("MetalMsaaStencilVerify: {} packs, {} samples compared, {} packed "
           "stencil bytes differ from the view",
           msaa_stencil_verify_packs_, counts[0], counts[1]);
  }
  if ((HostLaneMode(/*materialize=*/false) & 1u) && depth_format == 2u) {
    NoteLaneOwner(target, start_tiles, end_tiles);
  }
  return true;
}

void MetalRenderTargetCache::ShadowCrossMsaaDepth(const void* command_buffer,
                                                  RenderTarget* source_rt,
                                                  const Transfer& transfer) {
  InvalidateMsaaStencilCaches(kMsaaStencilShadowCross);
  // Cap the sampled transitions: the shadow adds real GPU work per transition,
  // and a sample is enough to prove the substrate on live data.
  if (shadow_count_ >= 128u) {
    return;
  }
  auto* source = static_cast<MetalRenderTarget*>(source_rt);
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLTexture> src_tex = (__bridge id<MTLTexture>)source->texture();
  if (!cb || !src_tex) {
    return;
  }
  uint32_t sc = uint32_t(src_tex.sampleCount);
  const ShadowDepthPipelines* p = EnsureShadowDepthPipelines(sc);
  if (!p) {
    return;
  }
  ++shadow_count_;
  // Fresh per-transition buffers (Shared so the completion handler can read
  // them; retained by the handler block, freed after it runs) -- no reuse, so
  // no race even if several transitions are shadowed in one frame.
  const NSUInteger kBytes = 10u * 1024u * 1024u;
  const NSUInteger kWords = kBytes / 4u;
  id<MTLBuffer> canon_a = [device newBufferWithLength:kBytes
                                             options:MTLResourceStorageModeShared];
  id<MTLBuffer> canon_b = [device newBufferWithLength:kBytes
                                             options:MTLResourceStorageModeShared];
  // Coverage: one byte per canonical word slot, marked by the diagnostic legacy
  // adapter pack for each slot the collapsed sc=1 store actually holds. Slots
  // left 0 in the transfer's tile range are samples decimation discarded
  // (MISSING) -- distinct from a slot that holds a genuine zero-depth word.
  id<MTLBuffer> cov_a = [device newBufferWithLength:kWords
                                           options:MTLResourceStorageModeShared];
  std::memset(canon_a.contents, 0, kBytes);
  std::memset(canon_b.contents, 0, kBytes);
  std::memset(cov_a.contents, 0, kWords);
  id<MTLTexture> src_sten =
      [src_tex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
  MTLTextureDescriptor* td = [[MTLTextureDescriptor alloc] init];
  td.textureType = sc > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
  td.pixelFormat = (MTLPixelFormat)kDepthFormat;
  td.width = src_tex.width;
  td.height = src_tex.height;
  td.sampleCount = sc;
  td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
             MTLTextureUsagePixelFormatView;
  td.storageMode = MTLStorageModePrivate;
  id<MTLTexture> scratch = [device newTextureWithDescriptor:td];
  id<MTLTexture> scratch_sten =
      [scratch newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
  bool f24 = source->key().GetDepthFormat() ==
             xenos::DepthRenderTargetFormat::kD24FS8;
  EdramSurfaceParams sp{source->key().base_tiles,
                        source->key().GetPitchTiles(),
                        uint32_t(source->key().msaa_samples),
                        f24 ? 2u : 1u, 0u, uint32_t(kBytes / 4)};
  id<MTLBuffer> spb = [device newBufferWithBytes:&sp
                                          length:sizeof(sp)
                                         options:MTLResourceStorageModeShared];
  uint32_t w = uint32_t(src_tex.width), h = uint32_t(src_tex.height);
  id<MTLComputePipelineState> pack_pso =
      (__bridge id<MTLComputePipelineState>)p->pack;
  id<MTLComputePipelineState> pack_cov_pso =
      (__bridge id<MTLComputePipelineState>)p->pack_cov;
  // All shadow work is encoded on the FRAME cb, AFTER the source's draws and the
  // legacy resample above -- so it reads correct, hazard-tracked source content
  // and never modifies a real render target (canon/scratch are private to this).
  // `cov` non-null -> use the coverage-aware adapter (source pack); null -> the
  // canonical pack (scratch re-pack, no coverage needed).
  auto pack = [&](id<MTLTexture> att, id<MTLTexture> sten, id<MTLBuffer> out,
                  id<MTLBuffer> cov, NSString* label) {
    bool use_cov = cov && pack_cov_pso;
    id<MTLComputePipelineState> pso = use_cov ? pack_cov_pso : pack_pso;
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    e.label = label;
    [e setComputePipelineState:pso];
    [e setTexture:att atIndex:0];
    [e setTexture:sten atIndex:1];
    [e setBuffer:out offset:0 atIndex:0];
    [e setBuffer:spb offset:0 atIndex:1];
    if (use_cov) {
      [e setBuffer:cov offset:0 atIndex:2];
    }
    NSUInteger tw = pso.threadExecutionWidth;
    NSUInteger th = pso.maxTotalThreadsPerThreadgroup / tw;
    [e dispatchThreads:MTLSizeMake(w, h, sc)
        threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    [e endEncoding];
  };
  auto materialize = [&](id<MTLTexture> att, id<MTLBuffer> src,
                         NSString* label) {
    MTLRenderPassDescriptor* rp =
        [MTLRenderPassDescriptor renderPassDescriptor];
    rp.depthAttachment.texture = att;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 0.0;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    rp.stencilAttachment.texture = att;
    rp.stencilAttachment.loadAction = MTLLoadActionClear;
    rp.stencilAttachment.clearStencil = 0;
    rp.stencilAttachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e =
        [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(rp)];
    e.label = label;
    [e setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                  p->materialize_depth];
    [e setDepthStencilState:(__bridge id<MTLDepthStencilState>)p->depth_state];
    [e setStencilReferenceValue:0];
    [e setFragmentBuffer:src offset:0 atIndex:0];
    [e setFragmentBuffer:spb offset:0 atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                  p->materialize_sten];
    [e setStencilReferenceValue:0xFF];
    [e setFragmentBuffer:src offset:0 atIndex:0];
    [e setFragmentBuffer:spb offset:0 atIndex:1];
    for (uint32_t b = 0; b < 8; ++b) {
      uint32_t bit = 1u << b;
      [e setDepthStencilState:(__bridge id<MTLDepthStencilState>)p->bit_states[b]];
      [e setFragmentBytes:&bit length:sizeof(bit) atIndex:2];
      [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [e endEncoding];
  };
  pack(src_tex, src_sten, canon_a, cov_a,
       @"rtcache:shadow-depth-pack-source");  // 1) source -> A (+ coverage)
  materialize(scratch, canon_a,
              @"rtcache:shadow-depth-materialize");  // 2) A -> scratch
  pack(scratch, scratch_sten, canon_b, nil,
       @"rtcache:shadow-depth-pack-roundtrip");  // 3) scratch -> B
  // Read A/B once the frame cb completes (NO commit/wait). The round-trip is now
  // scored ONLY over slots the collapsed store actually holds (coverage==1):
  // known slots that materialize+re-pack reproduce prove the substrate on the
  // LIVE representation; the missing 3/4 (coverage==0) are honestly reported, not
  // silently counted as matching zeros. Capture the metadata by value.
  const uint32_t words_per_tile = 80u * 16u;  // depth is 32bpp.
  uint64_t w0 = uint64_t(transfer.start_tiles) * words_per_tile;
  uint64_t w1 = uint64_t(transfer.end_tiles) * words_per_tile;
  uint64_t cap = kWords;
  if (w1 > cap) w1 = cap;
  uint32_t idx = shadow_count_, draw = command_processor_.trace_draw_index();
  uint32_t st = transfer.start_tiles, et = transfer.end_tiles;
  uint32_t src_msaa = 1u << uint32_t(source->key().msaa_samples);
  const void* src_ptr = source->texture();
  std::string name = source->key().GetDebugName();
  [cb addCompletedHandler:^(id<MTLCommandBuffer>) {
    const uint32_t* a = static_cast<const uint32_t*>(canon_a.contents);
    const uint32_t* b = static_cast<const uint32_t*>(canon_b.contents);
    const uint8_t* cov = static_cast<const uint8_t*>(cov_a.contents);
    uint32_t known = 0, missing = 0, known_nz = 0, mism = 0;
    uint32_t ha = 2166136261u, hb = 2166136261u;
    for (uint64_t i = w0; i < w1; ++i) {
      if (cov[i]) {
        ++known;
        if (a[i]) ++known_nz;
        if (a[i] != b[i]) ++mism;
        ha = (ha ^ a[i]) * 16777619u;
        hb = (hb ^ b[i]) * 16777619u;
      } else {
        ++missing;
      }
    }
    XELOGW("MetalShadowX2X #{} @draw {}: {} sc={} msaa={}x {} tiles [{},{}) "
           "known={} missing={} known_nz={} mism={} hashA={:08x} hashB={:08x} "
           "srctex={} {}",
           idx, draw, name, sc, src_msaa, f24 ? "f24" : "un24", st, et, known,
           missing, known_nz, mism, ha, hb, src_ptr,
           mism == 0 ? "ROUNDTRIP-OK" : "MISMATCH");
    (void)canon_b;
    (void)cov_a;  // keep buffers alive until the handler runs.
  }];
}

void MetalRenderTargetCache::CanonicalDepthTransfer(const void* command_buffer,
                                                    RenderTarget* source_rt,
                                                    RenderTarget* dest_rt,
                                                    const Transfer& transfer) {
  InvalidateMsaaStencilCaches(kMsaaStencilDepthTransfer);
  // Option 1 depth authority: pack(source depth+stencil) -> canonical EDRAM,
  // then materialize(dest) <- canonical EDRAM, both guarded to the transfer's
  // tiles. Content lives in the durable canonical buffer, so it survives the RT
  // instance churn that lost it before -- NO transient-companion persistence.
  // Single-sample rendering: both host textures are sc=1, so the sc=1 range
  // pipelines and per-view SurfaceParams (base/pitch/msaa from each key) map each
  // view's pixels into the shared per-sample canonical space.
  auto* source = static_cast<MetalRenderTarget*>(source_rt);
  auto* dest = static_cast<MetalRenderTarget*>(dest_rt);
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLTexture> src_tex = (__bridge id<MTLTexture>)source->texture();
  id<MTLTexture> dst_tex = (__bridge id<MTLTexture>)dest->texture();
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  if (!cb || !src_tex || !dst_tex || !canonical) {
    return;
  }
  const ShadowDepthPipelines* p = EnsureShadowDepthPipelines(1u);
  if (!p || !p->pack_range || !p->mat_depth_range || !p->mat_sten_range) {
    // Fall back to the legacy resample if the canonical pipelines are missing.
    PerformCrossMsaaTransfer(command_buffer, source_rt, dest_rt, transfer);
    return;
  }
  auto fmt_is_depth = [](MetalRenderTarget* rt) -> uint32_t {
    return rt->key().GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8
               ? 2u
               : 1u;
  };
  const uint32_t kWords = canonical_edram_size() / 4u;
  EdramSurfaceParams sp_src{
      source->key().base_tiles, source->key().GetPitchTiles(),
      uint32_t(source->key().msaa_samples), fmt_is_depth(source), 0u, kWords};
  EdramSurfaceParams sp_dst{
      dest->key().base_tiles, dest->key().GetPitchTiles(),
      uint32_t(dest->key().msaa_samples), fmt_is_depth(dest), 0u, kWords};
  struct RP {
    uint32_t start_tiles, end_tiles;
  } rp{transfer.start_tiles, transfer.end_tiles};

  id<MTLTexture> src_sten =
      [src_tex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];

  // 1) pack source depth+stencil into canonical EDRAM (source's owned tiles).
  id<MTLComputePipelineState> pack_pso =
      (__bridge id<MTLComputePipelineState>)p->pack_range;
  {
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    e.label = @"rtcache:canonical-depth-pack";
    [e setComputePipelineState:pack_pso];
    [e setTexture:src_tex atIndex:0];
    [e setTexture:src_sten atIndex:1];
    [e setBuffer:canonical offset:0 atIndex:0];
    [e setBytes:&sp_src length:sizeof(sp_src) atIndex:1];
    [e setBytes:&rp length:sizeof(rp) atIndex:2];
    NSUInteger tw = pack_pso.threadExecutionWidth;
    NSUInteger th = pack_pso.maxTotalThreadsPerThreadgroup / tw;
    [e dispatchThreads:MTLSizeMake(src_tex.width, src_tex.height, 1)
        threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    [e endEncoding];
  }

  // 2) materialize dest depth+stencil FROM canonical EDRAM (dest's tiles only;
  //    loadAction Load + the range guard leave every other tile untouched).
  MTLRenderPassDescriptor* rpd = [MTLRenderPassDescriptor renderPassDescriptor];
  rpd.depthAttachment.texture = dst_tex;
  rpd.depthAttachment.loadAction = MTLLoadActionLoad;
  rpd.depthAttachment.storeAction = MTLStoreActionStore;
  rpd.stencilAttachment.texture = dst_tex;
  rpd.stencilAttachment.loadAction = MTLLoadActionLoad;
  rpd.stencilAttachment.storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(rpd)];
  e.label = @"rtcache:canonical-depth-materialize";
  // Depth pass: write depth AND REPLACE stencil to 0 (so the bit-plane passes
  // fully replace instead of OR-ing over stale stencil -- the conformance lesson).
  [e setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)p->mat_depth_range];
  [e setDepthStencilState:(__bridge id<MTLDepthStencilState>)p->depth_state];
  [e setStencilReferenceValue:0];
  [e setFragmentBuffer:canonical offset:0 atIndex:0];
  [e setFragmentBytes:&sp_dst length:sizeof(sp_dst) atIndex:1];
  [e setFragmentBytes:&rp length:sizeof(rp) atIndex:2];
  {
    // Same-key cross-MSAA transfer: never a shared-plan two-source op.
    uint32_t hl_mode = 0u;
    [e setFragmentBytes:&hl_mode length:sizeof(hl_mode) atIndex:3];
    [e setFragmentBuffer:(__bridge id<MTLBuffer>)EnsureHostLaneBuffer(
                             (__bridge void*)cb.device)
                  offset:0
                 atIndex:4];
  }
  [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  // Stencil bit-plane REPLACE passes.
  [e setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)p->mat_sten_range];
  [e setStencilReferenceValue:0xFF];
  [e setFragmentBuffer:canonical offset:0 atIndex:0];
  [e setFragmentBytes:&sp_dst length:sizeof(sp_dst) atIndex:1];
  [e setFragmentBytes:&rp length:sizeof(rp) atIndex:2];
  for (uint32_t b = 0; b < 8; ++b) {
    uint32_t bit = 1u << b;
    [e setDepthStencilState:(__bridge id<MTLDepthStencilState>)p->bit_states[b]];
    [e setFragmentBytes:&bit length:sizeof(bit) atIndex:3];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  }
  [e endEncoding];

  static uint32_t s_logs = 0;
  if (s_logs++ < 128) {
    XELOGW("MetalCanonicalDepth @draw {}: {} ({}x)->{} ({}x) tiles [{},{})",
           command_processor_.trace_draw_index(), source->key().GetDebugName(),
           1u << uint32_t(source->key().msaa_samples), dest->key().GetDebugName(),
           1u << uint32_t(dest->key().msaa_samples), transfer.start_tiles,
           transfer.end_tiles);
  }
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
  // Stage 2 shadow (XE_METAL_CROSSMSAA_SHADOW): additive on-device proof that the
  // shared depth substrate round-trips THIS real cross-MSAA source. Depth only;
  // modifies no render target, so the legacy resample below still runs and the
  // frame is byte-identical.
  static const bool s_shadow =
      IsMetalEnvironmentFlagEnabled("XE_METAL_CROSSMSAA_SHADOW");
  if (s_shadow && is_depth) {
    ShadowCrossMsaaDepth(command_buffer, source, transfer);
  }
  // XE_METAL_X2X_PROBE=1: after the first depth transfer, flush and read
  // back dest vs source pixels (verifies the copy lands). =2: at the SECOND
  // depth transfer, read the SOURCE (the msaa RT after the guest draw on it)
  // BEFORE encoding anything — locates where transferred content gets wiped.
  if (!transfer_x2x_library_) {
    // Same tile arithmetic as the reinterpret transfers; host->host, so no
    // raw-word decode and no depth 40-column swap.
    NSString* src = @R"METAL(
      #include <metal_stdlib>
      using namespace metal;
      struct XferParams {
        uint src_base; uint src_pitch; uint dst_base; uint dst_pitch;
        uint start_tiles; uint end_tiles; uint stencil_bit; uint shifts;
      };
      struct VOut { float4 pos [[position]]; };
      vertex VOut xe_x2x_vs(uint vid [[vertex_id]]) {
        VOut o;
        float2 t = float2(float((vid << 1) & 2), float(vid & 2));
        o.pos = float4(t * 2.0 - 1.0, 0.0, 1.0);
        return o;
      }
      // shifts: dst_x | dst_y<<4 | src_x<<8 | src_y<<12 (sample->pixel).
      static uint2 xe_x2x_src(uint2 dp, constant XferParams& p,
                              thread bool& in_range) {
        uint2 ds = uint2(dp.x << (p.shifts & 15u),
                         dp.y << ((p.shifts >> 4) & 15u));
        uint dl = (ds.y / 16u) * p.dst_pitch + (ds.x / 80u);
        uint tile = p.dst_base + dl;
        in_range = tile >= p.start_tiles && tile < p.end_tiles;
        uint sl = tile - p.src_base;
        uint2 ss = uint2((sl % p.src_pitch) * 80u + (ds.x % 80u),
                         (sl / p.src_pitch) * 16u + (ds.y % 16u));
        return uint2(ss.x >> ((p.shifts >> 8) & 15u),
                     ss.y >> ((p.shifts >> 12) & 15u));
      }
      fragment float4 xe_x2x_col_fs(VOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    constant XferParams& p [[buffer(0)]]) {
        bool in_range;
        uint2 sp = xe_x2x_src(uint2(in.pos.xy), p, in_range);
        if (!in_range) {
          discard_fragment();
        }
        return src.read(sp, 0);
      }
      struct DepthOut { float depth [[depth(any)]]; };
      fragment DepthOut xe_x2x_dep_fs(VOut in [[stage_in]],
                                      depth2d<float> src [[texture(0)]],
                                      constant XferParams& p [[buffer(0)]]) {
        bool in_range;
        uint2 sp = xe_x2x_src(uint2(in.pos.xy), p, in_range);
        if (!in_range) {
          discard_fragment();
        }
        DepthOut o;
        o.depth = src.read(sp);
        return o;
      }
      // Stencil bit-plane pass (source stencil sampled via an X32_Stencil8
      // view bound as texture2d<uint>); same masked-REPLACE scheme as c2d.
      fragment void xe_x2x_sten_fs(VOut in [[stage_in]],
                                   texture2d<uint> src [[texture(0)]],
                                   constant XferParams& p [[buffer(0)]]) {
        bool in_range;
        uint2 sp = xe_x2x_src(uint2(in.pos.xy), p, in_range);
        if (!in_range) {
          discard_fragment();
        }
        if ((src.read(sp, 0).r & p.stencil_bit) == 0u) {
          discard_fragment();
        }
      }
    )METAL";
    NSError* err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil
                                                error:&err];
    if (!lib) {
      XELOGE("MetalRenderTargetCache: x2x transfer library failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    transfer_x2x_library_ = (__bridge_retained void*)lib;
  }
  id<MTLLibrary> lib = (__bridge id<MTLLibrary>)transfer_x2x_library_;
  id<MTLRenderPipelineState> pipeline = nil;
  if (is_depth) {
    if (!transfer_x2x_depth_pipeline_) {
      NSError* err = nil;
      MTLRenderPipelineDescriptor* d =
          [[MTLRenderPipelineDescriptor alloc] init];
      d.vertexFunction = [lib newFunctionWithName:@"xe_x2x_vs"];
      d.fragmentFunction = [lib newFunctionWithName:@"xe_x2x_dep_fs"];
      d.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
      d.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
      id<MTLRenderPipelineState> ps =
          [device newRenderPipelineStateWithDescriptor:d error:&err];
      if (!ps) {
        XELOGE("MetalRenderTargetCache: x2x depth pipeline failed: {}",
               err ? err.localizedDescription.UTF8String : "?");
        return;
      }
      transfer_x2x_depth_pipeline_ = (__bridge_retained void*)ps;
      // The depth pass also zeroes the rect's stencil (REPLACE ref=0) as the
      // base the bit passes below OR the source stencil into.
      MTLDepthStencilDescriptor* ds = [[MTLDepthStencilDescriptor alloc] init];
      ds.depthCompareFunction = MTLCompareFunctionAlways;
      ds.depthWriteEnabled = YES;
      MTLStencilDescriptor* zero_sten = [[MTLStencilDescriptor alloc] init];
      zero_sten.stencilCompareFunction = MTLCompareFunctionAlways;
      zero_sten.depthStencilPassOperation = MTLStencilOperationReplace;
      zero_sten.stencilFailureOperation = MTLStencilOperationReplace;
      zero_sten.depthFailureOperation = MTLStencilOperationReplace;
      zero_sten.writeMask = 0xFF;
      ds.frontFaceStencil = zero_sten;
      ds.backFaceStencil = zero_sten;
      transfer_x2x_depth_state_ =
          (__bridge_retained void*)[device newDepthStencilStateWithDescriptor:ds];
      MTLRenderPipelineDescriptor* sd =
          [[MTLRenderPipelineDescriptor alloc] init];
      sd.vertexFunction = [lib newFunctionWithName:@"xe_x2x_vs"];
      sd.fragmentFunction = [lib newFunctionWithName:@"xe_x2x_sten_fs"];
      sd.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
      sd.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
      id<MTLRenderPipelineState> sps =
          [device newRenderPipelineStateWithDescriptor:sd error:&err];
      if (sps) {
        transfer_x2x_sten_pipeline_ = (__bridge_retained void*)sps;
      } else {
        XELOGE("MetalRenderTargetCache: x2x stencil pipeline failed: {}",
               err ? err.localizedDescription.UTF8String : "?");
      }
      EnsureStencilBitStates();
    }
    pipeline =
        (__bridge id<MTLRenderPipelineState>)transfer_x2x_depth_pipeline_;
  } else {
    uint64_t fmt = dest->pixel_format();
    auto it = transfer_x2x_color_pipelines_.find(fmt);
    if (it == transfer_x2x_color_pipelines_.end()) {
      NSError* err = nil;
      MTLRenderPipelineDescriptor* d =
          [[MTLRenderPipelineDescriptor alloc] init];
      d.vertexFunction = [lib newFunctionWithName:@"xe_x2x_vs"];
      d.fragmentFunction = [lib newFunctionWithName:@"xe_x2x_col_fs"];
      d.colorAttachments[0].pixelFormat = (MTLPixelFormat)fmt;
      id<MTLRenderPipelineState> ps =
          [device newRenderPipelineStateWithDescriptor:d error:&err];
      if (!ps) {
        XELOGE("MetalRenderTargetCache: x2x color pipeline {} failed: {}", fmt,
               err ? err.localizedDescription.UTF8String : "?");
      }
      it = transfer_x2x_color_pipelines_
               .emplace(fmt, ps ? (__bridge_retained void*)ps : nullptr)
               .first;
    }
    pipeline = (__bridge id<MTLRenderPipelineState>)it->second;
  }
  if (!pipeline) {
    return;
  }
  uint32_t sxs, sys, dxs, dys;
  GetMsaaShifts(uint32_t(source->key().msaa_samples), sxs, sys);
  GetMsaaShifts(uint32_t(dest->key().msaa_samples), dxs, dys);
  struct XferParams {
    uint32_t src_base, src_pitch, dst_base, dst_pitch;
    uint32_t start_tiles, end_tiles, stencil_bit, shifts;
  } params{source->key().base_tiles, source->key().GetPitchTiles(),
           dest->key().base_tiles,   dest->key().GetPitchTiles(),
           transfer.start_tiles,     transfer.end_tiles,
           0,                        dxs | (dys << 4) | (sxs << 8) | (sys << 12)};
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  if (is_depth) {
    pass.depthAttachment.texture = (__bridge id<MTLTexture>)dest->texture();
    pass.depthAttachment.loadAction = MTLLoadActionLoad;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.stencilAttachment.texture = (__bridge id<MTLTexture>)dest->texture();
    pass.stencilAttachment.loadAction = MTLLoadActionLoad;
    pass.stencilAttachment.storeAction = MTLStoreActionStore;
  } else {
    pass.colorAttachments[0].texture = (__bridge id<MTLTexture>)dest->texture();
    pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  }
  id<MTLRenderCommandEncoder> enc =
      [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  enc.label = @"rtcache:transfer-crossmsaa";
  [enc setRenderPipelineState:pipeline];
  if (is_depth) {
    [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                  transfer_x2x_depth_state_];
    [enc setStencilReferenceValue:0];  // depth pass zeroes the rect's stencil.
  }
  [enc setFragmentTexture:(__bridge id<MTLTexture>)source->texture() atIndex:0];
  [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  // Default ON: the earlier "x2x stencil makes it worse" verdict was an
  // artifact of the dump's msaa-shift bug (enum-vs-count). With the dump
  // fixed, stencil transfer takes 7282 draw-25 567K -> 327K diff dwords and
  // draw 900 reaches FULL EDRAM parity (0 tiles). XE_METAL_X2X_STEN_OFF=1
  // disables for A/B.
  static const bool s_x2x_sten_off = std::getenv("XE_METAL_X2X_STEN_OFF");
  if (is_depth && !s_x2x_sten_off && transfer_x2x_sten_pipeline_ &&
      stencil_bit_states_[0]) {
    // Transfer the source stencil plane: 8 masked REPLACE passes reading an
    // X32_Stencil8 view of the source (texture2d<uint>, .r = stencil).
    id<MTLTexture> src_tex = (__bridge id<MTLTexture>)source->texture();
    id<MTLTexture> sten_view = [src_tex
        newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    static uint32_t s_view_logs = 0;
    if (!sten_view && s_view_logs++ < 4) {
      XELOGE("MetalX2X: X32_Stencil8 view creation FAILED (usage flags?)");
    }
    if (sten_view) {
      [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      transfer_x2x_sten_pipeline_];
      [enc setStencilReferenceValue:0xFF];
      [enc setFragmentTexture:sten_view atIndex:0];
      for (uint32_t bit = 0; bit < 8; ++bit) {
        params.stencil_bit = 1u << bit;
        [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                      stencil_bit_states_[bit]];
        [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle
                vertexStart:0
                vertexCount:3];
      }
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
    NSString* src = [shared stringByAppendingString:@R"METAL(
      struct ConvParams {
        uint src_base; uint src_pitch; uint dst_base; uint dst_pitch;
        uint start_tiles; uint end_tiles; uint src_fmt; uint shifts;
      };
      struct VOut { float4 pos [[position]]; };
      vertex VOut xe_conv_vs(uint vid [[vertex_id]]) {
        VOut o;
        float2 t = float2(float((vid << 1) & 2), float(vid & 2));
        o.pos = float4(t * 2.0 - 1.0, 0.0, 1.0);
        return o;
      }
      fragment float4 xe_conv_fs(VOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 constant ConvParams& p [[buffer(0)]],
                                 constant uint& dst_fmt [[buffer(1)]]) {
        uint2 dp = uint2(in.pos.xy);
        // shifts: dst_x | dst_y<<4 | src_x<<8 | src_y<<12 (sample->pixel).
        uint2 ds = uint2(dp.x << (p.shifts & 15u),
                         dp.y << ((p.shifts >> 4) & 15u));
        uint dl = (ds.y / 16u) * p.dst_pitch + (ds.x / 80u);
        uint tile = p.dst_base + dl;
        if (tile < p.start_tiles || tile >= p.end_tiles) {
          discard_fragment();
        }
        uint sl = tile - p.src_base;
        uint2 ss = uint2((sl % p.src_pitch) * 80u + (ds.x % 80u),
                         (sl / p.src_pitch) * 16u + (ds.y % 16u));
        uint2 sp = uint2(ss.x >> ((p.shifts >> 8) & 15u),
                         ss.y >> ((p.shifts >> 12) & 15u));
        float4 c = src.read(sp, 0);
        return xe_unpack_color32_working(
            xe_pack_color32_working(c, p.src_fmt), dst_fmt);
      }
    )METAL"];
    NSError* err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil
                                                error:&err];
    if (!lib) {
      XELOGE("MetalRenderTargetCache: conv transfer library failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    transfer_conv_library_ = (__bridge_retained void*)lib;
  }
  uint64_t pipe_key = dest->pixel_format();
  auto it = transfer_conv_pipelines_.find(pipe_key);
  if (it == transfer_conv_pipelines_.end()) {
    id<MTLLibrary> lib = (__bridge id<MTLLibrary>)transfer_conv_library_;
    MTLRenderPipelineDescriptor* d = [[MTLRenderPipelineDescriptor alloc] init];
    d.vertexFunction = [lib newFunctionWithName:@"xe_conv_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"xe_conv_fs"];
    d.colorAttachments[0].pixelFormat = (MTLPixelFormat)dest->pixel_format();
    NSError* err = nil;
    id<MTLRenderPipelineState> ps =
        [device newRenderPipelineStateWithDescriptor:d error:&err];
    if (!ps) {
      XELOGE("MetalRenderTargetCache: conv transfer pipeline {} failed: {}",
             dest->pixel_format(),
             err ? err.localizedDescription.UTF8String : "?");
    }
    it = transfer_conv_pipelines_
             .emplace(pipe_key, ps ? (__bridge_retained void*)ps : nullptr)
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
  uint32_t sxs, sys, dxs, dys;
  GetMsaaShifts(uint32_t(source->key().msaa_samples), sxs, sys);
  GetMsaaShifts(uint32_t(dest->key().msaa_samples), dxs, dys);
  struct ConvParams {
    uint32_t src_base, src_pitch, dst_base, dst_pitch;
    uint32_t start_tiles, end_tiles, src_fmt, shifts;
  } params{source->key().base_tiles, source->key().GetPitchTiles(),
           dest->key().base_tiles,   dest->key().GetPitchTiles(),
           transfer.start_tiles,     transfer.end_tiles,
           uint32_t(src_fmt),
           dxs | (dys << 4) | (sxs << 8) | (sys << 12)};
  uint32_t dst_fmt_u = uint32_t(dst_fmt);
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = (__bridge id<MTLTexture>)dest->texture();
  pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc =
      [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  enc.label = @"rtcache:transfer-convert";
  [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)it->second];
  [enc setFragmentTexture:(__bridge id<MTLTexture>)source->texture() atIndex:0];
  [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
  [enc setFragmentBytes:&dst_fmt_u length:sizeof(dst_fmt_u) atIndex:1];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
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
    NSString* src = @R"METAL(
      #include <metal_stdlib>
      using namespace metal;
      struct XferParams {
        uint src_base; uint src_pitch; uint dst_base; uint dst_pitch;
        uint start_tiles; uint end_tiles; uint is_float24; uint shifts;
        uint stencil_bit; uint pad0; uint pad1; uint pad2;
      };
      struct VOut { float4 pos [[position]]; };
      vertex VOut xe_xfer_vs(uint vid [[vertex_id]]) {
        VOut o;
        float2 t = float2(float((vid << 1) & 2), float(vid & 2));
        o.pos = float4(t * 2.0 - 1.0, 0.0, 1.0);
        return o;
      }
      struct DepthOut { float depth [[depth(any)]]; };
      // 20e4 (4-bit exponent, 20-bit mantissa, [0,2)) guest float24 -> float32.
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
      fragment DepthOut xe_xfer_c2d_fs(VOut in [[stage_in]],
                                       texture2d<float> src [[texture(0)]],
                                       constant XferParams& p [[buffer(0)]]) {
        uint2 dp = uint2(in.pos.xy);
        // shifts: dst_x | dst_y<<4 | src_x<<8 | src_y<<12 (sample->pixel).
        uint2 ds = uint2(dp.x << (p.shifts & 15u),
                         dp.y << ((p.shifts >> 4) & 15u));
        uint dl = (ds.y / 16u) * p.dst_pitch + (ds.x / 80u);
        uint tile = p.dst_base + dl;
        if (tile < p.start_tiles || tile >= p.end_tiles) {
          discard_fragment();
        }
        uint sl = tile - p.src_base;
        // Depth EDRAM addressing swaps the 40-sample column halves of each
        // tile (see the reference dump shader): the raw word for host sample
        // x lives at x^40-ish (self-inverse +-40).
        uint dtx = ds.x % 80u;
        uint stx = dtx < 40u ? dtx + 40u : dtx - 40u;
        uint2 ss = uint2((sl % p.src_pitch) * 80u + stx,
                         (sl / p.src_pitch) * 16u + (ds.y % 16u));
        uint2 sp = uint2(ss.x >> ((p.shifts >> 8) & 15u),
                         ss.y >> ((p.shifts >> 12) & 15u));
        float4 c = src.read(sp, 0);
        // Canonical channel order: logical .r holds guest byte0 (RGBA8
        // storage == guest EDRAM bytes); depth in bits [8,32).
        uint bits = uint(round(c.r * 255.0)) | (uint(round(c.g * 255.0)) << 8) |
                    (uint(round(c.b * 255.0)) << 16) |
                    (uint(round(c.a * 255.0)) << 24);
        uint d24 = bits >> 8;
        DepthOut o;
        // Canonical unorm24 decode (pixel_formats.xesli XeUNorm24To32):
        // exact exponent-shift division by 2^24 with the >>23 bias trick;
        // /16777215.0 is off by an ULP for common values like 0xC00000.
        o.depth = p.is_float24 != 0u
                      ? xe_f20e4_to_f32(d24) * 0.5f
                      : float(d24 + (d24 >> 23)) * (1.0 / 16777216.0);
        return o;
      }
      // Stencil bit-plane pass: survives (and lets the stencil REPLACE op set
      // writemask's bit) only where the source word's stencil byte has
      // p.stencil_bit set. No depth/color output; Metal has no shader stencil
      // export, so the byte transfers as 8 masked REPLACE passes.
      fragment void xe_xfer_c2d_sten_fs(VOut in [[stage_in]],
                                        texture2d<float> src [[texture(0)]],
                                        constant XferParams& p [[buffer(0)]]) {
        uint2 dp = uint2(in.pos.xy);
        uint2 ds = uint2(dp.x << (p.shifts & 15u),
                         dp.y << ((p.shifts >> 4) & 15u));
        uint dl = (ds.y / 16u) * p.dst_pitch + (ds.x / 80u);
        uint tile = p.dst_base + dl;
        if (tile < p.start_tiles || tile >= p.end_tiles) {
          discard_fragment();
        }
        uint sl = tile - p.src_base;
        uint dtx = ds.x % 80u;
        uint stx = dtx < 40u ? dtx + 40u : dtx - 40u;
        uint2 ss = uint2((sl % p.src_pitch) * 80u + stx,
                         (sl / p.src_pitch) * 16u + (ds.y % 16u));
        uint2 sp = uint2(ss.x >> ((p.shifts >> 8) & 15u),
                         ss.y >> ((p.shifts >> 12) & 15u));
        float4 c = src.read(sp, 0);
        uint stencil = uint(round(c.r * 255.0));  // guest byte0 = stencil.
        if ((stencil & p.stencil_bit) == 0u) {
          discard_fragment();
        }
      }
    )METAL";
    NSError* err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil
                                                error:&err];
    if (!lib) {
      XELOGE("MetalRenderTargetCache: c2d transfer library failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    MTLRenderPipelineDescriptor* d = [[MTLRenderPipelineDescriptor alloc] init];
    d.vertexFunction = [lib newFunctionWithName:@"xe_xfer_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"xe_xfer_c2d_fs"];
    d.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    d.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    id<MTLRenderPipelineState> ps =
        [device newRenderPipelineStateWithDescriptor:d error:&err];
    if (!ps) {
      XELOGE("MetalRenderTargetCache: c2d transfer pipeline failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    transfer_c2d_pipeline_ = (__bridge_retained void*)ps;
    // Depth pass state: also zeroes the transferred rect's stencil (REPLACE
    // ref=0, full write mask) as the base the bit passes OR into.
    MTLDepthStencilDescriptor* ds = [[MTLDepthStencilDescriptor alloc] init];
    ds.depthCompareFunction = MTLCompareFunctionAlways;
    ds.depthWriteEnabled = YES;
    MTLStencilDescriptor* zero_sten = [[MTLStencilDescriptor alloc] init];
    zero_sten.stencilCompareFunction = MTLCompareFunctionAlways;
    zero_sten.depthStencilPassOperation = MTLStencilOperationReplace;
    zero_sten.stencilFailureOperation = MTLStencilOperationReplace;
    zero_sten.depthFailureOperation = MTLStencilOperationReplace;
    zero_sten.writeMask = 0xFF;
    ds.frontFaceStencil = zero_sten;
    ds.backFaceStencil = zero_sten;
    transfer_c2d_depth_state_ =
        (__bridge_retained void*)[device newDepthStencilStateWithDescriptor:ds];
    // Stencil bit-plane pipeline + one state per bit.
    MTLRenderPipelineDescriptor* sd =
        [[MTLRenderPipelineDescriptor alloc] init];
    sd.vertexFunction = [lib newFunctionWithName:@"xe_xfer_vs"];
    sd.fragmentFunction = [lib newFunctionWithName:@"xe_xfer_c2d_sten_fs"];
    sd.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    sd.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    id<MTLRenderPipelineState> sps =
        [device newRenderPipelineStateWithDescriptor:sd error:&err];
    if (!sps) {
      XELOGE("MetalRenderTargetCache: c2d stencil pipeline failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    transfer_c2d_sten_pipeline_ = (__bridge_retained void*)sps;
    EnsureStencilBitStates();
  }
  if (!transfer_c2d_pipeline_ || !transfer_c2d_depth_state_ ||
      !transfer_c2d_sten_pipeline_) {
    return;
  }
  uint32_t sxs, sys, dxs, dys;
  GetMsaaShifts(uint32_t(source->key().msaa_samples), sxs, sys);
  GetMsaaShifts(uint32_t(dest->key().msaa_samples), dxs, dys);
  struct XferParams {
    uint32_t src_base, src_pitch, dst_base, dst_pitch;
    uint32_t start_tiles, end_tiles, is_float24, shifts;
    uint32_t stencil_bit, pad0, pad1, pad2;
  } params{source->key().base_tiles,     source->key().GetPitchTiles(),
           dest->key().base_tiles,       dest->key().GetPitchTiles(),
           transfer.start_tiles,         transfer.end_tiles,
           uint32_t(dest->key().GetDepthFormat() ==
                    xenos::DepthRenderTargetFormat::kD24FS8),
           dxs | (dys << 4) | (sxs << 8) | (sys << 12),
           0, 0, 0, 0};
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.depthAttachment.texture = (__bridge id<MTLTexture>)dest->texture();
  pass.depthAttachment.loadAction = MTLLoadActionLoad;
  pass.depthAttachment.storeAction = MTLStoreActionStore;
  pass.stencilAttachment.texture = (__bridge id<MTLTexture>)dest->texture();
  pass.stencilAttachment.loadAction = MTLLoadActionLoad;
  pass.stencilAttachment.storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc =
      [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                  transfer_c2d_pipeline_];
  enc.label = @"rtcache:transfer-c2d";
  [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                transfer_c2d_depth_state_];
  [enc setStencilReferenceValue:0];  // depth pass zeroes the rect's stencil.
  [enc setFragmentTexture:(__bridge id<MTLTexture>)source->texture() atIndex:0];
  [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  // Rebuild the guest stencil byte from the source color's byte0, one masked
  // REPLACE pass per bit (no shader stencil export in Metal).
  [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                  transfer_c2d_sten_pipeline_];
  [enc setStencilReferenceValue:0xFF];
  for (uint32_t bit = 0; bit < 8; ++bit) {
    if (!stencil_bit_states_[bit]) {
      break;
    }
    params.stencil_bit = 1u << bit;
    [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                  stencil_bit_states_[bit]];
    [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  }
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
    NSString* src = @R"METAL(
      #include <metal_stdlib>
      using namespace metal;
      struct XferParams {
        uint src_base; uint src_pitch; uint dst_base; uint dst_pitch;
        uint start_tiles; uint end_tiles; uint is_float24; uint shifts;
      };
      struct VOut { float4 pos [[position]]; };
      vertex VOut xe_xfer_d2c_vs(uint vid [[vertex_id]]) {
        VOut o;
        float2 t = float2(float((vid << 1) & 2), float(vid & 2));
        o.pos = float4(t * 2.0 - 1.0, 0.0, 1.0);
        return o;
      }
      // float32 -> guest 20e4 float24 (truncating).
      static uint xe_f32_to_f20e4(float f) {
        if (!(f > 0.0)) return 0u;
        uint u = as_type<uint>(f);
        if (u >= 0x40000000u) return 0xFFFFFFu;  // >= 2.0 saturates.
        if (u < 0x38800000u) {
          // Denormal in 20e4: shift the implicit-1 mantissa down.
          uint shift = min(113u - (u >> 23), 24u);
          u = (0x800000u | (u & 0x7FFFFFu)) >> shift;
        } else {
          u -= 0x38000000u;
        }
        return (u >> 3) & 0xFFFFFFu;
      }
      fragment float4 xe_xfer_d2c_fs(VOut in [[stage_in]],
                                     depth2d<float> src [[texture(0)]],
                                     texture2d<uint> sten [[texture(1)]],
                                     constant XferParams& p [[buffer(0)]]) {
        uint2 dp = uint2(in.pos.xy);
        uint2 ds = uint2(dp.x << (p.shifts & 15u),
                         dp.y << ((p.shifts >> 4) & 15u));
        uint dl = (ds.y / 16u) * p.dst_pitch + (ds.x / 80u);
        uint tile = p.dst_base + dl;
        if (tile < p.start_tiles || tile >= p.end_tiles) {
          discard_fragment();
        }
        uint sl = tile - p.src_base;
        // Inverse of the depth EDRAM 40-column swap: this raw-word position
        // holds the host depth sample from the other 40-column half.
        uint dtx = ds.x % 80u;
        uint stx = dtx < 40u ? dtx + 40u : dtx - 40u;
        uint2 ss = uint2((sl % p.src_pitch) * 80u + stx,
                         (sl / p.src_pitch) * 16u + (ds.y % 16u));
        uint2 sp = uint2(ss.x >> ((p.shifts >> 8) & 15u),
                         ss.y >> ((p.shifts >> 12) & 15u));
        float d = src.read(sp);
        // rint = roundEven: the canonical unorm24 encode (the Vulkan dump
        // shader uses GLSL RoundEven; round-half-away differs at exact .5).
        uint d24 = p.is_float24 != 0u
                       ? xe_f32_to_f20e4(d * 2.0f)
                       : uint(rint(saturate(d) * 16777215.0));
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
        return float4(float(bits & 0xFFu), float((bits >> 8) & 0xFFu),
                      float((bits >> 16) & 0xFFu), float((bits >> 24) & 0xFFu)) /
               255.0;
      }
    )METAL";
    NSError* err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil
                                                error:&err];
    if (!lib) {
      XELOGE("MetalRenderTargetCache: d2c transfer library failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    MTLRenderPipelineDescriptor* d = [[MTLRenderPipelineDescriptor alloc] init];
    d.vertexFunction = [lib newFunctionWithName:@"xe_xfer_d2c_vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"xe_xfer_d2c_fs"];
    d.colorAttachments[0].pixelFormat = (MTLPixelFormat)kColorFormat;
    id<MTLRenderPipelineState> ps =
        [device newRenderPipelineStateWithDescriptor:d error:&err];
    if (!ps) {
      XELOGE("MetalRenderTargetCache: d2c transfer pipeline failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    transfer_d2c_pipeline_ = (__bridge_retained void*)ps;
  }
  if (!transfer_d2c_pipeline_) {
    return;
  }
  uint32_t sxs, sys, dxs, dys;
  GetMsaaShifts(uint32_t(source->key().msaa_samples), sxs, sys);
  GetMsaaShifts(uint32_t(dest->key().msaa_samples), dxs, dys);
  // A/B probes: XE_METAL_D2C_REAL=1 encodes the real depth bits instead of
  // the default zero words (see the shader comment); XE_METAL_D2C_STENCILFF=1
  // additionally writes 0xFF in the stencil byte (hardware-capture-like;
  // measured WORSE vs Vulkan truth).
  static const uint32_t s_stencil0_bit =
      (std::getenv("XE_METAL_D2C_STENCILFF") ? 0x10000u : 0u) |
      (std::getenv("XE_METAL_D2C_REAL") ? 0x20000u : 0u);
  // Ping-pong bit transport: the caller proved this transfer returns tiles
  // the dest color key lent THIS frame — the guest wrote real payload bits
  // through the depth plane (Sonic's vector map). Zero words here decode as
  // maximum-magnitude vectors (packed formats center at 0x8000): the
  // full-screen echo/streak haze.
  const uint32_t encode_bits =
      s_stencil0_bit | (real_bits ? (0x20000u | 0x40000u) : 0u);
  struct XferParams {
    uint32_t src_base, src_pitch, dst_base, dst_pitch;
    uint32_t start_tiles, end_tiles, is_float24, shifts;
  } params{source->key().base_tiles,     source->key().GetPitchTiles(),
           dest->key().base_tiles,       dest->key().GetPitchTiles(),
           transfer.start_tiles,         transfer.end_tiles,
           uint32_t(source->key().GetDepthFormat() ==
                    xenos::DepthRenderTargetFormat::kD24FS8),
           dxs | (dys << 4) | (sxs << 8) | (sys << 12) | encode_bits};
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = (__bridge id<MTLTexture>)dest->texture();
  pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc =
      [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                  transfer_d2c_pipeline_];
  enc.label = @"rtcache:transfer-d2c";
  id<MTLTexture> src_tex = (__bridge id<MTLTexture>)source->texture();
  [enc setFragmentTexture:src_tex atIndex:0];
  // Stencil plane view (bit 18 real-stencil transport). The shader statically
  // references the texture, so bind it even when the bit is off.
  id<MTLTexture> sten_view =
      [src_tex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
  [enc setFragmentTexture:sten_view atIndex:1];
  [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
}

bool MetalRenderTargetCache::ResolveSpanTouchesCurrentAttachments(
    uint32_t edram_base, uint32_t row_length_used, uint32_t rows,
    uint32_t pitch_tiles) const {
  std::vector<ResolveCopyDumpRectangle> rectangles;
  GetResolveCopyRectanglesToDump(edram_base, row_length_used, rows, pitch_tiles,
                                 rectangles);
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  for (const ResolveCopyDumpRectangle& rect : rectangles) {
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
  static const bool s_probe_owners =
      std::getenv("XE_METAL_PROBE_RESOLVE") != nullptr;
  if (s_probe_owners) {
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

void MetalRenderTargetCache::PerformColorReinterpretTransfer(
    const void* command_buffer, RenderTarget* source_rt, RenderTarget* dest_rt,
    const Transfer& transfer) {
  auto* source = static_cast<MetalRenderTarget*>(source_rt);
  auto* dest = static_cast<MetalRenderTarget*>(dest_rt);
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  bool to_float = dest->pixel_format() == uint64_t(MTLPixelFormatR32Float);
  if (!transfer_reint_c2f_pipeline_ || !transfer_reint_f2c_pipeline_) {
    // Same tile arithmetic as the c2d/d2c reinterprets, but color tiles have
    // no 40-sample column swap; the EDRAM 32-bit word itself is preserved.
    // Byte order matches the c2d reconstruction: word = b|g<<8|r<<16|a<<24.
    NSString* src = @R"METAL(
      #include <metal_stdlib>
      using namespace metal;
      struct XferParams {
        uint src_base; uint src_pitch; uint dst_base; uint dst_pitch;
        uint start_tiles; uint end_tiles; uint unused; uint shifts;
      };
      struct VOut { float4 pos [[position]]; };
      vertex VOut xe_xfer_reint_vs(uint vid [[vertex_id]]) {
        VOut o;
        float2 t = float2(float((vid << 1) & 2), float(vid & 2));
        o.pos = float4(t * 2.0 - 1.0, 0.0, 1.0);
        return o;
      }
      static uint2 xe_reint_src_pixel(uint2 dp, constant XferParams& p,
                                      thread bool& in_range) {
        uint2 ds = uint2(dp.x << (p.shifts & 15u),
                         dp.y << ((p.shifts >> 4) & 15u));
        uint dl = (ds.y / 16u) * p.dst_pitch + (ds.x / 80u);
        uint tile = p.dst_base + dl;
        in_range = tile >= p.start_tiles && tile < p.end_tiles;
        uint sl = tile - p.src_base;
        uint2 ss = uint2((sl % p.src_pitch) * 80u + (ds.x % 80u),
                         (sl / p.src_pitch) * 16u + (ds.y % 16u));
        return uint2(ss.x >> ((p.shifts >> 8) & 15u),
                     ss.y >> ((p.shifts >> 12) & 15u));
      }
      // BGRA8 raw bytes -> the same EDRAM word as f32 bits.
      fragment float4 xe_xfer_c2f_fs(VOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     constant XferParams& p [[buffer(0)]]) {
        bool in_range;
        uint2 sp = xe_reint_src_pixel(uint2(in.pos.xy), p, in_range);
        if (!in_range || sp.x >= src.get_width() || sp.y >= src.get_height()) {
          discard_fragment();
        }
        float4 c = src.read(sp, 0);
        // Canonical: logical .r = guest byte0 (RGBA8 storage).
        uint bits = uint(round(c.r * 255.0)) | (uint(round(c.g * 255.0)) << 8) |
                    (uint(round(c.b * 255.0)) << 16) |
                    (uint(round(c.a * 255.0)) << 24);
        return float4(as_type<float>(bits), 0.0, 0.0, 0.0);
      }
      // f32 bits -> the same EDRAM word as BGRA8 raw bytes.
      fragment float4 xe_xfer_f2c_fs(VOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     constant XferParams& p [[buffer(0)]]) {
        bool in_range;
        uint2 sp = xe_reint_src_pixel(uint2(in.pos.xy), p, in_range);
        if (!in_range || sp.x >= src.get_width() || sp.y >= src.get_height()) {
          discard_fragment();
        }
        uint bits = as_type<uint>(src.read(sp, 0).x);
        // Canonical: guest byte0 -> logical .r (matches d2c).
        return float4(float(bits & 0xFFu), float((bits >> 8) & 0xFFu),
                      float((bits >> 16) & 0xFFu), float(bits >> 24)) / 255.0;
      }
    )METAL";
    NSError* err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:nil
                                                error:&err];
    if (!lib) {
      XELOGE("MetalRenderTargetCache: reinterpret transfer library failed: {}",
             err ? err.localizedDescription.UTF8String : "?");
      return;
    }
    auto make_pipeline = [&](NSString* fs, MTLPixelFormat rt_format) -> void* {
      MTLRenderPipelineDescriptor* d =
          [[MTLRenderPipelineDescriptor alloc] init];
      d.vertexFunction = [lib newFunctionWithName:@"xe_xfer_reint_vs"];
      d.fragmentFunction = [lib newFunctionWithName:fs];
      d.colorAttachments[0].pixelFormat = rt_format;
      NSError* perr = nil;
      id<MTLRenderPipelineState> ps =
          [device newRenderPipelineStateWithDescriptor:d error:&perr];
      if (!ps) {
        XELOGE("MetalRenderTargetCache: reinterpret pipeline failed: {}",
               perr ? perr.localizedDescription.UTF8String : "?");
        return nullptr;
      }
      return (__bridge_retained void*)ps;
    };
    transfer_reint_c2f_pipeline_ =
        make_pipeline(@"xe_xfer_c2f_fs", MTLPixelFormatR32Float);
    transfer_reint_f2c_pipeline_ =
        make_pipeline(@"xe_xfer_f2c_fs", (MTLPixelFormat)kColorFormat);
  }
  void* pipeline =
      to_float ? transfer_reint_c2f_pipeline_ : transfer_reint_f2c_pipeline_;
  if (!pipeline) {
    return;
  }
  uint32_t sxs, sys, dxs, dys;
  GetMsaaShifts(uint32_t(source->key().msaa_samples), sxs, sys);
  GetMsaaShifts(uint32_t(dest->key().msaa_samples), dxs, dys);
  struct XferParams {
    uint32_t src_base, src_pitch, dst_base, dst_pitch;
    uint32_t start_tiles, end_tiles, unused, shifts;
  } params{source->key().base_tiles, source->key().GetPitchTiles(),
           dest->key().base_tiles,   dest->key().GetPitchTiles(),
           transfer.start_tiles,     transfer.end_tiles,
           0,                        dxs | (dys << 4) | (sxs << 8) | (sys << 12)};
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = (__bridge id<MTLTexture>)dest->texture();
  pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc =
      [cb renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  enc.label = @"rtcache:transfer-reinterpret";
  [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)pipeline];
  [enc setFragmentTexture:(__bridge id<MTLTexture>)source->texture() atIndex:0];
  [enc setFragmentBytes:&params length:sizeof(params) atIndex:0];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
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
    uint32_t dest_base, uint32_t format, uint32_t source_x, uint32_t source_y,
    uint32_t sample_select, bool dest_swap, bool raw_copy,
    uint64_t dest_pixel_format, uint32_t width, uint32_t height,
    float exp_bias_scale, uint32_t dest_int_bits, void** snap_in_out) {
  static const int s_swap_override = [] {
    const char* v = std::getenv("XE_METAL_RESOLVE_SWAP_ZERO_COPY");
    if (!v || !v[0]) return -1;
    return (v[0] == '0' && !v[1]) ? 0 : 1;
  }();
  const uint32_t sx = draw_resolution_scale_x();
  const uint32_t sy = draw_resolution_scale_y();
  const bool enabled =
      s_swap_override >= 0 ? (s_swap_override != 0) : (sx > 1 || sy > 1);
  if (!enabled || !snap_in_out || !*snap_in_out || !direct_color_source_ ||
      direct_color_ms_ || raw_copy || dest_swap || exp_bias_scale != 1.0f ||
      dest_int_bits != 0u || source_x != 0u || source_y != 0u) {
    return false;
  }
  const xenos::ColorRenderTargetFormat storage_format =
      xenos::GetStorageColorFormat(xenos::ColorRenderTargetFormat(format));
  const xenos::ColorRenderTargetFormat effective_storage =
      storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA
          ? xenos::ColorRenderTargetFormat::k_8_8_8_8
          : storage_format;
  if (direct_color_rt_format_ != uint32_t(effective_storage) ||
      (effective_storage != xenos::ColorRenderTargetFormat::k_8_8_8_8 &&
       effective_storage != xenos::ColorRenderTargetFormat::k_2_10_10_10 &&
       effective_storage != xenos::ColorRenderTargetFormat::k_32_FLOAT &&
       effective_storage != xenos::ColorRenderTargetFormat::k_32_32_FLOAT)) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(direct_color_source_);
  if (PackFillHpoEnabled() && target->half_pixel_offset_fill_axes() != 0) {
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
  }
  void* old_target_tex = target->texture();
  target->SwapTexturePair(sit->second.view_2d, sit->second.texture);
  if (presentable_color_rt_ == target ||
      presentable_color_target_ == old_target_tex) {
    presentable_color_target_ = target->texture();
  }
  // Keep direct_color_texture_ pointing at old_target_tex (now retained in
  // sit->second.view_2d) so any immediate guest-memory writeback or column
  // assembly in this resolve still reads the rendered pixels.
  *snap_in_out = sit->second.texture;
  static uint64_t s_swap_hits = 0;
  ++s_swap_hits;
  if (s_swap_hits <= 8 || (s_swap_hits & 1023) == 0) {
    XELOGI("MetalResolveZeroCopySwap: hits={} latest={:08X} {}x{} fmt={}",
           s_swap_hits, dest_base, width, height, uint32_t(effective_storage));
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
  // Gamma changes render-time transfer behavior, not the raw EDRAM packing.
  // Canonical resolve reads the stored bytes just like plain 8_8_8_8 (matching
  // the existing resolve shader's gamma-storage behavior).
  if (storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA) {
    storage_format = xenos::ColorRenderTargetFormat::k_8_8_8_8;
  }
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
      !is_depth && direct_color_source_ && !direct_color_ms_ &&
      msaa_samples != uint32_t(xenos::MsaaSamples::k1X);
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
  static const bool s_scaled_packed_color = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_SCALED_PACKED_COLOR"), true);
  if (s_scaled_packed_color && (sx > 1 || sy > 1) && !is_depth &&
      dest_pixel_format == uint64_t(MTLPixelFormatRGB10A2Unorm)) {
    params.dest_format = uint32_t(xenos::ColorFormat::k_2_10_10_10);
  }
  static const bool s_canonical_resolve_log =
      std::getenv("XE_METAL_RESOLVE_LOG") != nullptr;
  if (s_canonical_resolve_log && width >= 512) {
    XELOGW("MetalCanonicalResolve {}x{} depth={} format={} storage_format={} "
           "raw_copy={} dest_swap={} dest_pixel_format={} msaa={} base_tiles={}",
           width, height, is_depth, format, uint32_t(storage_format), raw_copy,
           dest_swap, dest_pixel_format, msaa_samples, base_tiles);
  }
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  // Hardware VRS (MTLRasterizationRateMap) direct color resolve fast path:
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
      const bool vrs_direct_ok =
          !direct_color_ms_ && !raw_copy && !dest_swap &&
          exp_bias_scale == 1.0f && dest_int_bits == 0u &&
          effective_sample_select == 0u && params.dest_format == 0u &&
          direct_color_rt_format_ == uint32_t(storage_format) && fmt_compat &&
          destination.textureType == MTLTextureType2DArray &&
          (destination.usage & MTLTextureUsageShaderWrite) &&
          EnsureVrsPipelines();
      if (vrs_direct_ok) {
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
          struct VrsResolveParams {
            uint32_t src_x, src_y, dst_x, dst_y, w, h, logical_w, logical_h;
          } vp{src_x_px, src_y_px, dst_x_px, dst_y_px, w_px, h_px,
               vrs_rt->vrs_logical_width(), vrs_rt->vrs_logical_height()};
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
      }
      ExpandVrsRenderTarget(command_buffer, vrs_rt);
    }
  } else if (is_depth && direct_depth_source_) {
    auto* vrs_rt = static_cast<MetalRenderTarget*>(direct_depth_source_);
    if (vrs_rt->active_vrs_map()) {
      ExpandVrsRenderTarget(command_buffer, vrs_rt);
    }
  }
  // 1:1 DMA blit fast path for non-MSAA same-format direct color resolves with
  // no swizzle/bias/integer-scale: bypasses compute ALU & pack/unpack entirely.
  // XE_METAL_DIRECT_RESOLVE_BLIT=0 rolls back.
  static const bool s_direct_resolve_blit = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_RESOLVE_BLIT"), true);
  static const bool s_direct_resolve_blit_float = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DIRECT_RESOLVE_BLIT_FLOAT"), true);
  const bool blit_fmt_ok =
      storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8 ||
      storage_format == xenos::ColorRenderTargetFormat::k_2_10_10_10 ||
      storage_format == xenos::ColorRenderTargetFormat::k_32_FLOAT ||
      storage_format == xenos::ColorRenderTargetFormat::k_32_32_FLOAT ||
      (s_direct_resolve_blit_float &&
       (storage_format == xenos::ColorRenderTargetFormat::k_16_16_FLOAT ||
        storage_format ==
            xenos::ColorRenderTargetFormat::k_16_16_16_16_FLOAT));
  if (s_direct_resolve_blit && !is_depth && direct_color_source_ &&
      !direct_color_ms_ && !raw_copy && !dest_swap && exp_bias_scale == 1.0f &&
      dest_int_bits == 0u && effective_sample_select == 0u &&
      direct_color_rt_format_ == uint32_t(storage_format) && blit_fmt_ok) {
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
    if (src_tex && src_tex.pixelFormat == destination.pixelFormat &&
        src_tex.sampleCount == 1 && destination.sampleCount == 1 &&
        src_x_px + w_px <= src_tex.width &&
        src_y_px + h_px <= src_tex.height &&
        dst_x_px + w_px <= destination.width &&
        dst_y_px + h_px <= destination.height) {
      id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
      blit.label = @"rtcache:direct-color-resolve-blit";
      [blit copyFromTexture:src_tex
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(src_x_px, src_y_px, 0)
                 sourceSize:MTLSizeMake(w_px, h_px, 1)
                  toTexture:destination
           destinationSlice:0
           destinationLevel:0
          destinationOrigin:MTLOriginMake(dst_x_px, dst_y_px, 0)];
      [blit endEncoding];
      return true;
    }
  }
  if (SnapshotComputeEnabled() &&
      (destination.usage & MTLTextureUsageShaderWrite)) {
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
        [compute setBytes:&direct_color_rt_format_
                   length:sizeof(direct_color_rt_format_)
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
  const bool full_snapshot_cover =
      dest_x_offset == 0u && dest_y_offset == 0u &&
      clipped_width == guest_dest_width && clipped_height == guest_dest_height;
  const bool direct_color = !is_depth && direct_color_source_;
  const bool direct_depth = is_depth && direct_depth_source_;
  if (direct_color || direct_depth) {
    id<MTLRenderPipelineState> direct_fs_pipeline = nil;
    if (direct_color) {
      const uint64_t fs_key =
          (uint64_t(direct_color_variant_) << 32u) | dest_pixel_format;
      auto fit = direct_color_fs_pipelines_.find(fs_key);
      if (fit == direct_color_fs_pipelines_.end()) {
        static constexpr const char* kDirectFsNames[8] = {
            "resolve_direct_color_fs_1x",
            "resolve_direct_color_fs_ms",
            "resolve_direct_color_fs_64_1x",
            "resolve_direct_color_fs_64_ms",
            "resolve_direct_color_fs_raw_1x",
            "resolve_direct_color_fs_raw_ms",
            "resolve_direct_color_fs_64_raw_1x",
            "resolve_direct_color_fs_64_raw_ms",
        };
        id<MTLLibrary> library =
            (__bridge id<MTLLibrary>)canonical_materialize_library_;
        MTLRenderPipelineDescriptor* desc =
            [[MTLRenderPipelineDescriptor alloc] init];
        desc.vertexFunction = [library newFunctionWithName:@"xe_color_vs"];
        desc.fragmentFunction = [library
            newFunctionWithName:[NSString
                                    stringWithUTF8String:
                                        kDirectFsNames[direct_color_variant_]]];
        desc.colorAttachments[0].pixelFormat =
            (MTLPixelFormat)dest_pixel_format;
        NSError* error = nil;
        id<MTLRenderPipelineState> pso =
            [device newRenderPipelineStateWithDescriptor:desc error:&error];
        if (!pso) {
          XELOGE("MetalRenderTargetCache: direct color FS pipeline {} failed: "
                 "{}",
                 kDirectFsNames[direct_color_variant_],
                 error ? error.localizedDescription.UTF8String : "?");
          return false;
        }
        fit = direct_color_fs_pipelines_
                  .emplace(fs_key, (__bridge_retained void*)pso)
                  .first;
      }
      direct_fs_pipeline = (__bridge id<MTLRenderPipelineState>)fit->second;
    } else {
      const uint64_t fs_key =
          (uint64_t(direct_depth_ms_ ? 1u : 0u) << 32u) | dest_pixel_format;
      auto fit = direct_depth_fs_pipelines_.find(fs_key);
      if (fit == direct_depth_fs_pipelines_.end()) {
        const char* fn = direct_depth_ms_ ? "resolve_direct_depth_fs_ms"
                                          : "resolve_direct_depth_fs_1x";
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
    [encoder setScissorRect:MTLScissorRect{dest_x_offset * sx,
                                           dest_y_offset * sy,
                                           clipped_width * sx,
                                           clipped_height * sy}];
    if (direct_color) {
      [encoder setFragmentTexture:(__bridge id<MTLTexture>)direct_color_texture_
                          atIndex:1];
      [encoder setFragmentBytes:&direct_color_rt_format_
                         length:sizeof(direct_color_rt_format_)
                        atIndex:3];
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
  if (storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA) {
    storage_format = xenos::ColorRenderTargetFormat::k_8_8_8_8;
  }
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
           sample_select,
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
    [encoder setBytes:&direct_color_rt_format_
               length:sizeof(direct_color_rt_format_)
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
  static const bool s_skip_whole_pack = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RESOLVE_CLEAR_SKIP_PACK"), true);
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
  static const bool s_lazy_clear = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_LAZY_CANONICAL_CLEAR"), true);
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
    static const bool s_clear_log = std::getenv("XE_METAL_CLEAR_LOAD_LOG") != nullptr;
    static uint32_t s_clear_logs = 0;
    if (s_clear_log && s_clear_logs++ < 64) {
      XELOGW("MetalClearLoad clear span_base={} rows={} len={} pitch={} depth={} "
             "msaa={} rect=({},{} {}x{}) whole={} lazy={} value={:08X}:{:08X}",
             span_base, rows, row_length_used, span_pitch, is_depth ? 1 : 0,
             msaa_samples, source_x, source_y, width, height,
             whole_tiles ? 1 : 0, defer_lazy_clear ? 1 : 0, clear_lo, eff_hi);
    }
    for (uint32_t row = 0; row < rows; ++row) {
      uint32_t start =
          (span_base + row * span_pitch) & (xenos::kEdramTileCount - 1u);
      uint32_t first_length =
          std::min(row_length_used, xenos::kEdramTileCount - start);
      SetTileClear(start, start + first_length, whole_tiles, clear_lo, eff_hi,
                   defer_lazy_clear);
      if (first_length < row_length_used) {
        SetTileClear(0u, row_length_used - first_length, whole_tiles, clear_lo,
                     eff_hi, defer_lazy_clear);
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
  end_tiles = std::min(end_tiles, uint32_t(xenos::kEdramTileCount));
  for (uint32_t t = start_tiles; t < end_tiles; ++t) {
    tile_clear_[t] =
        TileClear{lo, hi, uint8_t(uniform ? 1u : 0u),
                  uint8_t(canonical_dirty ? 1u : 0u)};
  }
}

bool MetalRenderTargetCache::HasLazyCanonicalClears(uint32_t start_tiles,
                                                    uint32_t end_tiles) const {
  end_tiles = std::min(end_tiles, uint32_t(xenos::kEdramTileCount));
  for (uint32_t t = start_tiles; t < end_tiles; ++t) {
    if (tile_clear_[t].canonical_dirty) {
      return true;
    }
  }
  return false;
}

bool MetalRenderTargetCache::FlushLazyCanonicalClears(
    const void* command_buffer, uint32_t start_tiles, uint32_t end_tiles) {
  end_tiles = std::min(end_tiles, uint32_t(xenos::kEdramTileCount));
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

bool MetalRenderTargetCache::ClearLoadEnabled() {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_CLEAR_LOAD");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return s_enabled;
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
  static const bool s_all_formats = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_CLEAR_LOAD_ALL_FORMATS"), true);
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
      if (!s_all_formats) {
        return false;
      }
      out->color[0] = double(lo & 0x3FFu) / 1023.0;
      out->color[1] = double((lo >> 10u) & 0x3FFu) / 1023.0;
      out->color[2] = double((lo >> 20u) & 0x3FFu) / 1023.0;
      out->color[3] = double(lo >> 30u) / 3.0;
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT:
    case xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT_AS_16_16_16_16: {
      if (!s_all_formats) {
        return false;
      }
      out->color[0] = double(F7E3ToF32(lo));
      out->color[1] = double(F7E3ToF32(lo >> 10u));
      out->color[2] = double(F7E3ToF32(lo >> 20u));
      out->color[3] = double(float(lo >> 30u) / 3.0f);
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_16_16: {
      if (!s_all_formats) {
        return false;
      }
      out->color[0] =
          double(float(int16_t(lo & 0xFFFFu)) * (1.0f / 1024.0f));
      out->color[1] = double(float(int16_t(lo >> 16u)) * (1.0f / 1024.0f));
      out->color[2] = 0.0;
      out->color[3] = 1.0;
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_16_16_16_16: {
      if (!s_all_formats) {
        return false;
      }
      out->color[0] =
          double(float(int16_t(lo & 0xFFFFu)) * (1.0f / 1024.0f));
      out->color[1] = double(float(int16_t(lo >> 16u)) * (1.0f / 1024.0f));
      out->color[2] =
          double(float(int16_t(hi & 0xFFFFu)) * (1.0f / 1024.0f));
      out->color[3] = double(float(int16_t(hi >> 16u)) * (1.0f / 1024.0f));
      return true;
    }
    case xenos::ColorRenderTargetFormat::k_16_16_FLOAT: {
      if (!s_all_formats) {
        return false;
      }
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
      if (!s_all_formats) {
        return false;
      }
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
      if (!s_all_formats) {
        return false;
      }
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
      if (!s_all_formats) {
        return false;
      }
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
                                                  bool* is_overwrite_out) {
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
  pending.operations.clear();
  return true;
}

bool MetalRenderTargetCache::TakePendingDepthClearLoad(
    double* clear_depth, uint32_t* clear_stencil, bool* is_overwrite_out) {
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

bool MetalRenderTargetCache::DirectTransferCompatible(
    const RenderTarget* src, const RenderTarget* dst) const {
  if (!src || !dst || src == dst) {
    return false;
  }
  const RenderTargetKey& sk = src->key();
  const RenderTargetKey& dk = dst->key();
  if (sk.is_depth != dk.is_depth) {
    return false;
  }
  auto* src_mrt = static_cast<const MetalRenderTarget*>(src);
  auto* dst_mrt = static_cast<const MetalRenderTarget*>(dst);
  const bool src_ms = src_mrt->msaa_texture() != nullptr;
  const bool dst_ms = dst_mrt->msaa_texture() != nullptr;
  void* src_tex = src_ms ? src_mrt->msaa_texture() : src_mrt->texture();
  void* dst_tex = dst_ms ? dst_mrt->msaa_texture() : dst_mrt->texture();
  if (!src_tex || !dst_tex) {
    return false;
  }
  if (sk.is_depth) {
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
    return sk.GetDepthFormat() == dk.GetDepthFormat() &&
           !MsaaStencilExtract(device) && CanonicalStencilExportEnabled();
  }
  const auto cf = sk.GetColorFormat();
  return cf == dk.GetColorFormat() && IsCanonicalColorFormatSupported(cf);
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

void* MetalRenderTargetCache::EnsureInPassMatPipeline(
    const InPassMatPsoKey& key) {
  auto it = inpass_mat_pipelines_.find(key);
  if (it != inpass_mat_pipelines_.end()) {
    return it->second;
  }
  if (!EnsureCanonicalMaterializePipeline()) {
    return nullptr;
  }
  static NSString* const kFnNames[12] = {
      @"direct_transfer_depth_sten_1x_to_1x_fs",  // 0
      @"direct_transfer_depth_sten_1x_to_ms_fs",  // 1
      @"direct_transfer_depth_sten_ms_to_1x_fs",  // 2
      @"direct_transfer_depth_sten_ms_to_ms_fs",  // 3
      @"direct_transfer_color_1x_to_1x_fs",       // 4
      @"direct_transfer_color_1x_to_ms_fs",       // 5
      @"direct_transfer_color_ms_to_1x_fs",       // 6
      @"direct_transfer_color_ms_to_ms_fs",       // 7
      @"inpass_materialize_color_1x_fs",          // 8
      @"inpass_materialize_color_ms_fs",          // 9
      @"inpass_materialize_depth_sten_1x_fs",     // 10
      @"inpass_materialize_depth_sten_ms_fs",     // 11
  };
  if (key.fn_id >= 12) {
    return nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  id<MTLLibrary> lib = (__bridge id<MTLLibrary>)canonical_materialize_library_;
  id<MTLFunction> vs = [lib newFunctionWithName:@"xe_color_vs"];
  id<MTLFunction> fs = [lib newFunctionWithName:kFnNames[key.fn_id]];
  if (!vs || !fs) {
    XELOGE("MetalRenderTargetCache: missing in-pass materialize fn {}",
           kFnNames[key.fn_id].UTF8String);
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
           kFnNames[key.fn_id].UTF8String,
           err ? err.localizedDescription.UTF8String : "?");
    return nullptr;
  }
  void* retained = (__bridge_retained void*)pso;
  inpass_mat_pipelines_.emplace(key, retained);
  return retained;
}

bool MetalRenderTargetCache::EncodeDirectHostTransfer(
    const void* command_buffer, RenderTarget* src_rt, RenderTarget* dst_rt,
    uint32_t start_tiles, uint32_t end_tiles) {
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
  const NSUInteger work_height = GetCanonicalRangeTextureHeight(
      dk.base_tiles, dk.GetPitchTiles(), uint32_t(dk.msaa_samples), start_tiles,
      end_tiles, dst_base_tex.height, draw_resolution_scale_y());
  if (!work_height) {
    return false;
  }
  const NSUInteger row_start = GetCanonicalRangeTextureRowStart(
      dk.base_tiles, dk.GetPitchTiles(), uint32_t(dk.msaa_samples), start_tiles,
      work_height, dst_base_tex.height, draw_resolution_scale_y());
  const bool tight_pass = MaterializeTightPassEnabled();
  const bool full_cover =
      tight_pass &&
      CanonicalRangeCoversWorkArea(
          dk.base_tiles, dk.GetPitchTiles(), uint32_t(dk.msaa_samples),
          start_tiles, end_tiles, work_height, dst_base_tex.height,
          draw_resolution_scale_y());
  struct DirectTransferParams {
    uint32_t dst_base, dst_pitch, dst_msaa;
    uint32_t src_base, src_pitch, src_msaa;
    uint32_t start_tiles, end_tiles;
    uint32_t format;
    uint32_t fmt_log2;
    uint32_t src_fill_axes;
  };
  uint32_t fmt_param = 0;
  uint32_t fmt_log2 = 0;
  if (dk.is_depth) {
    const uint32_t dfmt =
        dk.GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8 ? 2u
                                                                       : 1u;
    const uint32_t preserve =
        (dfmt == 2u && (HostLaneMode(/*materialize=*/true) & 2u)) ? 1u : 0u;
    fmt_param = dfmt | (preserve << 8u);
  } else {
    fmt_param = uint32_t(dk.GetColorFormat());
    fmt_log2 = uint32_t(dk.Is64bpp());
  }
  const uint32_t src_fill_axes =
      (PackFillHpoEnabled() &&
       (draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1))
          ? src_mrt->half_pixel_offset_fill_axes()
          : 0u;
  if (start_tiles <= dk.base_tiles && end_tiles > dk.base_tiles) {
    dst_mrt->set_half_pixel_offset_fill_axes(0);
  }
  DirectTransferParams params{
      dk.base_tiles,         dk.GetPitchTiles(), uint32_t(dk.msaa_samples),
      sk.base_tiles,         sk.GetPitchTiles(), uint32_t(sk.msaa_samples),
      start_tiles,           end_tiles,          fmt_param,
      fmt_log2,              src_fill_axes};
  id<MTLCommandBuffer> command = (__bridge id<MTLCommandBuffer>)command_buffer;
  MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
  if (tight_pass) {
    pass.renderTargetWidth = dst_base_tex.width;
    pass.renderTargetHeight = work_height;
  }
  id<MTLRenderPipelineState> pso = nil;
  id<MTLTexture> src_tex = src_base_tex;
  id<MTLTexture> src_sten = nil;
  id<MTLTexture> dst_tex = dst_base_tex;
  if (dk.is_depth) {
    InvalidateMsaaStencilCache(dst_mrt->msaa_texture(), kMsaaStencilMaterialize);
    src_sten = (__bridge id<MTLTexture>)src_mrt->EnsureStencilView(src_ms);
    if (!src_sten) {
      return false;
    }
    InPassMatPsoKey pkey{};
    pkey.fn_id = uint8_t((src_ms ? 2u : 0u) + (dst_ms ? 1u : 0u));
    pkey.target_slot = 0;
    pkey.sample_count = uint8_t(dst_base_tex.sampleCount);
    pkey.flags = 3u;
    pso = (__bridge id<MTLRenderPipelineState>)EnsureInPassMatPipeline(pkey);
    if (!pso) {
      return false;
    }
    pass.depthAttachment.texture = dst_tex;
    pass.depthAttachment.loadAction =
        full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
    pass.depthAttachment.storeAction = MTLStoreActionStore;
    pass.stencilAttachment.texture = dst_tex;
    pass.stencilAttachment.loadAction =
        full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
    pass.stencilAttachment.storeAction = MTLStoreActionStore;
  } else if (IsCanonicalColorRawViewFormat(dk.GetColorFormat())) {
    src_tex = GetCanonicalColorSyncTexture(src_base_tex, sk.GetColorFormat());
    dst_tex = GetCanonicalColorSyncTexture(dst_base_tex, dk.GetColorFormat());
    if (!src_tex || !dst_tex) {
      return false;
    }
    const uint32_t variant = (src_ms ? 2u : 0u) + (dst_ms ? 1u : 0u);
    const uint64_t rkey = uint64_t(dst_tex.pixelFormat) |
                          (uint64_t(dst_tex.sampleCount) << 32u) |
                          (uint64_t(variant) << 40u);
    void*& slot = direct_raw_color_pipelines_[rkey];
    if (!slot) {
      static NSString* const kRawFns[4] = {
          @"direct_transfer_color_raw_1x_to_1x_fs",
          @"direct_transfer_color_raw_1x_to_ms_fs",
          @"direct_transfer_color_raw_ms_to_1x_fs",
          @"direct_transfer_color_raw_ms_to_ms_fs",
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
        full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  } else {
    InPassMatPsoKey pkey{};
    pkey.fn_id = uint8_t(4u + (src_ms ? 2u : 0u) + (dst_ms ? 1u : 0u));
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
        full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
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
  [encoder setScissorRect:MTLScissorRect{0, row_start, dst_tex.width,
                                         work_height - row_start}];
  [encoder setRenderPipelineState:pso];
  if (dk.is_depth) {
    [encoder setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                      inpass_depth_write_state_];
    [encoder setStencilReferenceValue:0];
    [encoder setFragmentTexture:src_tex atIndex:0];
    [encoder setFragmentTexture:src_sten atIndex:1];
  } else {
    [encoder setFragmentTexture:src_tex atIndex:0];
  }
  [encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [encoder endEncoding];
  return true;
}


bool MetalRenderTargetCache::FlushPendingInPassMaterialize(
    uint32_t slot, const void* command_buffer) {
  PendingInPassMaterialize& pm = pending_in_pass_mat_[slot];
  if (!pm.valid) {
    return true;
  }
  pm.valid = false;
  ++pack_census_.inpass_mat_flushed;
  bool ok = command_buffer != nullptr;
  if (ok && pm.is_direct) {
    RenderTarget* src_rt = FindCanonicalAttachment(pm.src_attachment);
    RenderTarget* dst_rt = FindCanonicalAttachment(pm.dst_attachment);
    if (EncodeDirectHostTransfer(command_buffer, src_rt, dst_rt, pm.start_tiles,
                                 pm.end_tiles)) {
      canonical_authority_.MarkAttachment(pm.dst_attachment, pm.start_tiles,
                                          pm.end_tiles,
                                          ++canonical_authority_order_);
      SetTileClear(pm.start_tiles, pm.end_tiles, false, 0, 0);
      ++pack_census_.direct_transfers_outpass;
      pm.fallback_operations.clear();
      return true;
    }
  }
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
    if (pm.is_direct) {
      RenderTarget* src_rt = FindCanonicalAttachment(pm.src_attachment);
      if (!src_rt) {
        return true;
      }
      auto* src_mrt = static_cast<MetalRenderTarget*>(src_rt);
      void* src_tex = src_mrt->msaa_texture() ? src_mrt->msaa_texture()
                                              : src_mrt->texture();
      for (uint32_t k = 0; k < 5; ++k) {
        if (bound_textures[k] && bound_textures[k] == src_tex) {
          return true;
        }
      }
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
    if (can_run_in_pass && pm.is_direct) {
      RenderTarget* src_rt = FindCanonicalAttachment(pm.src_attachment);
      if (!src_rt) {
        can_run_in_pass = false;
      } else {
        auto* src_mrt = static_cast<MetalRenderTarget*>(src_rt);
        void* src_tex = src_mrt->msaa_texture() ? src_mrt->msaa_texture()
                                                : src_mrt->texture();
        for (uint32_t k = 0; k < 5; ++k) {
          if (bound_textures[k] && bound_textures[k] == src_tex) {
            can_run_in_pass = false;
            break;
          }
        }
      }
    }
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
    if (pm.is_direct) {
      RenderTarget* src_rt = FindCanonicalAttachment(pm.src_attachment);
      if (!src_rt) {
        pm.valid = false;
        pm.fallback_operations.clear();
        continue;
      }
      const RenderTargetKey& sk = src_rt->key();
      auto* src_mrt = static_cast<MetalRenderTarget*>(src_rt);
      const bool src_ms = src_mrt->msaa_texture() != nullptr;
      id<MTLTexture> src_tex =
          src_ms ? (__bridge id<MTLTexture>)src_mrt->msaa_texture()
                 : (__bridge id<MTLTexture>)src_mrt->texture();
      id<MTLTexture> src_sten =
          pm.is_depth
              ? (__bridge id<MTLTexture>)src_mrt->EnsureStencilView(src_ms)
              : nil;
      if (!src_tex || (pm.is_depth && !src_sten)) {
        pm.valid = false;
        pm.fallback_operations.clear();
        continue;
      }
      pkey.fn_id = uint8_t((pm.is_depth ? 0u : 4u) + (src_ms ? 2u : 0u) +
                           (dst_ms ? 1u : 0u));
      id<MTLRenderPipelineState> pso =
          (__bridge id<MTLRenderPipelineState>)EnsureInPassMatPipeline(pkey);
      if (!pso) {
        pm.valid = false;
        pm.fallback_operations.clear();
        continue;
      }
      struct DirectTransferParams {
        uint32_t dst_base, dst_pitch, dst_msaa;
        uint32_t src_base, src_pitch, src_msaa;
        uint32_t start_tiles, end_tiles;
        uint32_t format;
        uint32_t fmt_log2;
        uint32_t src_fill_axes;
      };
      uint32_t fmt_param = 0;
      uint32_t fmt_log2 = 0;
      if (pm.is_depth) {
        const uint32_t dfmt =
            dk.GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8 ? 2u
                                                                           : 1u;
        const uint32_t preserve =
            (dfmt == 2u && (HostLaneMode(/*materialize=*/true) & 2u)) ? 1u : 0u;
        fmt_param = dfmt | (preserve << 8u);
      } else {
        fmt_param = uint32_t(dk.GetColorFormat());
        fmt_log2 = uint32_t(dk.Is64bpp());
      }
      const uint32_t src_fill_axes =
          (PackFillHpoEnabled() &&
           (draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1))
              ? src_mrt->half_pixel_offset_fill_axes()
              : 0u;
      DirectTransferParams params{
          dk.base_tiles,         dk.GetPitchTiles(), uint32_t(dk.msaa_samples),
          sk.base_tiles,         sk.GetPitchTiles(), uint32_t(sk.msaa_samples),
          pm.start_tiles,        pm.end_tiles,       fmt_param,
          fmt_log2,              src_fill_axes};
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
      stream.SetFragmentTexture(src_tex, 0, /*retain=*/true);
      if (pm.is_depth) {
        stream.SetFragmentTexture(src_sten, 1, /*retain=*/true);
        InvalidateMsaaStencilCache(dst_mrt->msaa_texture(),
                                   kMsaaStencilMaterialize);
      }
      stream.SetBytes(MetalEncodeStream::kStageFragment, &params,
                      sizeof(params), 0);
      stream.DrawPrimitives(MTLPrimitiveTypeTriangle, 0, 3);
      canonical_authority_.MarkAttachment(pm.dst_attachment, pm.start_tiles,
                                          pm.end_tiles,
                                          ++canonical_authority_order_);
      SetTileClear(pm.start_tiles, pm.end_tiles, false, 0, 0);
      ++pack_census_.direct_transfers_inpass;
      any = true;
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
      struct RangeParams {
        uint32_t start_tiles, end_tiles;
      } range{pm.start_tiles, pm.end_tiles};
      if (pm.is_depth) {
        const uint32_t dfmt =
            dk.GetDepthFormat() == xenos::DepthRenderTargetFormat::kD24FS8 ? 2u
                                                                           : 1u;
        EdramSurfaceParams params{
            dk.base_tiles, dk.GetPitchTiles(), uint32_t(dk.msaa_samples), dfmt,
            0u, canonical_edram_size() / uint32_t(sizeof(uint32_t))};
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
        EdramSurfaceParams params{
            dk.base_tiles, dk.GetPitchTiles(), uint32_t(dk.msaa_samples), 0u,
            uint32_t(dk.Is64bpp()),
            canonical_edram_size() / uint32_t(sizeof(uint32_t))};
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
    pm.fallback_operations.clear();
  }
  return any;
}

namespace {

uint32_t ParseMetalVrsMode() {
  static const uint32_t s_mode = []() -> uint32_t {
    const char* v = std::getenv("XE_METAL_VRS");
    if (!v || !v[0] || (v[0] == '0' && !v[1])) {
      return 0u;
    }
    if (std::strcmp(v, "offscreen") == 0 || std::strcmp(v, "1") == 0) {
      return 1u;
    }
    if (std::strcmp(v, "foveated-wide") == 0 || std::strcmp(v, "2") == 0) {
      return 2u;
    }
    if (std::strcmp(v, "foveated") == 0 || std::strcmp(v, "3") == 0) {
      return 3u;
    }
    if (std::strcmp(v, "1.5x") == 0 || std::strcmp(v, "4") == 0) {
      return 4u;
    }
    if (std::strcmp(v, "half") == 0 || std::strcmp(v, "5") == 0) {
      return 5u;
    }
    XELOGW("MetalVRS: unknown XE_METAL_VRS='{}' (expected offscreen, "
           "foveated-wide, foveated, 1.5x, or half); disabling",
           v);
    return 0u;
  }();
  return s_mode;
}

bool IsVrsSupportedColorFormat(MTLPixelFormat fmt, bool allow_float32_filter) {
  switch (fmt) {
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatRGBA8Snorm:
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatRG11B10Float:
    case MTLPixelFormatR16Float:
    case MTLPixelFormatRG16Float:
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRG16Unorm:
    case MTLPixelFormatRG16Snorm:
    case MTLPixelFormatRGBA16Unorm:
    case MTLPixelFormatRGBA16Snorm:
      return true;
    case MTLPixelFormatR32Float:
    case MTLPixelFormatRG32Float:
    case MTLPixelFormatRGBA32Float:
      return allow_float32_filter;
    default:
      return false;
  }
}

}  // namespace

bool MetalRenderTargetCache::PerformAttachmentColorResolveClear(
    const void* command_buffer, uint32_t span_base, uint32_t row_length_used,
    uint32_t rows, uint32_t span_pitch, uint32_t base_tiles,
    uint32_t surface_pitch_tiles, uint32_t msaa_samples, bool is_64bpp,
    uint32_t source_x, uint32_t source_y, uint32_t width, uint32_t height,
    uint32_t clear_lo, uint32_t clear_hi) {
  static const bool s_enabled =
      ParseMetalEnvironmentFlag(std::getenv("XE_METAL_ATTACHMENT_CLEAR"), true);
  if (!s_enabled || !sample_edram_raster_enabled_ || !command_buffer ||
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
  static const bool s_attachment_clear_load = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_ATTACHMENT_CLEAR_LOAD"), true);
  static const bool s_lazy_clear_for_att = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_LAZY_CANONICAL_CLEAR"), true);
  static const bool s_skip_whole_pack_for_att = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RESOLVE_CLEAR_SKIP_PACK"), true);
  PendingClearLoad clear_load_val;
  const bool clear_load_exact =
      ComputeClearLoadValue(key, clear_lo, clear_hi, &clear_load_val);
  if (s_attachment_clear_load && s_lazy_clear_for_att &&
      s_skip_whole_pack_for_att && ClearLoadEnabled() && clear_load_exact &&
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
  static const bool s_attachment_clear_load = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_ATTACHMENT_CLEAR_LOAD"), true);
  static const bool s_lazy_clear_for_att = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_LAZY_CANONICAL_CLEAR"), true);
  static const bool s_skip_whole_pack_for_att = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RESOLVE_CLEAR_SKIP_PACK"), true);
  if (s_attachment_clear_load && s_lazy_clear_for_att &&
      s_skip_whole_pack_for_att && ClearLoadEnabled() &&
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
    for (uint32_t row = 0; row < rows; ++row) {
      const uint32_t start = span_base + row * span_pitch;
      canonical_authority_.MarkAttachment(attachment, start,
                                          start + row_length_used,
                                          ++canonical_authority_order_);
      SetTileClear(start, start + row_length_used, false, 0, 0);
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

void* MetalRenderTargetCache::EnsureResolveSnapshot(uint32_t dest_base,
                                                    uint32_t width,
                                                    uint32_t height,
                                                    uint64_t pixel_format,
                                                    bool full_overwrite) {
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
  // Other widths: the height later strips were seen to continue to.
  auto strips = snapshot_strip_heights_.find(key);
  if (strips != snapshot_strip_heights_.end() &&
      strips->second.first == width && strips->second.second > height) {
    height = strips->second.second;
  }
  const bool skip_initial_clear = full_overwrite && height == orig_height;
  return EnsureSnapshotTexture(key, width, height, pixel_format,
                               skip_initial_clear);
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
    uint32_t dest_base, uint32_t width, uint32_t height,
    uint64_t pixel_format) {
  // Default on; XE_METAL_SNAPSHOT_STRIPS=0 keeps every strip its own snapshot.
  static const bool s_enabled =
      ParseMetalEnvironmentFlag(std::getenv("XE_METAL_SNAPSHOT_STRIPS"), true);
  if (!s_enabled) {
    return;
  }
  const uint64_t format_bit =
      pixel_format == uint64_t(MTLPixelFormatR32Float) ? 1 : 0;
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
    const uint64_t row_bytes =
        uint64_t(snap.width) * SnapshotGuestBytesPerTexel(snap.pixel_format);
    if (dest_base <= snap_base || (dest_base - snap_base) % row_bytes) {
      continue;
    }
    const uint64_t row = (dest_base - snap_base) / row_bytes;
    if (row > snap.height || row + height <= snap.height) {
      continue;
    }
    const uint32_t full_height = uint32_t(row) + height;
    if (full_height > 2048) {
      return;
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
  if (!width || !height || !SnapshotComputeEnabled()) {
    return nullptr;
  }
  return EnsureSnapshotTexture(
      kRawDepthSnapshotKeyFlag | (uint64_t(base) << 1) | 1, width, height,
      uint64_t(MTLPixelFormatRGBA8Unorm));
}

void MetalRenderTargetCache::EndDirectColorResolve() {
  direct_color_source_ = nullptr;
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
  RenderTarget* render_target = nullptr;
  RenderTarget* const* used = last_update_used_render_targets();
  auto candidate_matches = [&](RenderTarget* candidate) {
    if (!candidate) {
      return false;
    }
    const RenderTargetKey& key = candidate->key();
    if (key.is_depth || key.base_tiles != base_tiles ||
        key.GetPitchTiles() != pitch_tiles ||
        uint32_t(key.msaa_samples) != msaa_samples ||
        key.Is64bpp() != is_64bpp ||
        !IsCanonicalColorFormatSupported(key.GetColorFormat())) {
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
      if (candidate_matches(candidate)) {
        render_target = candidate;
      }
    }
  }
  if (!render_target) {
    for (uint32_t slot = 1; slot <= xenos::kMaxColorRenderTargets; ++slot) {
      if (candidate_matches(used[slot])) {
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
  const bool ms = msaa_samples != uint32_t(xenos::MsaaSamples::k1X) &&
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
  direct_color_variant_ = variant;
  direct_color_rt_format_ = uint32_t(rt_color_format);
  if (std::getenv("XE_METAL_CANONICAL_SYNC_LOG")) {
    XELOGW("MetalCanonicalSync direct-resolve fmt={} msaa={} base={} pitch={} "
           "span=[{},+{}x{} step {}] src=({},{}) {}x{} (canonical not packed)",
           direct_color_rt_format_, msaa_samples, base_tiles, pitch_tiles,
           span_base, span_row_length, span_rows, span_pitch, source_x,
           source_y, width, height);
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
  if (!texture ||
      (ms && target->sample_count() != 2u && target->sample_count() != 4u)) {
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
  static const bool s_fused = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RESOLVE_FUSED"), true);
  if (!s_fused || !SnapshotComputeEnabled() || !sample_edram_raster_enabled_ ||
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
  if (storage_format == xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA) {
    storage_format = xenos::ColorRenderTargetFormat::k_8_8_8_8;
  }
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
  static const bool s_scaled_packed_color = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_SCALED_PACKED_COLOR"), true);
  const uint32_t snap_pack_1010102 =
      (s_scaled_packed_color && (sx > 1 || sy > 1) &&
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
    [compute setBytes:&direct_color_rt_format_
               length:sizeof(direct_color_rt_format_)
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

bool MetalRenderTargetCache::ResolveCanonicalDepthFused(
    const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
    uint32_t msaa_samples, uint32_t format, uint32_t source_x,
    uint32_t source_y, uint32_t sample_select, void* dest_snapshot,
    uint32_t dest_y_offset, uint32_t depth_pass_direction,
    void* destination_buffer, uint32_t width, uint32_t height,
    uint32_t dest_endian, const CanonicalScatterDest& scatter,
    ResolveForward* forward, bool fill_half_pixel_offset) {
  static const bool s_fused = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_RESOLVE_FUSED"), true);
  if (!s_fused || !SnapshotComputeEnabled() || !sample_edram_raster_enabled_ ||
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

// Resolve snapshots are written by a compute dispatch over the resolve
// rectangle (snapshot textures gain ShaderWrite) instead of a render pass
// that loads and stores the whole snapshot texture per resolve (Red Dead
// gameplay 27.2 -> 28.05 fps; 66 resolves/frame). Exact: corpus 40/40 0 px.
// XE_METAL_SNAPSHOT_COMPUTE=0 restores the render pass.
bool MetalRenderTargetCache::SnapshotComputeEnabled() {
  static const bool enabled = [] {
    const char* v = std::getenv("XE_METAL_SNAPSHOT_COMPUTE");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return enabled;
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
  return draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1;
}

void* MetalRenderTargetCache::EnsureSnapshotTexture(uint64_t snap_key,
                                                    uint32_t width,
                                                    uint32_t height,
                                                    uint64_t pixel_format,
                                                    bool skip_initial_clear) {
  // Key by (base, format): JC2 resolves color (BGRA8) and depth (R32F) to
  // the same guest base — a single-slot map destroyed/recreated the snapshot
  // EVERY resolve, and each new texture burned a bindless view slot until
  // the heap ran dry a few minutes into gameplay (black samples, then a
  // frozen present).
  auto it = resolve_snapshots_.find(snap_key);
  // EXACT-size reuse (2026-09-17, DOA5). The snapshot is served to fetches
  // that sample it with NORMALIZED coordinates, so its texture dimensions
  // are part of what the consumer sees: a 1024x608 resolve reusing a
  // 1280x720 snapshot ("large enough") placed the scene in the top-left 80%
  // x 84% of every fetch with stale generations around it — DOA5's fight
  // rendered inside a hard-edged box, and its 640x720 character-select
  // panel squeezed into the left half of the panel. A size change means a
  // new texture; the old one retires through the deferred list below.
  // XE_METAL_SNAPSHOT_LOOSE_REUSE=1 restores the "large enough" rule (A/B).
  static const bool s_loose_reuse = [] {
    const char* v = std::getenv("XE_METAL_SNAPSHOT_LOOSE_REUSE");
    return v && v[0] == '1';
  }();
  static const bool s_reuse_pool = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_SNAPSHOT_REUSE_POOL"), true);
  if (it != resolve_snapshots_.end() && it->second.texture &&
      it->second.pixel_format == pixel_format &&
      (s_loose_reuse ? (it->second.width >= width &&
                        it->second.height >= height)
                     : (it->second.width == width &&
                        it->second.height == height))) {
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
          spares[i] = SnapshotVariant{it->second.texture, it->second.view_2d,
                                      it->second.width, it->second.height,
                                      it->second.pixel_format};
        } else {
          spares.erase(spares.begin() + ptrdiff_t(i));
        }
        it->second.texture = hit.texture;
        it->second.view_2d = hit.view_2d;
        it->second.width = hit.width;
        it->second.height = hit.height;
        it->second.pixel_format = hit.pixel_format;
        return it->second.texture;
      }
    }
  }
  std::vector<SnapshotVariant> preserved_spares;
  if (it != resolve_snapshots_.end()) {
    preserved_spares = std::move(it->second.spares);
    if (it->second.texture) {
      if (s_reuse_pool) {
        preserved_spares.push_back(SnapshotVariant{
            it->second.texture, it->second.view_2d, it->second.width,
            it->second.height, it->second.pixel_format});
        it->second.texture = nullptr;
        it->second.view_2d = nullptr;
        const uint64_t host_pixels =
            uint64_t(width) * draw_resolution_scale_x() *
            uint64_t(height) * draw_resolution_scale_y();
        const size_t max_spares = host_pixels >= 2000000u ? 1u : 2u;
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
        }
      } else {
        if (snapshot_retire_callback_) {
          snapshot_retire_callback_(it->second.texture);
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
        it->second.texture = nullptr;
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
  if (SnapshotComputeEnabled() && !CompressSnapshotsEnabled()) {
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
  slot.width = width;
  slot.height = height;
  slot.pixel_format = pixel_format;
  slot.spares = std::move(preserved_spares);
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
    if (!expected_texture || it->second.texture != expected_texture) {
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
      // Immediate release: the caller runs only at the quiesced clear
      // boundary, where no submission can still be reading this texture.
      id<MTLTexture> snapshot = (__bridge_transfer id<MTLTexture>)it->second.texture;
      (void)snapshot;
    }
    if (it->second.view_2d) {
      id<MTLTexture> v2d = (__bridge_transfer id<MTLTexture>)it->second.view_2d;
      (void)v2d;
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
    }
    pair.second.spares.clear();
  }
  resolve_snapshots_.clear();
  return released;
}

void MetalRenderTargetCache::ResetForReplayRestore() {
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

bool MetalRenderTargetCache::IsEdramDepthCurrently1xOwner(
    uint32_t depth_base, uint32_t pitch_1x,
    xenos::DepthRenderTargetFormat depth_format) const {
  if (!sample_edram_enabled_ || depth_base >= xenos::kEdramTileCount) {
    return false;
  }
  const auto& st = canonical_authority_.tile(depth_base);
  const uint64_t owner_att =
      st.location == MetalEdramAuthorityTracker::Location::kAttachment
          ? st.authority_attachment
          : (st.location == MetalEdramAuthorityTracker::Location::kCanonical
                 ? st.clean_attachment
                 : 0u);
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
  const uint64_t owner_att =
      st.location == MetalEdramAuthorityTracker::Location::kAttachment
          ? st.authority_attachment
          : (st.location == MetalEdramAuthorityTracker::Location::kCanonical
                 ? st.clean_attachment
                 : 0u);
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
  const uint64_t owner_att =
      st.location == MetalEdramAuthorityTracker::Location::kAttachment
          ? st.authority_attachment
          : (st.location == MetalEdramAuthorityTracker::Location::kCanonical
                 ? st.clean_attachment
                 : 0u);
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

bool MetalRenderTargetCache::EnsureVrsPipelines() {
  if (vrs_resolve_color_cs_pipeline_ && vrs_expand_color_cs_pipeline_ &&
      vrs_expand_depth_fs_pipeline_ && vrs_expand_depth_dss_) {
    return true;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!device || ![device supportsRasterizationRateMapWithLayerCount:1]) {
    return false;
  }
  static const char* kVrsMsl = R"MSL(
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
  if (!vrs_library_) {
    MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
    opts.languageVersion = MTLLanguageVersion3_0;
    NSError* error = nil;
    id<MTLLibrary> lib =
        [device newLibraryWithSource:[NSString stringWithUTF8String:kVrsMsl]
                             options:opts
                               error:&error];
    if (!lib) {
      XELOGE("MetalVRS: library compile failed: {}",
             error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    vrs_library_ = (__bridge_retained void*)lib;
  }
  id<MTLLibrary> lib = (__bridge id<MTLLibrary>)vrs_library_;
  auto make_cs = [&](NSString* name, void*& slot) -> bool {
    if (slot) return true;
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    NSError* error = nil;
    id<MTLComputePipelineState> pso =
        fn ? [device newComputePipelineStateWithFunction:fn error:&error] : nil;
    if (!pso) {
      XELOGE("MetalVRS: compute PSO {} failed: {}", name.UTF8String,
             error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    slot = (__bridge_retained void*)pso;
    return true;
  };
  if (!make_cs(@"resolve_vrs_color_cs", vrs_resolve_color_cs_pipeline_) ||
      !make_cs(@"expand_vrs_color_cs", vrs_expand_color_cs_pipeline_)) {
    return false;
  }
  if (!vrs_expand_depth_fs_pipeline_) {
    MTLRenderPipelineDescriptor* desc =
        [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = [lib newFunctionWithName:@"expand_vrs_depth_vs"];
    desc.fragmentFunction = [lib newFunctionWithName:@"expand_vrs_depth_fs"];
    desc.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    desc.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    NSError* error = nil;
    id<MTLRenderPipelineState> pso =
        [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pso) {
      XELOGE("MetalVRS: depth expand PSO failed: {}",
             error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    vrs_expand_depth_fs_pipeline_ = (__bridge_retained void*)pso;
  }
  if (!vrs_expand_stencil_fs_pipeline_) {
    MTLRenderPipelineDescriptor* desc =
        [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = [lib newFunctionWithName:@"expand_vrs_depth_vs"];
    desc.fragmentFunction = [lib newFunctionWithName:@"expand_vrs_stencil_fs"];
    desc.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    desc.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    NSError* error = nil;
    id<MTLRenderPipelineState> pso =
        [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (pso) {
      vrs_expand_stencil_fs_pipeline_ = (__bridge_retained void*)pso;
    }
  }
  if (!vrs_expand_depth_dss_) {
    MTLDepthStencilDescriptor* dsd = [[MTLDepthStencilDescriptor alloc] init];
    dsd.depthCompareFunction = MTLCompareFunctionAlways;
    dsd.depthWriteEnabled = YES;
    id<MTLDepthStencilState> dss =
        [device newDepthStencilStateWithDescriptor:dsd];
    if (!dss) {
      return false;
    }
    vrs_expand_depth_dss_ = (__bridge_retained void*)dss;
  }
  return true;
}

const MetalRenderTargetCache::VrsMapEntry*
MetalRenderTargetCache::GetOrCreateVrsMap(uint32_t logical_w,
                                          uint32_t logical_h, uint32_t mode) {
  if (!logical_w || !logical_h || mode == 0u) {
    return nullptr;
  }
  const uint64_t key = (uint64_t(mode) << 40u) | (uint64_t(logical_w) << 20u) |
                       uint64_t(logical_h);
  auto it = vrs_map_cache_.find(key);
  if (it != vrs_map_cache_.end()) {
    return &it->second;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!device || ![device supportsRasterizationRateMapWithLayerCount:1]) {
    return nullptr;
  }
  MTLRasterizationRateMapDescriptor* desc =
      [[MTLRasterizationRateMapDescriptor alloc] init];
  desc.screenSize = MTLSizeMake(logical_w, logical_h, 1);
  // Build horizontal & vertical rate grids. For foveated modes on EDRAM-padded
  // attachments (where logical_h can be 2048-4096 rows while the visible 16:9
  // frame occupies the top active_h rows), align the vertical fovea to the
  // visible frame [0, active_h) so the screen center stays 100% full 2x!
  std::vector<float> horiz;
  std::vector<float> vert;
  auto fill_foveated = [&](float lo, float hi) {
    const uint32_t h_samples = (lo < 0.2f) ? 6u : 4u;
    const uint32_t active_h = std::min<uint32_t>(
        logical_h, std::max<uint32_t>(720u * draw_resolution_scale_y(),
                                      (logical_w * 9u + 15u) / 16u));
    // Vertical predicated-tiling strips (e.g. USF4 560x720 -> 1120x1440) are
    // narrower than tall: use uniform horizontal rate so adjacent strips have
    // zero center-screen seam, while still foveating vertically!
    if (logical_w < active_h) {
      horiz = {(lo < 0.2f) ? 0.85f : 0.75f};
    } else {
      horiz.assign(h_samples, 1.0f);
      horiz.front() = 0.5f;
      horiz.back() = 0.5f;
    }
    const uint32_t v_samples = (logical_h > active_h) ? 24u : h_samples;
    vert.resize(v_samples);
    for (uint32_t i = 0; i < v_samples; ++i) {
      const float y_mid =
          (float(i) + 0.5f) * (float(logical_h) / float(v_samples));
      const float v = y_mid / float(active_h);
      vert[i] = (v >= lo && v <= hi) ? 1.0f : 0.5f;
    }
  };
  switch (mode) {
    case 1u:  // offscreen: 0.5x uniform (1x physical inside 2x logical)
    case 5u:  // half: 0.5x uniform
      horiz = {0.5f};
      vert = {0.5f};
      break;
    case 2u:  // foveated-wide: center 67%x67% full 2x, 16.5% borders 1x
      fill_foveated(1.0f / 6.0f, 5.0f / 6.0f);
      break;
    case 3u:  // foveated: center 50%x50% full 2x, 25% borders 1x
      fill_foveated(0.25f, 0.75f);
      break;
    case 4u:  // 1.5x: 0.75x uniform (1920x1080 physical inside 2560x1440)
      horiz = {0.75f};
      vert = {0.75f};
      break;
    default:
      return nullptr;
  }
  MTLRasterizationRateLayerDescriptor* layer =
      [[MTLRasterizationRateLayerDescriptor alloc]
          initWithSampleCount:MTLSizeMake(horiz.size(), vert.size(), 0)
                   horizontal:horiz.data()
                     vertical:vert.data()];
  [desc setLayer:layer atIndex:0];
  id<MTLRasterizationRateMap> rate_map =
      [device newRasterizationRateMapWithDescriptor:desc];
  if (!rate_map) {
    XELOGW("MetalVRS: newRasterizationRateMapWithDescriptor failed ({}x{} m={})",
           logical_w, logical_h, mode);
    return nullptr;
  }
  const MTLSizeAndAlign psize = rate_map.parameterBufferSizeAndAlign;
  id<MTLBuffer> param_buf =
      [device newBufferWithLength:std::max<NSUInteger>(psize.size, 64u)
                          options:MTLResourceStorageModeShared];
  if (!param_buf) {
    return nullptr;
  }
  [rate_map copyParameterDataToBuffer:param_buf offset:0];
  const MTLSize phys = [rate_map physicalSizeForLayer:0];
  VrsMapEntry entry;
  entry.rate_map = (__bridge_retained void*)rate_map;
  entry.param_buffer = (__bridge_retained void*)param_buf;
  entry.phys_w = uint32_t(phys.width);
  entry.phys_h = uint32_t(phys.height);
  XELOGI("MetalVRS: created rate map mode={} logical={}x{} -> physical={}x{}",
         mode, logical_w, logical_h, entry.phys_w, entry.phys_h);
  auto [inserted, _] = vrs_map_cache_.emplace(key, entry);
  return &inserted->second;
}

bool MetalRenderTargetCache::ExpandVrsRenderTarget(
    const void* command_buffer, RenderTarget* render_target) {
  if (!render_target) {
    return true;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  if (!target->active_vrs_map()) {
    return true;
  }
  id<MTLCommandBuffer> command = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLTexture> tex = (__bridge id<MTLTexture>)target->texture();
  id<MTLBuffer> vrs_params = (__bridge id<MTLBuffer>)target->active_vrs_params();
  const uint32_t logical_w = target->vrs_logical_width();
  const uint32_t logical_h = target->vrs_logical_height();
  target->clear_active_vrs();
  if (!command || !tex || !vrs_params || tex.sampleCount != 1 || !logical_w ||
      !logical_h || !EnsureVrsPipelines()) {
    return false;
  }
  const uint32_t w = std::min<uint32_t>(logical_w, uint32_t(tex.width));
  const uint32_t h = std::min<uint32_t>(logical_h, uint32_t(tex.height));
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  static uint64_t s_expand_count = 0;
  ++s_expand_count;
  if ((s_expand_count & (s_expand_count - 1u)) == 0u) {
    XELOGI("MetalVRS: expand #{} {} {}x{} (depth={})", s_expand_count,
           target->key().GetDebugName(), w, h, target->key().is_depth);
  }
  auto get_scratch = [&](MTLPixelFormat fmt, uint32_t sw, uint32_t sh,
                         MTLTextureUsage usage) -> id<MTLTexture> {
    const uint64_t skey = (uint64_t(fmt) << 36u) | (uint64_t(sw) << 18u) |
                          uint64_t(sh) |
                          ((usage & MTLTextureUsageRenderTarget) ? (1ull << 62)
                                                                 : 0ull);
    auto sit = vrs_expand_scratch_textures_.find(skey);
    if (sit != vrs_expand_scratch_textures_.end()) {
      return (__bridge id<MTLTexture>)sit->second;
    }
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                           width:sw
                                                          height:sh
                                                       mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    id<MTLTexture> s = [device newTextureWithDescriptor:td];
    if (s) {
      s.label = @"rtcache:vrs-expand-scratch";
      vrs_expand_scratch_textures_.emplace(skey, (__bridge_retained void*)s);
    }
    return s;
  };
  if (!target->key().is_depth) {
    id<MTLTexture> scratch =
        get_scratch(tex.pixelFormat, w, h, MTLTextureUsageShaderWrite);
    if (!scratch) {
      return false;
    }
    struct VrsResolveParams {
      uint32_t src_x, src_y, dst_x, dst_y, w, h, logical_w, logical_h;
    } vp{0u, 0u, 0u, 0u, w, h, logical_w, logical_h};
    id<MTLComputePipelineState> cs =
        (__bridge id<MTLComputePipelineState>)vrs_expand_color_cs_pipeline_;
    id<MTLComputeCommandEncoder> compute = [command computeCommandEncoder];
    compute.label = @"rtcache:vrs-expand-color-cs";
    [compute setComputePipelineState:cs];
    [compute setTexture:scratch atIndex:0];
    [compute setTexture:tex atIndex:1];
    [compute setBuffer:vrs_params offset:0 atIndex:0];
    [compute setBytes:&vp length:sizeof(vp) atIndex:1];
    const NSUInteger tw = cs.threadExecutionWidth;
    const NSUInteger th =
        std::max<NSUInteger>(1, cs.maxTotalThreadsPerThreadgroup / tw);
    [compute dispatchThreads:MTLSizeMake(w, h, 1)
        threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    [compute endEncoding];
    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    blit.label = @"rtcache:vrs-expand-color-blit";
    [blit copyFromTexture:scratch
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, 1)
                toTexture:tex
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    return true;
  }
  // Depth (+ stencil) expansion via fullscreen render pass into scratch.
  id<MTLTexture> scratch =
      get_scratch(tex.pixelFormat, w, h, MTLTextureUsageRenderTarget);
  if (!scratch) {
    return false;
  }
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  pass.depthAttachment.texture = scratch;
  pass.depthAttachment.loadAction = MTLLoadActionDontCare;
  pass.depthAttachment.storeAction = MTLStoreActionStore;
  pass.stencilAttachment.texture = scratch;
  pass.stencilAttachment.loadAction = MTLLoadActionClear;
  pass.stencilAttachment.clearStencil = 0;
  pass.stencilAttachment.storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc =
      [command renderCommandEncoderWithDescriptor:pass];
  enc.label = @"rtcache:vrs-expand-depth";
  const uint32_t logical_size[2] = {logical_w, logical_h};
  [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                  vrs_expand_depth_fs_pipeline_];
  [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                vrs_expand_depth_dss_];
  [enc setFragmentTexture:tex atIndex:0];
  [enc setFragmentBuffer:vrs_params offset:0 atIndex:0];
  [enc setFragmentBytes:logical_size length:sizeof(logical_size) atIndex:1];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  if (tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
      vrs_expand_stencil_fs_pipeline_) {
    EnsureStencilBitStates();
    id<MTLTexture> stencil_view =
        [tex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    if (stencil_view && stencil_bit_states_[0]) {
      [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      vrs_expand_stencil_fs_pipeline_];
      [enc setFragmentTexture:stencil_view atIndex:0];
      [enc setFragmentBuffer:vrs_params offset:0 atIndex:0];
      for (uint32_t bit = 0; bit < 8; ++bit) {
        const uint32_t sp[4] = {logical_w, logical_h, bit, 0u};
        [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                      stencil_bit_states_[bit]];
        [enc setStencilReferenceValue:(1u << bit)];
        [enc setFragmentBytes:sp length:sizeof(sp) atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle
                vertexStart:0
                vertexCount:3];
      }
    }
  }
  [enc endEncoding];
  id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
  blit.label = @"rtcache:vrs-expand-depth-blit";
  [blit copyFromTexture:scratch
            sourceSlice:0
            sourceLevel:0
           sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(w, h, 1)
              toTexture:tex
       destinationSlice:0
       destinationLevel:0
      destinationOrigin:MTLOriginMake(0, 0, 0)];
  [blit endEncoding];
  return true;
}

void MetalRenderTargetCache::PrepareRenderPassVrs(
    const void* command_buffer, void* pass_descriptor,
    uint32_t bound_color_mask, bool has_depth, uint32_t pass_min_width,
    uint32_t pass_min_height, uint32_t raster_sample_count, bool scratch_only,
    bool has_inpass_mat, void (*before_encode)(void*),
    void* before_encode_ctx, uint32_t active_overwrite_color_mask) {
  const uint32_t mode = ParseMetalVrsMode();
  if (mode == 0u || !pass_descriptor) {
    return;
  }
  MTLRenderPassDescriptor* pass =
      (__bridge MTLRenderPassDescriptor*)pass_descriptor;
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  MetalRenderTarget* bound_rts[5] = {};
  bool bound_loaded[5] = {};
  uint32_t bound_count = 0;
  if (has_depth && accumulated[0]) {
    bound_rts[0] = static_cast<MetalRenderTarget*>(accumulated[0]);
    bound_loaded[0] = (pass.depthAttachment.texture &&
                       pass.depthAttachment.loadAction == MTLLoadActionLoad) ||
                      (pass.stencilAttachment.texture &&
                       pass.stencilAttachment.loadAction == MTLLoadActionLoad);
    ++bound_count;
  }
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    if ((bound_color_mask & (1u << i)) && accumulated[1u + i]) {
      bound_rts[1u + i] = static_cast<MetalRenderTarget*>(accumulated[1u + i]);
      bound_loaded[1u + i] =
          pass.colorAttachments[i].texture &&
          pass.colorAttachments[i].loadAction == MTLLoadActionLoad;
      ++bound_count;
    }
  }
  if (!bound_count) {
    return;
  }
  bool drained = false;
  auto ensure_drained = [&]() {
    if (!drained && before_encode) {
      before_encode(before_encode_ctx);
      drained = true;
    }
  };
  auto fallback_linear = [&]() {
    for (uint32_t s = 0; s < 5; ++s) {
      if (!bound_rts[s]) continue;
      if (bound_loaded[s]) {
        if (bound_rts[s]->active_vrs_map()) {
          ensure_drained();
          ExpandVrsRenderTarget(command_buffer, bound_rts[s]);
        }
      } else {
        bound_rts[s]->clear_active_vrs();
      }
    }
  };
  for (const auto& pm : pending_in_pass_mat_) {
    if (!pm.valid) continue;
    has_inpass_mat = true;
    if (pm.is_direct) {
      RenderTarget* src_rt = FindCanonicalAttachment(pm.src_attachment);
      if (src_rt && static_cast<MetalRenderTarget*>(src_rt)->active_vrs_map()) {
        ensure_drained();
        ExpandVrsRenderTarget(command_buffer, src_rt);
      }
    }
  }
  const uint32_t sx = draw_resolution_scale_x();
  const uint32_t sy = draw_resolution_scale_y();
  if (scratch_only || has_inpass_mat || raster_sample_count != 1u ||
      (sx < 2u && sy < 2u) || pass_min_width < 128u || pass_min_height < 128u) {
    fallback_linear();
    return;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  const bool allow_f32_filter = device && device.supports32BitFloatFiltering;
  // Verify every bound color texture format can be sampled + expanded safely.
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    if (!bound_rts[1u + i]) continue;
    id<MTLTexture> tex = (__bridge id<MTLTexture>)bound_rts[1u + i]->texture();
    if (!tex || !IsVrsSupportedColorFormat(tex.pixelFormat, allow_f32_filter)) {
      fallback_linear();
      return;
    }
  }
  // Check whether any bound attachment loads existing content.
  bool any_loaded = false;
  bool all_loaded_same_vrs = true;
  void* common_map = nullptr;
  void* common_params = nullptr;
  uint32_t common_w = 0;
  uint32_t common_h = 0;
  for (uint32_t s = 0; s < 5; ++s) {
    if (!bound_rts[s] || !bound_loaded[s]) continue;
    any_loaded = true;
    void* m = bound_rts[s]->active_vrs_map();
    if (!m || bound_rts[s]->vrs_logical_width() != pass_min_width ||
        bound_rts[s]->vrs_logical_height() != pass_min_height) {
      all_loaded_same_vrs = false;
      break;
    }
    if (!common_map) {
      common_map = m;
      common_params = bound_rts[s]->active_vrs_params();
      common_w = bound_rts[s]->vrs_logical_width();
      common_h = bound_rts[s]->vrs_logical_height();
    } else if (common_map != m) {
      all_loaded_same_vrs = false;
      break;
    }
  }
  if (any_loaded) {
    if (all_loaded_same_vrs && common_map) {
      // Seamlessly continue the existing VRS pass (e.g. transparencies/HUD).
      pass.rasterizationRateMap =
          (__bridge id<MTLRasterizationRateMap>)common_map;
      for (uint32_t s = 0; s < 5; ++s) {
        if (bound_rts[s]) {
          bound_rts[s]->set_active_vrs(common_map, common_params, common_w,
                                       common_h);
        }
      }
      return;
    }
    // Color-only post-FX passes (bloom/blur/DoF/tonemap) often start with a
    // full-16:9 opaque quad on an EDRAM-padded texture (so default Load-skip
    // kept MTLLoadActionLoad because quad height < EDRAM padding height).
    // When VRS wants this pass and every loaded color target is overwritten by
    // that quad, promote to MTLLoadActionDontCare and enter VRS cleanly!
    const uint32_t guest_w_chk = pass_min_width / std::max<uint32_t>(sx, 1u);
    const bool want_vrs_chk =
        (mode == 1u) ? (!has_depth && guest_w_chk <= 640u && guest_w_chk >= 160u)
                     : (guest_w_chk >= 320u);
    if (!has_depth && want_vrs_chk && active_overwrite_color_mask) {
      bool all_overwritten = true;
      for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
        if (bound_rts[1u + i] && bound_loaded[1u + i] &&
            !(active_overwrite_color_mask & (1u << i))) {
          all_overwritten = false;
          break;
        }
      }
      if (all_overwritten) {
        for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
          if (bound_rts[1u + i] && bound_loaded[1u + i]) {
            pass.colorAttachments[i].loadAction = MTLLoadActionDontCare;
            bound_loaded[1u + i] = false;
          }
        }
        any_loaded = false;
      }
    }
    if (any_loaded) {
      fallback_linear();
      return;
    }
  }
  // Fresh pass (all bound attachments Clear or DontCare): decide if mode wants
  // VRS on this pass.
  const uint32_t guest_w = pass_min_width / std::max<uint32_t>(sx, 1u);
  bool want_vrs = false;
  if (mode == 1u) {
    // offscreen ("Smart 2x"): color-only offscreen post-FX passes <= 640px wide
    // (half/quarter-res bloom/blur/DoF), keeping main 3D & HUD 100% native 2x.
    want_vrs = !has_depth && guest_w <= 640u && guest_w >= 160u;
  } else {
    // foveated-wide / foveated / 1.5x / half: apply to all >= 320px guest passes.
    want_vrs = guest_w >= 320u;
  }
  if (!want_vrs) {
    fallback_linear();
    return;
  }
  const VrsMapEntry* entry =
      GetOrCreateVrsMap(pass_min_width, pass_min_height, mode);
  if (!entry || !entry->rate_map || !entry->param_buffer) {
    fallback_linear();
    return;
  }
  // Metal requires every attachment to be at least physicalSizeForLayer:0.
  for (uint32_t s = 0; s < 5; ++s) {
    if (!bound_rts[s]) continue;
    id<MTLTexture> tex = (__bridge id<MTLTexture>)bound_rts[s]->texture();
    if (!tex || tex.width < entry->phys_w || tex.height < entry->phys_h) {
      fallback_linear();
      return;
    }
  }
  pass.rasterizationRateMap =
      (__bridge id<MTLRasterizationRateMap>)entry->rate_map;
  for (uint32_t s = 0; s < 5; ++s) {
    if (bound_rts[s]) {
      bound_rts[s]->set_active_vrs(entry->rate_map, entry->param_buffer,
                                   pass_min_width, pass_min_height);
    }
  }
  static uint64_t s_vrs_passes = 0;
  ++s_vrs_passes;
  if ((s_vrs_passes & (s_vrs_passes - 1u)) == 0u) {
    XELOGI("MetalVRS: pass #{} mode={} {}x{} -> phys={}x{} depth={} cmask={:X}",
           s_vrs_passes, mode, pass_min_width, pass_min_height, entry->phys_w,
           entry->phys_h, has_depth, bound_color_mask);
  }
}

void MetalRenderTargetCache::ClearCache() {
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

void* MetalRenderTargetCache::GetResolveSnapshot(uint32_t dest_base) const {
  // Composite key: base<<1 | is_r32f. Callers (present, RT-as-texture
  // bridge) want the COLOR snapshot; fall back to depth only if that's all
  // there is.
  auto it = resolve_snapshots_.find(uint64_t(dest_base) << 1);
  if (it != resolve_snapshots_.end() && it->second.texture) {
    return it->second.texture;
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
  static const bool s_match_format = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_STRIP_PARENT_FORMAT"), true);
  static const bool s_match_geometry = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_STRIP_PARENT_GEOMETRY"), true);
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
    // Rows are 8 guest bytes per texel for the 64 bpp formats. With 4
    // assumed for those, Gears of War's 1280x208 RGBA16F strip (the bottom
    // of its 1280x720 scene copy, written right after the 1280x512 one) was
    // not found inside its parent, became its own snapshot, and a 2x fetch
    // of the whole copy showed stale rows below 512.
    metal::StripParentCandidate candidate{
        snap_base, snap.width, snap.height, snap.pixel_format,
        SnapshotGuestBytesPerTexel(snap.pixel_format)};
    uint32_t strip_y = 0;
    if (!metal::StripParentMatches(candidate, dest_base, pixel_format,
                                   strip_width, strip_height, s_match_format,
                                   s_match_geometry, &strip_y)) {
      continue;
    }
    if (!s_match_geometry) {
      if (y_offset_out) {
        *y_offset_out = strip_y;
      }
      return snap.texture;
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
  if (canonical_materialize_pipeline_ && canonical_pack_pipeline_ &&
      canonical_materialize64_pipeline_ && canonical_pack64_pipeline_ &&
      canonical_materialize_raw_pipeline_ && canonical_pack_raw_pipeline_ &&
      canonical_materialize64_raw_pipeline_ &&
      canonical_pack64_raw_pipeline_) {
    return true;
  }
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
  id<MTLLibrary> lib = (__bridge id<MTLLibrary>)canonical_materialize_library_;
  NSError* err = nil;
  id<MTLComputePipelineState> pso = [device
      newComputePipelineStateWithFunction:
          [lib newFunctionWithName:@"materialize_color_range"]
                                    error:&err];
  id<MTLComputePipelineState> pack = [device
      newComputePipelineStateWithFunction:
          [lib newFunctionWithName:@"pack_color_range"]
                                    error:&err];
  id<MTLComputePipelineState> pso64 = [device
      newComputePipelineStateWithFunction:
          [lib newFunctionWithName:@"materialize_color64_range"]
                                    error:&err];
  id<MTLComputePipelineState> pack64 = [device
      newComputePipelineStateWithFunction:
          [lib newFunctionWithName:@"pack_color64_range"]
                                    error:&err];
  id<MTLComputePipelineState> pso_raw = [device
      newComputePipelineStateWithFunction:
          [lib newFunctionWithName:@"materialize_color_raw_range"]
                                    error:&err];
  id<MTLComputePipelineState> pack_raw = [device
      newComputePipelineStateWithFunction:
          [lib newFunctionWithName:@"pack_color_raw_range"]
                                    error:&err];
  id<MTLComputePipelineState> pso64_raw = [device
      newComputePipelineStateWithFunction:
          [lib newFunctionWithName:@"materialize_color64_raw_range"]
                                    error:&err];
  id<MTLComputePipelineState> pack64_raw = [device
      newComputePipelineStateWithFunction:
          [lib newFunctionWithName:@"pack_color64_raw_range"]
                                    error:&err];
  if (!pso || !pack || !pso64 || !pack64 || !pso_raw || !pack_raw ||
      !pso64_raw || !pack64_raw) {
    XELOGE("MetalRenderTargetCache: canonical materialize/pack pipeline "
           "failed: {}",
           err ? err.localizedDescription.UTF8String : "?");
    return false;
  }
  canonical_materialize_pipeline_ = (__bridge_retained void*)pso;
  canonical_pack_pipeline_ = (__bridge_retained void*)pack;
  canonical_materialize64_pipeline_ = (__bridge_retained void*)pso64;
  canonical_pack64_pipeline_ = (__bridge_retained void*)pack64;
  canonical_materialize_raw_pipeline_ = (__bridge_retained void*)pso_raw;
  canonical_pack_raw_pipeline_ = (__bridge_retained void*)pack_raw;
  canonical_materialize64_raw_pipeline_ =
      (__bridge_retained void*)pso64_raw;
  canonical_pack64_raw_pipeline_ = (__bridge_retained void*)pack64_raw;
  return true;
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
  const uint64_t key =
      uint64_t(sync_pixel_format) |
      (uint64_t(render_target->sample_count()) << 32u) |
      (uint64_t(raw_view) << 62u) | (uint64_t(is_64bpp) << 63u);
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
      [library newFunctionWithName:materialize_name];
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
  void*& pack_pipeline =
      raw_view
          ? (is_64bpp ? canonical_color64_raw_msaa_pack_pipeline_
                      : canonical_color_raw_msaa_pack_pipeline_)
          : (is_64bpp ? canonical_color64_msaa_pack_pipeline_
                      : canonical_color_msaa_pack_pipeline_);
  if (!pack_pipeline) {
    NSString* pack_name = raw_view
                              ? (is_64bpp ? @"pack_color64_raw_ms_range"
                                          : @"pack_color_raw_ms_range")
                              : (is_64bpp ? @"pack_color64_ms_range"
                                          : @"pack_color_ms_range");
    if (MsaaPackPerPixel()) {
      pack_name = [pack_name stringByAppendingString:@"_px"];
    }
    id<MTLComputePipelineState> pack = [device
        newComputePipelineStateWithFunction:[library
                                                newFunctionWithName:pack_name]
                                      error:&error];
    if (!pack) {
      XELOGE("MetalRenderTargetCache: canonical color MSAA pack pipeline "
             "failed: {}",
             error ? error.localizedDescription.UTF8String : "?");
      return nullptr;
    }
    pack_pipeline = (__bridge_retained void*)pack;
  }
  void* retained = (__bridge_retained void*)materialize;
  canonical_color_msaa_materialize_pipelines_.emplace(key, retained);
  return retained;
}

bool MetalRenderTargetCache::EncodeCanonicalColorMaterialize(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_buffer ||
      !render_target || render_target->key().is_depth ||
      (render_target->key().msaa_samples != xenos::MsaaSamples::k1X &&
       static_cast<MetalRenderTarget*>(render_target)->msaa_texture() !=
           nullptr) ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  const xenos::ColorRenderTargetFormat color_format =
      target->key().GetColorFormat();
  uint32_t format = uint32_t(color_format);
  if (!IsCanonicalColorFormatSupported(color_format)) {
    return false;
  }
  if (!(((__bridge id<MTLTexture>)target->texture()).usage &
        MTLTextureUsageShaderWrite)) {
    return EncodeCanonicalColorFragmentMaterialize(command_buffer,
                                                   render_target, start_tiles,
                                                   end_tiles);
  }
  if (start_tiles <= target->key().base_tiles &&
      end_tiles > target->key().base_tiles) {
    target->set_half_pixel_offset_fill_axes(0);
  }
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLTexture> texture = GetCanonicalColorSyncTexture(
      (__bridge id<MTLTexture>)target->texture(), color_format);
  if (!texture) {
    return false;
  }
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  const bool raw_view = IsCanonicalColorRawViewFormat(color_format);
  const bool is_64bpp = target->key().Is64bpp();
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)(
          raw_view ? (is_64bpp ? canonical_materialize64_raw_pipeline_
                               : canonical_materialize_raw_pipeline_)
                   : (is_64bpp ? canonical_materialize64_pipeline_
                               : canonical_materialize_pipeline_));
  EdramSurfaceParams params{
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), 0u,
      uint32_t(target->key().Is64bpp()),
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } range{start_tiles, end_tiles};
  id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
  encoder.label = raw_view
                      ? (is_64bpp
                             ? @"rtcache:canonical-color64-raw-materialize-range"
                             : @"rtcache:canonical-color-raw-materialize-range")
                      : (is_64bpp
                             ? @"rtcache:canonical-color64-materialize-range"
                             : @"rtcache:canonical-color-materialize-range");
  [encoder setComputePipelineState:pipeline];
  [encoder setBuffer:canonical offset:0 atIndex:0];
  [encoder setTexture:texture atIndex:0];
  [encoder setBytes:&params length:sizeof(params) atIndex:1];
  [encoder setBytes:&format length:sizeof(format) atIndex:2];
  [encoder setBytes:&range length:sizeof(range) atIndex:3];
  NSUInteger tw = pipeline.threadExecutionWidth;
  NSUInteger th = pipeline.maxTotalThreadsPerThreadgroup / tw;
  NSUInteger work_height = GetCanonicalRangeTextureHeight(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, end_tiles,
      texture.height, draw_resolution_scale_y());
  if (!work_height) {
    [encoder endEncoding];
    return false;
  }
  const uint32_t row_start = uint32_t(GetCanonicalRangeTextureRowStart(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, work_height,
      texture.height, draw_resolution_scale_y()));
  [encoder setBytes:&row_start length:sizeof(row_start) atIndex:7];
  [encoder dispatchThreads:MTLSizeMake(texture.width, work_height - row_start, 1)
      threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
  [encoder endEncoding];
  return true;
}

bool MetalRenderTargetCache::EncodeCanonicalColorPack(
    const void* command_buffer, RenderTarget* render_target,
    uint32_t start_tiles, uint32_t end_tiles) {
  if (!sample_edram_enabled_ || !canonical_edram_ || !command_buffer ||
      !render_target || render_target->key().is_depth ||
      (render_target->key().msaa_samples != xenos::MsaaSamples::k1X &&
       static_cast<MetalRenderTarget*>(render_target)->msaa_texture() !=
           nullptr) ||
      !EnsureCanonicalMaterializePipeline()) {
    return false;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  const xenos::ColorRenderTargetFormat color_format =
      target->key().GetColorFormat();
  uint32_t format = uint32_t(color_format);
  if (!IsCanonicalColorFormatSupported(color_format)) {
    return false;
  }
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLTexture> texture = GetCanonicalColorSyncTexture(
      (__bridge id<MTLTexture>)target->texture(), color_format);
  if (!texture) {
    return false;
  }
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  const bool raw_view = IsCanonicalColorRawViewFormat(color_format);
  const bool is_64bpp = target->key().Is64bpp();
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)(
          raw_view ? (is_64bpp ? canonical_pack64_raw_pipeline_
                               : canonical_pack_raw_pipeline_)
                   : (is_64bpp ? canonical_pack64_pipeline_
                               : canonical_pack_pipeline_));
  EdramSurfaceParams params{
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), 0u,
      uint32_t(target->key().Is64bpp()),
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } range{start_tiles, end_tiles};
  id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
  encoder.label = raw_view
                      ? (is_64bpp
                             ? @"rtcache:canonical-color64-raw-pack-range"
                             : @"rtcache:canonical-color-raw-pack-range")
                      : (is_64bpp ? @"rtcache:canonical-color64-pack-range"
                                  : @"rtcache:canonical-color-pack-range");
  [encoder setComputePipelineState:pipeline];
  [encoder setTexture:texture atIndex:0];
  [encoder setBuffer:canonical offset:0 atIndex:0];
  [encoder setBytes:&params length:sizeof(params) atIndex:1];
  [encoder setBytes:&format length:sizeof(format) atIndex:2];
  [encoder setBytes:&range length:sizeof(range) atIndex:3];
  NSUInteger tw = pipeline.threadExecutionWidth;
  NSUInteger th = pipeline.maxTotalThreadsPerThreadgroup / tw;
  NSUInteger work_height = GetCanonicalRangeTextureHeight(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, end_tiles,
      texture.height, draw_resolution_scale_y());
  if (!work_height) {
    [encoder endEncoding];
    return false;
  }
  const uint32_t row_start = uint32_t(GetCanonicalRangeTextureRowStart(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, work_height,
      texture.height, draw_resolution_scale_y()));
  const uint32_t fill_axes =
      (PackFillHpoEnabled() &&
       (draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1))
          ? target->half_pixel_offset_fill_axes()
          : 0u;
  [encoder setBytes:&row_start length:sizeof(row_start) atIndex:7];
  [encoder setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
  [encoder dispatchThreads:MTLSizeMake(texture.width, work_height - row_start, 1)
      threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
  [encoder endEncoding];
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
  if (IsCanonicalColorRawViewFormat(color_format) ||
      (target->key().msaa_samples != xenos::MsaaSamples::k1X &&
       target->msaa_texture() != nullptr)) {
    return false;
  }
  id<MTLTexture> texture = (__bridge id<MTLTexture>)target->texture();
  const bool is_64bpp = target->key().Is64bpp();
  const uint64_t key = uint64_t(texture.pixelFormat) | (uint64_t(1) << 32u) |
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
    descriptor.fragmentFunction = [library
        newFunctionWithName:is_64bpp ? @"materialize_color64_ms_range_fs"
                                     : @"materialize_color_ms_range_fs"];
    descriptor.colorAttachments[0].pixelFormat = texture.pixelFormat;
    descriptor.rasterSampleCount = 1;
    NSError* error = nil;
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
  const uint32_t msaa = uint32_t(target->key().msaa_samples);
  EdramSurfaceParams params{
      target->key().base_tiles, target->key().GetPitchTiles(), msaa, 0u,
      uint32_t(is_64bpp),
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } range{start_tiles, end_tiles};
  NSUInteger work_height = GetCanonicalRangeTextureHeight(
      target->key().base_tiles, target->key().GetPitchTiles(), msaa,
      start_tiles, end_tiles, texture.height, draw_resolution_scale_y());
  if (!work_height) {
    return false;
  }
  const NSUInteger row_start = GetCanonicalRangeTextureRowStart(
      target->key().base_tiles, target->key().GetPitchTiles(), msaa,
      start_tiles, work_height, texture.height, draw_resolution_scale_y());
  const bool tight_pass = MaterializeTightPassEnabled();
  const bool full_cover =
      tight_pass &&
      CanonicalRangeCoversWorkArea(target->key().base_tiles,
                                   target->key().GetPitchTiles(), msaa,
                                   start_tiles, end_tiles, work_height,
                                   texture.height, draw_resolution_scale_y());
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  if (tight_pass) {
    pass.renderTargetWidth = texture.width;
    pass.renderTargetHeight = work_height;
  }
  pass.colorAttachments[0].texture = texture;
  pass.colorAttachments[0].loadAction =
      full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> encoder =
      [command renderCommandEncoderWithDescriptor:pass];
  encoder.label = is_64bpp ? @"rtcache:canonical-color64-materialize-range-fs"
                           : @"rtcache:canonical-color-materialize-range-fs";
  [encoder setScissorRect:MTLScissorRect{0, row_start, texture.width,
                                         work_height - row_start}];
  [encoder setRenderPipelineState:pipeline];
  [encoder setFragmentBuffer:canonical offset:0 atIndex:0];
  [encoder setFragmentBytes:&params length:sizeof(params) atIndex:1];
  [encoder setFragmentBytes:&format length:sizeof(format) atIndex:2];
  [encoder setFragmentBytes:&range length:sizeof(range) atIndex:3];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [encoder endEncoding];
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
  EdramSurfaceParams params{
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), 0u,
      uint32_t(target->key().Is64bpp()),
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } range{start_tiles, end_tiles};
  NSUInteger work_height = GetCanonicalRangeTextureHeight(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, end_tiles,
      texture.height, draw_resolution_scale_y());
  if (!work_height) {
    return false;
  }
  const NSUInteger row_start = GetCanonicalRangeTextureRowStart(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, work_height,
      texture.height, draw_resolution_scale_y());
  const bool tight_pass = MaterializeTightPassEnabled();
  const bool full_cover =
      tight_pass &&
      CanonicalRangeCoversWorkArea(target->key().base_tiles,
                                   target->key().GetPitchTiles(),
                                   uint32_t(target->key().msaa_samples),
                                   start_tiles, end_tiles, work_height,
                                   texture.height, draw_resolution_scale_y());
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  if (tight_pass) {
    pass.renderTargetWidth = texture.width;
    pass.renderTargetHeight = work_height;
  }
  pass.colorAttachments[0].texture = texture;
  pass.colorAttachments[0].loadAction =
      full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> encoder =
      [command renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
  const bool raw_view = IsCanonicalColorRawViewFormat(color_format);
  const bool is_64bpp = target->key().Is64bpp();
  encoder.label =
      raw_view
          ? (is_64bpp
                 ? @"rtcache:canonical-color64-raw-materialize-msaa-range"
                 : @"rtcache:canonical-color-raw-materialize-msaa-range")
          : (is_64bpp
                 ? @"rtcache:canonical-color64-materialize-msaa-range"
                 : @"rtcache:canonical-color-materialize-msaa-range");
  [encoder setScissorRect:MTLScissorRect{0, row_start, texture.width,
                                         work_height - row_start}];
  [encoder setRenderPipelineState:pipeline];
  [encoder setFragmentBuffer:canonical offset:0 atIndex:0];
  [encoder setFragmentBytes:&params length:sizeof(params) atIndex:1];
  [encoder setFragmentBytes:&format length:sizeof(format) atIndex:2];
  [encoder setFragmentBytes:&range length:sizeof(range) atIndex:3];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [encoder endEncoding];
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
  id<MTLCommandBuffer> command =
      (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLTexture> texture = GetCanonicalColorSyncTexture(
      (__bridge id<MTLTexture>)target->msaa_texture(), color_format);
  if (!texture) {
    return false;
  }
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  const bool raw_view = IsCanonicalColorRawViewFormat(color_format);
  const bool is_64bpp = target->key().Is64bpp();
  id<MTLComputePipelineState> pipeline =
      (__bridge id<MTLComputePipelineState>)(
          raw_view
              ? (is_64bpp ? canonical_color64_raw_msaa_pack_pipeline_
                          : canonical_color_raw_msaa_pack_pipeline_)
              : (is_64bpp ? canonical_color64_msaa_pack_pipeline_
                          : canonical_color_msaa_pack_pipeline_));
  EdramSurfaceParams params{
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), 0u,
      uint32_t(target->key().Is64bpp()),
      canonical_edram_size() / uint32_t(sizeof(uint32_t))};
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } range{start_tiles, end_tiles};
  id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
  encoder.label = raw_view
                      ? (is_64bpp
                             ? @"rtcache:canonical-color64-raw-pack-msaa-range"
                             : @"rtcache:canonical-color-raw-pack-msaa-range")
                      : (is_64bpp
                             ? @"rtcache:canonical-color64-pack-msaa-range"
                             : @"rtcache:canonical-color-pack-msaa-range");
  [encoder setComputePipelineState:pipeline];
  [encoder setTexture:texture atIndex:0];
  [encoder setBuffer:canonical offset:0 atIndex:0];
  [encoder setBytes:&params length:sizeof(params) atIndex:1];
  [encoder setBytes:&format length:sizeof(format) atIndex:2];
  [encoder setBytes:&range length:sizeof(range) atIndex:3];
  NSUInteger thread_width = pipeline.threadExecutionWidth;
  NSUInteger thread_height =
      pipeline.maxTotalThreadsPerThreadgroup / thread_width;
  NSUInteger work_height = GetCanonicalRangeTextureHeight(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, end_tiles,
      texture.height, draw_resolution_scale_y());
  if (!work_height) {
    [encoder endEncoding];
    return false;
  }
  const uint32_t row_start = uint32_t(GetCanonicalRangeTextureRowStart(
      target->key().base_tiles, target->key().GetPitchTiles(),
      uint32_t(target->key().msaa_samples), start_tiles, work_height,
      texture.height, draw_resolution_scale_y()));
  const uint32_t fill_axes =
      (PackFillHpoEnabled() &&
       (draw_resolution_scale_x() > 1 || draw_resolution_scale_y() > 1))
          ? target->half_pixel_offset_fill_axes()
          : 0u;
  [encoder setBytes:&row_start length:sizeof(row_start) atIndex:7];
  [encoder setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
  [encoder dispatchThreads:MTLSizeMake(texture.width, work_height - row_start,
                                       MsaaPackPerPixel() ? 1
                                                          : texture.sampleCount)
      threadsPerThreadgroup:MTLSizeMake(thread_width, thread_height, 1)];
  [encoder endEncoding];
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

void MetalRenderTargetCache::RunCanonicalRestoreSelfCheck(
    const void* snapshot, const void* reordered_reference, uint32_t width,
    uint32_t height, uint32_t row_bytes) {
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  id<MTLCommandQueue> queue = [device newCommandQueue];
  std::vector<uint8_t> canonical_dump;
  if (!queue || !DumpCanonicalEdram((__bridge void*)queue, canonical_dump)) {
    XELOGE("MetalRenderTargetCache: canonical restore->dump self-check failed");
    return;
  }
  if (canonical_dump.size() != kCanonicalEdramSize ||
      std::memcmp(canonical_dump.data(), snapshot, kCanonicalEdramSize) != 0) {
    size_t first_bad = 0;
    const uint8_t* expected = static_cast<const uint8_t*>(snapshot);
    while (first_bad < canonical_dump.size() &&
           canonical_dump[first_bad] == expected[first_bad]) {
      ++first_bad;
    }
    XELOGE(
        "MetalRenderTargetCache: canonical restore->dump FAIL at byte {}",
        first_bad);
    return;
  }
  XELOGI(
      "MetalRenderTargetCache: canonical restore->dump PASS ({} bytes "
      "byte-exact)",
      canonical_dump.size());
  if (!EnsureCanonicalMaterializePipeline()) {
    return;
  }
  id<MTLBuffer> canonical = (__bridge id<MTLBuffer>)canonical_edram_;
  id<MTLComputePipelineState> pso =
      (__bridge id<MTLComputePipelineState>)canonical_materialize_pipeline_;
  // Scratch host attachment: RGBA8Unorm, shared so we can read it back and
  // compare. tiles-per-row = width/80 gives the pitch in tiles (16 for 1280).
  MTLTextureDescriptor* td = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                   width:width
                                  height:height
                               mipmapped:NO];
  td.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
  td.storageMode = MTLStorageModeShared;
  id<MTLTexture> scratch = [device newTextureWithDescriptor:td];
  if (!scratch) {
    return;
  }
  EdramSurfaceParams sp{0u, width / xenos::kEdramTileWidthSamples, 0u, 0u,
                        0u, kCanonicalEdramSize / 4u};
  uint32_t color_format =
      uint32_t(xenos::ColorRenderTargetFormat::k_8_8_8_8);
  struct RangeParams {
    uint32_t start_tiles, end_tiles;
  } full_range{0u, xenos::kEdramTileCount};
  id<MTLBuffer> sp_buf = [device newBufferWithBytes:&sp
                                            length:sizeof(sp)
                                           options:MTLResourceStorageModeShared];
  // Second canonical buffer for the pack (materialize -> pack) leg; shared so
  // the round-trip result can be compared against the snapshot on the CPU.
  id<MTLBuffer> canonical2 =
      [device newBufferWithLength:kCanonicalEdramSize
                          options:MTLResourceStorageModeShared];
  id<MTLComputePipelineState> pack_pso =
      (__bridge id<MTLComputePipelineState>)canonical_pack_pipeline_;
  if (canonical2) {
    std::memset(canonical2.contents, 0, kCanonicalEdramSize);
  }
  id<MTLCommandBuffer> cb = [queue commandBuffer];
  NSUInteger tw = pso.threadExecutionWidth;
  NSUInteger th = pso.maxTotalThreadsPerThreadgroup / tw;
  {
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    enc.label = @"rtcache:canonical-materialize-selfcheck";
    [enc setComputePipelineState:pso];
    [enc setBuffer:canonical offset:0 atIndex:0];
    [enc setTexture:scratch atIndex:0];
    [enc setBuffer:sp_buf offset:0 atIndex:1];
    [enc setBytes:&color_format length:sizeof(color_format) atIndex:2];
    [enc setBytes:&full_range length:sizeof(full_range) atIndex:3];
    const uint32_t row_start = 0;
    [enc setBytes:&row_start length:sizeof(row_start) atIndex:7];
    [enc dispatchThreads:MTLSizeMake(width, height, 1)
        threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    [enc endEncoding];
  }
  if (canonical2 && pack_pso) {
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    enc.label = @"rtcache:canonical-pack-selfcheck";
    [enc setComputePipelineState:pack_pso];
    [enc setTexture:scratch atIndex:0];
    [enc setBuffer:canonical2 offset:0 atIndex:0];
    [enc setBuffer:sp_buf offset:0 atIndex:1];
    [enc setBytes:&color_format length:sizeof(color_format) atIndex:2];
    [enc setBytes:&full_range length:sizeof(full_range) atIndex:3];
    const uint32_t row_start = 0;
    const uint32_t fill_axes = 0;
    [enc setBytes:&row_start length:sizeof(row_start) atIndex:7];
    [enc setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
    [enc dispatchThreads:MTLSizeMake(width, height, 1)
        threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    [enc endEncoding];
  }
  [cb commit];
  [cb waitUntilCompleted];
  if (cb.error) {
    XELOGW("MetalRenderTargetCache: canonical self-check GPU error: {}",
           cb.error.localizedDescription.UTF8String);
    return;
  }
  // Pack leg: materialize -> pack must reproduce the original snapshot words for
  // every pixel the surface covers (offsets in [0, covered)); proves the pack
  // direction (host attachment -> canonical) on real trace data.
  if (canonical2) {
    const uint32_t* got_words = static_cast<const uint32_t*>(canonical2.contents);
    const uint32_t* snap_words = static_cast<const uint32_t*>(snapshot);
    uint64_t pack_bad = 0;
    size_t pack_first = 0;
    uint32_t tiles_per_row = width / xenos::kEdramTileWidthSamples;
    uint32_t covered_tiles =
        tiles_per_row * (height / xenos::kEdramTileHeightSamples);
    size_t covered_words =
        size_t(covered_tiles) * xenos::kEdramTileWidthSamples *
        xenos::kEdramTileHeightSamples;
    for (size_t i = 0; i < covered_words; ++i) {
      if (got_words[i] != snap_words[i]) {
        if (pack_bad == 0) pack_first = i;
        ++pack_bad;
      }
    }
    if (pack_bad == 0) {
      XELOGI(
          "MetalRenderTargetCache: canonical materialize+pack round-trip PASS "
          "({} words == snapshot)",
          covered_words);
    } else {
      XELOGE(
          "MetalRenderTargetCache: canonical materialize+pack round-trip FAIL: "
          "{} / {} words differ, first at word {}",
          pack_bad, covered_words, pack_first);
    }
  }
  // Compare the materialized scratch bytes against the legacy CPU reorder. Both
  // are raw snapshot bytes per pixel, so byte-equality is the exact invariant.
  std::unique_ptr<uint8_t[]> got(new uint8_t[size_t(row_bytes) * height]);
  [scratch getBytes:got.get()
        bytesPerRow:row_bytes
         fromRegion:MTLRegionMake2D(0, 0, width, height)
        mipmapLevel:0];
  const uint8_t* ref = static_cast<const uint8_t*>(reordered_reference);
  size_t total = size_t(row_bytes) * height;
  size_t first_bad = total;
  uint64_t bad_count = 0;
  for (size_t i = 0; i < total; ++i) {
    if (got[i] != ref[i]) {
      if (first_bad == total) first_bad = i;
      ++bad_count;
    }
  }
  if (bad_count == 0) {
    XELOGI(
        "MetalRenderTargetCache: canonical materialize self-check PASS "
        "({}x{}, {} bytes byte-exact vs legacy reorder)",
        width, height, total);
  } else {
    XELOGE(
        "MetalRenderTargetCache: canonical materialize self-check FAIL: {} / {} "
        "bytes differ, first at byte {} (px {},{})",
        bad_count, total, first_bad, (first_bad / 4) % width,
        (first_bad / 4) / width);
  }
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
  // Restoring canonical authority is part of the active path. The expensive
  // full-buffer proof remains available as an explicit diagnostic, but must not
  // be paid on every normal replay or live-title launch.
  if (sample_edram_enabled_ && canonical_edram_) {
    if (RestoreCanonicalEdram(snapshot) &&
        canonical_restore_self_check_enabled_) {
      RunCanonicalRestoreSelfCheck(snapshot, reordered.get(), width, height,
                                   row_bytes);
    }
  }
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe
