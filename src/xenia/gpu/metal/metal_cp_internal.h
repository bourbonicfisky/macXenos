/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_CP_INTERNAL_H_
#define XENIA_GPU_METAL_METAL_CP_INTERNAL_H_

// Internal helpers, cvar declarations, and shared state shared across the
// MetalCommandProcessor translation units (metal_command_processor.mm,
// metal_cp_draw.mm, metal_cp_resolve.mm, metal_cp_swap_writeback.mm).
// Objective-C++ only.

#include "xenia/gpu/metal/metal_xenos_sample_positions.h"
#include "xenia/gpu/metal/metal_command_processor.h"
#include "xenia/gpu/metal/metal_encode_stream.h"
#include "xenia/gpu/metal/metal_env_flags.h"
#include "xenia/gpu/metal/metal_tiled_publish_run.h"
#include "xenia/gpu/metal/metal_fxaa_shader.h"
#include "xenia/gpu/metal/metal_gamma_ramp_shader.h"
#include "xenia/gpu/metal/metal_pwl_gamma.h"
#include "xenia/gpu/metal/metal_present_convert_shader.h"
#include "xenia/gpu/metal/metal_present_swizzle_shader.h"
#include "xenia/gpu/metal/metal_fetch_constant_type.h"

#import <Metal/Metal.h>

#include <mach/mach.h>
#include <objc/message.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <sys/stat.h>

// Public ObjC ABI for manual autorelease-pool scopes that span calls (the
// per-frame pool cycled at IssueSwap can't be an @autoreleasepool block).
extern "C" void* objc_autoreleasePoolPush(void);
extern "C" void objc_autoreleasePoolPop(void*);

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <iterator>
#include <map>
#include <set>
#include <string>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <vector>

// Headers required by the PM4 execute-loop template included at the bottom of
// this file (mirrors the generic set vulkan_command_processor.cc pulls in).
#include "third_party/xxhash/xxhash.h"
#include "xenia/base/cvar.h"
#include "xenia/base/logging.h"
#include "xenia/base/math.h"
#include "xenia/base/profiling.h"
#include "xenia/base/string.h"
#include "xenia/base/string_buffer.h"
#include "xenia/gpu/draw_util.h"
#include "xenia/gpu/shader_interpreter.h"
#include "xenia/gpu/dxbc_shader_translator.h"
#include "xenia/gpu/edram_layout.h"
#include "xenia/gpu/gpu_flags.h"
#include "xenia/gpu/metal/metal_binding_layout.h"
#include "xenia/gpu/metal/metal_cache_clear_admission.h"
#include "xenia/gpu/metal/metal_edram_authority.h"
#include "xenia/gpu/metal/metal_fetch_overlap.h"
#include "xenia/gpu/metal/metal_fixed_function_state.h"
#include "xenia/gpu/metal/metal_msaa_clear_fold.h"
#include "xenia/gpu/metal/metal_depth_semantics_flags.h"
#include "xenia/gpu/metal/metal_integer_scale_publish.h"
#include "xenia/gpu/metal/metal_memexport_gap_report.h"
#include "xenia/kernel/xthread.h"
#include "xenia/gpu/metal/metal_memexport_raster_flags.h"
#include "xenia/gpu/metal/metal_pipeline_cache.h"
#include "xenia/gpu/metal/metal_shader_build_census.h"
#include "xenia/gpu/metal/metal_primitive_processor.h"
#include "xenia/gpu/metal/metal_render_target_cache.h"
#include "xenia/gpu/metal/metal_draw_resolution_scale.h"
#include "xenia/gpu/texture_address.h"
#include "xenia/gpu/metal/metal_scale_coverage_census.h"
#include "xenia/gpu/metal/metal_serving_census.h"
#include "xenia/gpu/metal/metal_shared_memory.h"
#include "xenia/gpu/metal/metal_host_tessellation.h"
#include "xenia/gpu/metal/metal_tessellation_flags.h"
#include "xenia/gpu/metal/metal_shared_texture_cache.h"
#include "xenia/gpu/metal/metal_texture_cache.h"
#include "xenia/gpu/metal/metal_sampler_contract.h"
#include "xenia/gpu/metal/metal_texture_load_eligibility.h"
#include "xenia/gpu/metal/metal_upload_arena.h"
#include "xenia/gpu/packet_disassembler.h"
#include "xenia/gpu/registers.h"
#include "xenia/gpu/resolve_writeback_log.h"
#include "xenia/gpu/shader.h"
#include "xenia/gpu/texture_util.h"
#include "xenia/gpu/xenos.h"
#include "xenia/gpu/xenos_zpd_report.h"
#include "xenia/kernel/user_module.h"
#include "xenia/ui/metal/metal_presenter.h"
#include "xenia/ui/metal/metal_provider.h"
#include "xenia/ui/presenter.h"

// Metal Shader Converter runtime (declarations only; the implementation TU is
// ir_runtime_impl.mm). Provides IRDescriptorTableEntry, the kIR*BindPoint slot
// constants, IRDescriptorTableSet*, and the IRRuntimeDraw* helpers.
#include "metal_irconverter_runtime.h"


DECLARE_int32(draw_resolution_scale_x);
DECLARE_int32(draw_resolution_scale_y);
DECLARE_bool(resolve_resolution_scale_fill_half_pixel_offset);

DECLARE_bool(metal_present_format_convert);
DECLARE_bool(metal_pass_attachments_by_use);
DECLARE_string(metal_memexport_raster_mode);
DECLARE_uint32(metal_max_in_flight);
DECLARE_bool(metal_serialize_submissions);
DECLARE_bool(metal_completion_wait_exports);
DECLARE_bool(metal_memexport_pixel);
DECLARE_bool(metal_memexport_raster);
DECLARE_bool(metal_quad_lists_as_triangles);
DECLARE_bool(metal_point_sprite_vs_expansion);
DECLARE_bool(metal_geometry_payload_guard);
DECLARE_bool(metal_msaa_clear_fold);
DECLARE_string(metal_unwritten_interpolators);
DECLARE_bool(metal_unwritten_interpolators_title);
DECLARE_string(metal_completion_wait);
DECLARE_bool(metal_eager_publish_title);
DECLARE_bool(metal_completion_wait_title);
DECLARE_bool(metal_rect_vs_title_off);
DECLARE_bool(metal_texture_integer_scale);
DECLARE_bool(metal_guest_gamma_ramp);
DECLARE_bool(metal_pwl_gamma);

namespace xe {
namespace gpu {
namespace metal {

// Upstream-delta census (XE_GPU_DELTA_CENSUS): counts hits per (tag, key) and
// returns the new count. Callers log when it is a power of two, so every
// distinct shape is logged on its first hit and its volume stays visible
// without a line per draw. Command processor thread only.
inline uint64_t DeltaCensusKeyedCount(uint32_t tag, uint64_t key) {
  static std::unordered_map<uint64_t, uint64_t> counts;
  return ++counts[(uint64_t(tag) << 56) ^ key];
}
inline bool DeltaCensusLogCount(uint64_t count) { return (count & (count - 1)) == 0; }

// metal_unwritten_interpolators: on / off, or auto = the title's hint.
// Anything else reads as auto.
inline bool UnwrittenInterpolatorFillEnabled() {
  const std::string& mode = cvars::metal_unwritten_interpolators;
  bool enabled = mode == "on" ? true
                 : mode == "off"
                     ? false
                     : cvars::metal_unwritten_interpolators_title;
  static int s_logged = -1;
  if (s_logged != int(enabled)) {
    s_logged = int(enabled);
    XELOGI("Metal unwritten interpolators: mode={} title={} -> fill {}", mode,
           cvars::metal_unwritten_interpolators_title, enabled ? "0.5" : "0");
  }
  return enabled;
}

// metal_completion_wait: on / off, or auto = the title's hint; the
// XE_METAL_EXPOSURE_WAIT env (0/1) overrides. Anything else reads as auto.
inline bool CompletionWaitEnabled() {
  static const int s_env = [] {
    const char* v = std::getenv("XE_METAL_EXPOSURE_WAIT");
    return v && (v[0] == '0' || v[0] == '1') && !v[1] ? v[0] - '0' : -1;
  }();
  const std::string& mode = cvars::metal_completion_wait;
  const bool enabled = s_env >= 0       ? s_env == 1
                       : mode == "on"  ? true
                       : mode == "off" ? false
                                       : cvars::metal_completion_wait_title;
  static int s_logged = -1;
  if (s_logged != int(enabled)) {
    s_logged = int(enabled);
    XELOGI("Metal completion wait: mode={} title={} env={} -> {}", mode,
           cvars::metal_completion_wait_title, s_env,
           enabled ? "wait" : "commit only");
  }
  return enabled;
}

// Route-all (DEFAULT ON since 2026-09-29): the shared-buffer GPU load route
// also serves fetches that are not resolve-backed (ordinary textures and
// memexport-produced ones such as JC2's shadow map), the upstream D3D12 model
// where every texture is loaded from shared memory on the GPU. JC2 15.3 ->
// 22.9 fps live; 0 px vs the legacy path on all 40 renderable corpus traces
// once playback stopped clobbering in-frame output (the SF4 10395 "whiteout"
// was that artifact). XE_METAL_TEX_ROUTE_ALL=0 is the exact rollback.
inline bool TexRouteAllEnabled() {
  static const bool s_all = [] {
    const char* v = std::getenv("XE_METAL_TEX_ROUTE_ALL");
    if (!v || !v[0]) {
      return true;
    }
    if (v[0] == '0' && !v[1]) {
      return false;
    }
    if (!(v[0] == '1' && !v[1])) {
      XELOGW(
          "XE_METAL_TEX_ROUTE_ALL='{}' is malformed; failing open to the "
          "default (on; use 0 or 1)",
          v);
    }
    return true;
  }();
  return s_all;
}
// Route-all bisect (SF4 10395 oracle): XE_METAL_ROUTE_SKIP_BASE=<hex,...>
// keeps the named not-resolve-backed bases on the legacy path at BOTH the
// dependency declaration and the mask (the two must agree, or a fetch is
// declared buffer-read and then served from undrained RAM).
inline bool RouteAllSkipsBase(uint32_t fetch_base) {
  static const char* s_env = std::getenv("XE_METAL_ROUTE_SKIP_BASE");
  if (!s_env) {
    return false;
  }
  for (const char* p = s_env; *p;) {
    char* end;
    uint32_t v = uint32_t(strtoul(p, &end, 16));
    if (end == p) {
      break;
    }
    if (v == fetch_base) {
      return true;
    }
    p = (*end == ',') ? end + 1 : end;
  }
  return false;
}
// XE_METAL_ROUTE_DRAIN_BASE=<hex,...>: bisect lever — the named
// not-resolve-backed bases still ROUTE at the mask but are declared RAM
// readers at the dependency site, so their producers are awaited and drained
// before the load (separates "the loader misreads the bytes" from "the bytes
// are not there yet at load time").
inline bool RouteAllDrainsBase(uint32_t fetch_base) {
  static const char* s_env = std::getenv("XE_METAL_ROUTE_DRAIN_BASE");
  if (!s_env) {
    return false;
  }
  for (const char* p = s_env; *p;) {
    char* end;
    uint32_t v = uint32_t(strtoul(p, &end, 16));
    if (end == p) {
      break;
    }
    if (v == fetch_base) {
      return true;
    }
    p = (*end == ',') ? end + 1 : end;
  }
  return false;
}
// XE_METAL_SCALE_CENSUS=1 (exact-1, default OFF): OBSERVATIONAL census of
// how much resolve-written texture traffic is served from live snapshots
// (metal_scale_coverage_census.h). Counts only.
inline bool ScaleCoverageCensusEnabled() {
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_SCALE_CENSUS");
    return value && value[0] == '1' && value[1] == '\0';
  }();
  return s_enabled;
}

// Bytes per pixel (per sample) an attachment of this MTLPixelFormat loads or
// stores on a tile boundary. Combined depth/stencil counts its depth plane
// here; the stencil plane is 1 byte and accounted separately (Apple GPUs store
// the two planes apart, and Metal binds them apart).
inline uint32_t AttachmentBytesPerPixel(MTLPixelFormat format) {
  switch (format) {
    case MTLPixelFormatA8Unorm:
    case MTLPixelFormatR8Unorm:
    case MTLPixelFormatR8Snorm:
    case MTLPixelFormatR8Uint:
    case MTLPixelFormatR8Sint:
    case MTLPixelFormatStencil8:
      return 1;
    case MTLPixelFormatR16Unorm:
    case MTLPixelFormatR16Snorm:
    case MTLPixelFormatR16Uint:
    case MTLPixelFormatR16Sint:
    case MTLPixelFormatR16Float:
    case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatRG8Snorm:
    case MTLPixelFormatRG8Uint:
    case MTLPixelFormatRG8Sint:
    case MTLPixelFormatB5G6R5Unorm:
    case MTLPixelFormatA1BGR5Unorm:
    case MTLPixelFormatABGR4Unorm:
    case MTLPixelFormatBGR5A1Unorm:
    case MTLPixelFormatDepth16Unorm:
      return 2;
    case MTLPixelFormatRGBA16Unorm:
    case MTLPixelFormatRGBA16Snorm:
    case MTLPixelFormatRGBA16Uint:
    case MTLPixelFormatRGBA16Sint:
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRG32Uint:
    case MTLPixelFormatRG32Sint:
    case MTLPixelFormatRG32Float:
      return 8;
    case MTLPixelFormatRGBA32Uint:
    case MTLPixelFormatRGBA32Sint:
    case MTLPixelFormatRGBA32Float:
      return 16;
    default:
      // RGBA8/BGRA8 (+sRGB), RG16*, R32*, RGB10A2, RG11B10, RGB9E5,
      // Depth32Float, Depth32Float_Stencil8 (depth plane).
      return 4;
  }
}

// XE_METAL_SCALED_COVER_ORDERING=0: a scaled-cover-served fetch over a
// pending GPU-current resolve waits for the resolve (the pre-2026-10-03
// behavior) instead of ordering against it on the GPU.
inline bool ScaledCoverOrderingEnabled() {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_SCALED_COVER_ORDERING");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return s_enabled;
}

inline bool RouteServiceOk(ResolvedFetchService service,
                           uint32_t fetch_base = 0,
                           bool declaration_site = false) {
  return service == ResolvedFetchService::kRamContent ||
         (TexRouteAllEnabled() &&
          service == ResolvedFetchService::kNotResolveBacked &&
          !RouteAllSkipsBase(fetch_base) &&
          !(declaration_site && RouteAllDrainsBase(fetch_base)));
}
inline uint32_t fetch_width_serve(const xenos::xe_gpu_texture_fetch_t& f) {
  switch (f.dimension) {
    case xenos::DataDimension::k1D:
      return f.size_1d.width + 1;
    case xenos::DataDimension::k3D:
      return f.size_3d.width + 1;
    default:
      return f.size_2d.width + 1;
  }
}
inline uint32_t fetch_height_serve(const xenos::xe_gpu_texture_fetch_t& f) {
  switch (f.dimension) {
    case xenos::DataDimension::k1D:
      return 1;
    case xenos::DataDimension::k3D:
      return f.size_3d.height + 1;
    default:
      return f.size_2d.height + 1;
  }
}
inline uint32_t fetch_pitch_serve(const xenos::xe_gpu_texture_fetch_t& f) {
  uint32_t w = fetch_width_serve(f);
  return f.pitch ? (uint32_t(f.pitch) << 5) : ((w + 31u) & ~31u);
}


// Process physical footprint in MiB, or 0.0 if the query fails. One sampler
// for every consumer (frame telemetry and cache-clear resource evidence) so
// they cannot drift into measuring subtly different things. Internal linkage:
// there is no header or API consumer outside this translation unit.
inline double ProcessFootprintMiB() {
  task_vm_info_data_t vm_info;
  mach_msg_type_number_t vm_count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO,
                reinterpret_cast<task_info_t>(&vm_info),
                &vm_count) != KERN_SUCCESS) {
    return 0.0;
  }
  return double(vm_info.phys_footprint) / (1024.0 * 1024.0);
}

// XE_METAL_TESSELLATION (port-xenios-tessellation task 4.6). Strict parse per
// the depth-semantics flag conventions: unset/empty/"0" off, "1" on, anything
// else warns once and takes the default. Default ON since the host
// tessellation route's promotion (2026-09-20); exact "0" is the rollback and
// makes every tessellation path unreachable (bit-identical to the pre-route
// OFF arm).
inline bool MetalTessellationGateOn() {
  static const bool s_gate_on = [] {
    const char* value = std::getenv("XE_METAL_TESSELLATION");
    MetalTessellationGate gate = ParseMetalTessellationGate(value);
    if (gate == MetalTessellationGate::kMalformed) {
      XELOGW(
          "XE_METAL_TESSELLATION='{}' is malformed; using the default (on) "
          "(use 0 or 1)",
          value);
    }
    return MetalTessellationGateEngaged(gate);
  }();
  return s_gate_on;
}


// extend-metal-rasterizing-memexport-producers task 2.1 (design D4):
// XE_METAL_MEMEXPORT_RASTER, default OFF, warn-once malformed. OFF is today
// exactly -- rasterizing producers still rasterize, their exports stay
// unrouted, and the unconditional gap report keeps counting them.
inline bool MetalMemexportRasterGateOn() {
  static const int s_env = [] {
    const char* value = std::getenv("XE_METAL_MEMEXPORT_RASTER");
    if (!value || !value[0]) {
      return -1;
    }
    MetalMemexportRasterGate gate = ParseMetalMemexportRasterGate(value);
    if (gate == MetalMemexportRasterGate::kMalformed) {
      XELOGW(
          "XE_METAL_MEMEXPORT_RASTER='{}' is malformed; failing closed to off "
          "(use 0 or 1)",
          value);
    }
    return MetalMemexportRasterGateEngaged(gate) ? 1 : 0;
  }();
  bool on;
  if (s_env >= 0) {
    on = s_env == 1;
  } else {
    // Unset: the option. on / off, or auto = the title's hint (per-title
    // files set it for the titles that need the route). Anything else reads
    // as auto. Evaluated dynamically so live Settings changes take effect.
    const std::string& mode = cvars::metal_memexport_raster_mode;
    on = mode == "on"    ? true
         : mode == "off" ? false
                         : cvars::metal_memexport_raster;
  }
  static int s_logged = -1;
  if (s_logged != int(on)) {
    s_logged = int(on);
    if (s_env >= 0) {
      XELOGI("Metal rasterizing memexport: env={} -> {}", s_env,
             on ? "on" : "off");
    } else {
      XELOGI("Metal rasterizing memexport: mode={} title={} -> {}",
             cvars::metal_memexport_raster_mode, cvars::metal_memexport_raster,
             on ? "on" : "off");
    }
  }
  return on;
}

// Pixel-stage memexport gate (default on): metal_memexport_pixel, with
// XE_METAL_MEMEXPORT_PIXEL=0/1 overriding; malformed values keep the option.
inline bool MetalMemexportPixelGateOn() {
  static const int s_env = [] {
    const char* value = std::getenv("XE_METAL_MEMEXPORT_PIXEL");
    if (!value || !value[0]) {
      return -1;
    }
    if ((value[0] == '0' || value[0] == '1') && !value[1]) {
      return value[0] - '0';
    }
    XELOGW(
        "XE_METAL_MEMEXPORT_PIXEL='{}' is malformed; keeping "
        "metal_memexport_pixel={} (use 0 or 1)",
        value, cvars::metal_memexport_pixel);
    return -1;
  }();
  const bool on = s_env >= 0 ? s_env == 1 : cvars::metal_memexport_pixel;
  static int s_logged = -1;
  if (s_logged != int(on)) {
    s_logged = int(on);
    XELOGI("Metal pixel-stage memexport: {}", on ? "on" : "off");
  }
  return on;
}

// Pixel-stage memexport from a draw that binds NO render target (default on;
// XE_METAL_MEMEXPORT_PIXEL_NO_RT=0 restores the old skip). Virtua Tennis 4
// (53450857) builds every UI texture this way: it uploads the linear image to
// a staging buffer, then draws one quad per texture with color writes off and
// a pixel shader that memexports each texel to its tiled address. Skipping
// the draw left the destination holding whatever was there before (logo
// noise, empty or scrambled glyph pages). The draw runs in its own pass with
// a scratch depth attachment covering the scissor; only the exports matter.
inline bool MetalMemexportPixelNoTargetGateOn() {
  static const bool s_gate_on = [] {
    const char* value = std::getenv("XE_METAL_MEMEXPORT_PIXEL_NO_RT");
    bool on = !(value && value[0] == '0' && !value[1]);
    XELOGI("Metal pixel-stage memexport without render targets: {}",
           on ? "on" : "off");
    return on;
  }();
  return s_gate_on;
}

// A draw with no color writes, depth and stencil off and no memory export
// changes nothing in EDRAM, but inside an open occlusion (ZPD) report it is
// what the report counts: with the depth test off every covered sample passes.
// Mafia II issues about a dozen such reports a frame (540-index triangle
// lists, no pixel shader; 5-125 samples each once drawn), and every one of
// them read 0 while they were skipped (2026-11-03, M4 mini census).
// D3D12 and Vulkan draw such a draw into the render targets already bound, so
// it is executed here the same way: the targets stay as they are (no
// ownership change, write mask 0, depth state disabled) and only the sample
// count is affected. XE_METAL_ZPD_COUNT_NO_TARGET_DRAWS=0 restores the skip.
inline bool MetalZPDCountNoTargetDrawsOn() {
  static const bool s_on = [] {
    const char* value = std::getenv("XE_METAL_ZPD_COUNT_NO_TARGET_DRAWS");
    return !(value && value[0] == '0' && !value[1]);
  }();
  return s_on;
}

// ATTRIBUTION DIAGNOSTICS (both default-off, log/route-filter only; neither
// can alter behavior unless explicitly set).
//
// XE_METAL_MEMEXPORT_RASTER_ONLY=<hexbase>[,<hexbase>...]: with the raster
// gate on, route ONLY producers whose destination base is in this list.
// Bisects "which producer moved the image" one destination at a time, which
// is the only way to attribute an image delta to a specific guest range
// without guessing.
inline const std::vector<uint32_t>& MemexportRasterOnlyBases() {
  static const std::vector<uint32_t> s_bases = [] {
    std::vector<uint32_t> bases;
    const char* value = std::getenv("XE_METAL_MEMEXPORT_RASTER_ONLY");
    if (!value || !value[0]) {
      return bases;
    }
    const char* cursor = value;
    while (*cursor) {
      char* end = nullptr;
      unsigned long parsed = std::strtoul(cursor, &end, 16);
      if (end == cursor) {
        break;
      }
      bases.push_back(uint32_t(parsed));
      cursor = (*end == ',') ? end + 1 : end;
    }
    XELOGW("XE_METAL_MEMEXPORT_RASTER_ONLY: routing {} destination base(s)",
           bases.size());
    return bases;
  }();
  return s_bases;
}

// True when this destination base is admitted by the bisect filter (an empty
// filter admits everything, so the default path is unchanged).
inline bool MemexportRasterBaseAdmitted(uint32_t base_bytes) {
  const std::vector<uint32_t>& bases = MemexportRasterOnlyBases();
  if (bases.empty()) {
    return true;
  }
  for (uint32_t base : bases) {
    if (base == base_bytes) {
      return true;
    }
  }
  return false;
}

// XE_METAL_MEMEXPORT_WATCH=<hexbase>[:<hexsize>]: an ACCESS CENSUS over one
// guest range, independent of whether a pending producer record still exists.
//
// WHY THIS EXISTS AND THE PENDING-PRODUCER LOG DOES NOT SUFFICE: the
// MetalMemexportConsumer line reports only producers the authority decision
// SELECTED, which requires the record to still be pending at that moment. A
// downstream reader whose record was already retired by an earlier unfiltered
// drain reads the converged bytes and logs NOTHING -- so "no consumer was
// logged" is not evidence of "no consumer exists". This census keys on range
// overlap alone and therefore cannot miss a reader for that reason.
struct MemexportWatchRange {
  uint32_t base = 0;
  uint32_t size = 0;
  bool enabled = false;
};

inline const MemexportWatchRange& MemexportWatch() {
  static const MemexportWatchRange s_watch = [] {
    MemexportWatchRange watch;
    const char* value = std::getenv("XE_METAL_MEMEXPORT_WATCH");
    if (!value || !value[0]) {
      return watch;
    }
    char* end = nullptr;
    watch.base = uint32_t(std::strtoul(value, &end, 16));
    watch.size = (end && *end == ':') ? uint32_t(std::strtoul(end + 1, nullptr,
                                                              16))
                                      : 0x10000u;
    watch.enabled = watch.size != 0;
    XELOGW("XE_METAL_MEMEXPORT_WATCH: census over {:08X}(+{})", watch.base,
           watch.size);
    return watch;
  }();
  return s_watch;
}

inline bool MemexportWatchOverlaps(uint32_t base, uint32_t size) {
  const MemexportWatchRange& watch = MemexportWatch();
  if (!watch.enabled || !size) {
    return false;
  }
  return metal::MetalGuestRangesOverlap(base, size, watch.base, watch.size);
}

// XE_METAL_MEMEXPORT_RASTER_FAULT=<no-tess-range|undersize-tess-range>: fault
// injection for the staleness backstop's own oracle. Default none. A safety
// net never observed firing is not evidence of safety, and the only honest way
// to observe this one is to break the mechanism it backs up.
inline MetalMemexportRasterFault MemexportRasterFault() {
  static const MetalMemexportRasterFault s_fault = [] {
    const char* value = std::getenv("XE_METAL_MEMEXPORT_RASTER_FAULT");
    MetalMemexportRasterFault fault = ParseMetalMemexportRasterFault(value);
    if (fault != MetalMemexportRasterFault::kNone) {
      XELOGW(
          "XE_METAL_MEMEXPORT_RASTER_FAULT='{}': the consumer-range mutation "
          "is deliberately broken -- the staleness backstop MUST fail closed",
          value);
    }
    return fault;
  }();
  return s_fault;
}


// Concrete task-3.1 RamWritePublicationTarget: forwards the seam's two
// invalidation primitives to the operations that already exist on this
// command processor's shared memory / legacy texture cache. Holds no state of
// its own and adds no new watch -- it is a thin adapter so PublishRamWrite can
// EXECUTE a writer's publication instead of only predicting it.
class MetalRamWritePublicationTarget : public metal::RamWritePublicationTarget {
 public:
  MetalRamWritePublicationTarget(SharedMemory* shared_memory,
                                 metal::MetalTextureCache* texture_cache,
                                 metal::MetalTextureCache::InvalidationScope
                                     texture_invalidation_scope =
                                         metal::MetalTextureCache::
                                             InvalidationScope::
                                                 kAllRepresentations)
      : shared_memory_(shared_memory),
        texture_cache_(texture_cache),
        texture_invalidation_scope_(texture_invalidation_scope) {}

  bool InvalidateSharedPages(uint32_t base, uint32_t length,
                             bool exact_range) override {
    if (!shared_memory_) {
      return false;
    }
    // Resolve convergence invalidates the shared pages and fires per-range
    // watches so the shared texture cache reloads, but the matching legacy
    // snapshot bridge must survive. The preceding resolve-drain call site
    // invalidates legacy RAM uploads with kRamUploadsOnly, so suppress only
    // duplicate global-watch fan-out for this self-publication.
    bool fire_global_watches =
        texture_invalidation_scope_ == metal::MetalTextureCache::
                                           InvalidationScope::
                                               kAllRepresentations;
    // Clobber hunt (reopen 3.1): see MarkRangeWrittenByGpu.
    const uint64_t s_watch = metal::GetMetalEnvFlags().upload_watch;
    if (s_watch && base < s_watch + SharedMemory::UploadWatchLength() &&
        base + length > s_watch) {
      XELOGW("MetalUploadWatch INVALIDATE {:08X}+{:X} exact={}", base, length,
             exact_range);
    }
    shared_memory_->MemoryInvalidationCallback(base, length, exact_range,
                                               fire_global_watches);
    return true;
  }

  bool InvalidateLegacyTextures(uint32_t base, uint32_t length,
                                uint32_t* invalidated_entries) override {
    if (!texture_cache_) {
      return false;
    }
    *invalidated_entries = texture_cache_->InvalidateRange(
        base, length, texture_invalidation_scope_, "ram-write-publication");
    return true;
  }

 private:
  SharedMemory* shared_memory_;
  metal::MetalTextureCache* texture_cache_;
  metal::MetalTextureCache::InvalidationScope texture_invalidation_scope_;
};

// Concrete task-3.3 memexport destination-preparation target: forwards to the
// existing SharedMemory::RequestRange the direct call site used before.
class MetalMemexportPreparationTarget
    : public metal::MemexportPreparationTarget {
 public:
  explicit MetalMemexportPreparationTarget(SharedMemory* shared_memory)
      : shared_memory_(shared_memory) {}

  bool RequestDestinationRange(uint32_t base, uint32_t length) override {
    return shared_memory_ && shared_memory_->RequestRange(base, length);
  }

 private:
  SharedMemory* shared_memory_;
};

// Concrete task-3.3 memexport GPU-write publication target: forwards to the
// existing SharedMemory::RangeWrittenByGpu the direct call site used before.
class MetalMemexportPublicationTarget
    : public metal::MemexportPublicationTarget {
 public:
  explicit MetalMemexportPublicationTarget(SharedMemory* shared_memory)
      : shared_memory_(shared_memory) {}

  bool CanMarkRangeWrittenByGpu() const override {
    return shared_memory_ != nullptr;
  }

  void MarkRangeWrittenByGpu(uint32_t base, uint32_t length) override {
    // Clobber hunt (reopen 3.1): timeline of validity transitions on the
    // watched range, same env as the upload watch.
    const uint64_t s_watch = metal::GetMetalEnvFlags().upload_watch;
    if (s_watch && base < s_watch + SharedMemory::UploadWatchLength() &&
        base + length > s_watch) {
      XELOGW("MetalUploadWatch MARK-GPU-WRITTEN {:08X}+{:X}", base, length);
    }
    shared_memory_->RangeWrittenByGpu(base, length);
  }

 private:
  SharedMemory* shared_memory_;
};

// Concrete task-3.3 memexport RAM-convergence target: publishes the completed
// export's exact bytes from the shared buffer to guest RAM and invalidates
// overlapping legacy texture-cache entries (the same direct call the drain
// used before). It never touches shared-memory page validity -- the shared
// buffer is the authoritative source of the converged bytes and is left
// exactly as-is.
//
// The byte movement itself is delegated to MetalSharedMemory, which owns the
// backing and is therefore the only place that can prove whether destination
// and source are one allocation (zero-copy pre-gate task 4.2). This target
// keeps the invalidation and reports the shared memory's FACTUAL byte count --
// zero on a proven alias, `length` on a real mirror copy -- so nothing
// downstream has to infer copying from the backing mode.
class MetalMemexportConvergenceTarget
    : public metal::MemexportConvergenceTarget {
 public:
  MetalMemexportConvergenceTarget(CommandProcessor* command_processor,
                                  Memory* memory,
                                  MetalSharedMemory* shared_memory,
                                  metal::MetalTextureCache* texture_cache)
      : command_processor_(command_processor),
        memory_(memory),
        shared_memory_(shared_memory),
        texture_cache_(texture_cache) {}

  bool CopyBufferToRam(uint32_t base, uint32_t length,
                       uint32_t* invalidated_entries,
                       uint64_t* bytes_copied) override {
    // Every out parameter is defined on EVERY exit, including the early
    // failures below. A caller that read an untouched `bytes_copied` would be
    // reporting stack garbage as evidence of a publication.
    *invalidated_entries = 0;
    *bytes_copied = 0;
    if (!memory_ || !shared_memory_) {
      return false;
    }
    // Pre-write journal notify (fix-replay-guest-ram-rollback 1.2). Under the
    // diagnostic zero-copy alias the GPU already wrote these bytes at draw
    // execution, so the captured pre-image is unsound there — an accepted
    // limitation of two diagnostic-only modes coinciding; production mirror
    // mode captures before the only RAM write, this copy.
    if (owned_only_) {
      // A lazily armed record copies only the pages it still owns: the rest
      // were published on first touch, discarded by a host overwrite or
      // superseded, and RAM there may hold newer CPU data. Copying them from
      // the buffer again clobbered Banjo-Kazooie's command buffers and shader
      // microcode (ring allocator reusing export scratch) with exports routed.
      const uint64_t end = uint64_t(base) + length;
      for (const auto& [owned_start, owned_length] : *owned_only_) {
        uint64_t sub_start = std::max<uint64_t>(base, owned_start);
        uint64_t sub_end =
            std::min<uint64_t>(end, uint64_t(owned_start) + owned_length);
        if (sub_end <= sub_start) {
          continue;
        }
        uint32_t sub_length = uint32_t(sub_end - sub_start);
        if (command_processor_) {
          command_processor_->NotifyGuestRamWrite(uint32_t(sub_start),
                                                  sub_length);
        }
        metal::SharedBufferConvergenceOutcome published =
            pre_image_
                ? shared_memory_->ConvergeChangedWordsToRam(
                      uint32_t(sub_start), sub_length,
                      pre_image_->data() + (uint32_t(sub_start) -
                                            pre_image_base_))
                : shared_memory_->ConvergeRangeToRam(uint32_t(sub_start),
                                                     sub_length);
        *bytes_copied += published.bytes_copied;
        if (!published.converged) {
          return false;
        }
      }
    } else {
      if (command_processor_) {
        command_processor_->NotifyGuestRamWrite(base, length);
      }
      metal::SharedBufferConvergenceOutcome published =
          shared_memory_->ConvergeRangeToRam(base, length);
      *bytes_copied = published.bytes_copied;
      if (!published.converged) {
        // Missing backing, missing RAM mapping, or an alias claim the addresses
        // do not support: publish nothing and let the caller retain the
        // record.
        return false;
      }
    }
    if (texture_cache_) {
      // Task 5.3 proved the earlier RangeWrittenByGpu watch is equivalent in
      // normal mode, but trace playback unregisters that global watch and
      // skips queue draining. Keep this direct retirement globally so replayed
      // memexports cannot leave aliases or resolved bridges stale.
      *invalidated_entries = texture_cache_->InvalidateRange(
          base, length,
          metal::MetalTextureCache::InvalidationScope::kAllRepresentations,
          "lazy-publish");
    }
    return true;
  }

  // Restricts the next copies to these guest ranges (a lazily armed record's
  // still-owned pages); nullptr copies whole records.
  void SetOwnedOnly(const std::vector<std::pair<uint32_t, uint32_t>>* owned) {
    owned_only_ = owned;
  }

  // The owned-only copies of the next record move only the words that differ
  // from its pre-image (indexed from `base`); nullptr copies whole pages.
  void SetPreImage(uint32_t base, const std::vector<uint8_t>* pre_image) {
    pre_image_base_ = base;
    pre_image_ = pre_image;
  }

 private:
  CommandProcessor* command_processor_;
  Memory* memory_;
  MetalSharedMemory* shared_memory_;
  metal::MetalTextureCache* texture_cache_;
  const std::vector<std::pair<uint32_t, uint32_t>>* owned_only_ = nullptr;
  uint32_t pre_image_base_ = 0;
  const std::vector<uint8_t>* pre_image_ = nullptr;
};

// Snapshot-bridge lineage probe (XE_METAL_LINEAGE=<base hex>): writer-side half.
// Same base + strided-hash as the reader (metal_texture_cache.mm) so the
// resolve/writeback/drain events on the watched base share the fetch clock.
inline uint32_t xe_lineage_base() {
  return metal::GetMetalEnvFlags().lineage_base;
}
inline uint32_t xe_lineage_stridehash(const void* p, size_t n) {
  const uint8_t* b = static_cast<const uint8_t*>(p);
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < n; i += 37) h = (h ^ b[i]) * 16777619u;
  return h;
}

// Precise guest storage ranges of a texture fetch: base level(s) and mip chain
// as two DISJOINT ranges (mip_address is a separate pointer). Derived from the
// shared GetGuestTextureLayout, so compressed/tiled/linear/packed-mip/dimension
// semantics match the upload path exactly. Ends use 64-bit math clamped to
// UINT32_MAX so no address arithmetic wraps.
inline metal::FetchGuestRanges ComputeFetchGuestRangesUncached(const xenos::xe_gpu_texture_fetch_t& f);

// Direct-mapped memo keyed on all six fetch-constant dwords.
inline metal::FetchGuestRanges ComputeFetchGuestRanges(
    const xenos::xe_gpu_texture_fetch_t& f) {
  struct MemoEntry {
    uint32_t key[6];
    bool valid = false;
    metal::FetchGuestRanges ranges;
  };
  static constexpr uint32_t kMemoEntries = 512;
  thread_local std::vector<MemoEntry> memo(kMemoEntries);
  const uint32_t key[6] = {f.dword_0, f.dword_1, f.dword_2, f.dword_3, f.dword_4, f.dword_5};
  uint32_t h = 2166136261u;
  for (uint32_t k : key) {
    h = (h ^ k) * 16777619u;
  }
  MemoEntry& entry = memo[(h ^ (h >> 15)) & (kMemoEntries - 1)];
  if (entry.valid && std::memcmp(entry.key, key, sizeof(key)) == 0) {
    return entry.ranges;
  }
  entry.ranges = ComputeFetchGuestRangesUncached(f);
  std::memcpy(entry.key, key, sizeof(key));
  entry.valid = true;
  return entry.ranges;
}

inline metal::FetchGuestRanges ComputeFetchGuestRangesUncached(const xenos::xe_gpu_texture_fetch_t& f) {
  metal::FetchGuestRanges r;
  uint32_t w = 1, h = 1, d = 1;
  switch (f.dimension) {
    case xenos::DataDimension::k1D:
      w = f.size_1d.width + 1;
      break;
    case xenos::DataDimension::k2DOrStacked:
      w = f.size_2d.width + 1;
      h = f.size_2d.height + 1;
      d = f.stacked ? (f.size_2d.stack_depth + 1) : 1;
      break;
    case xenos::DataDimension::k3D:
      w = f.size_3d.width + 1;
      h = f.size_3d.height + 1;
      d = f.size_3d.depth + 1;
      break;
    case xenos::DataDimension::kCube:
      w = f.size_2d.width + 1;
      h = f.size_2d.height + 1;
      d = 6;
      break;
  }
  auto clamp_end = [](uint32_t begin, uint32_t size) -> uint32_t {
    uint64_t e = uint64_t(begin) + uint64_t(size);
    return e > 0xFFFFFFFFull ? 0xFFFFFFFFu : uint32_t(e);
  };
  texture_util::TextureGuestLayout lay = texture_util::GetGuestTextureLayout(
      f.dimension, f.pitch, w, h, d, f.tiled != 0, f.format,
      f.packed_mips != 0, /*has_base=*/true, f.mip_max_level);
  uint32_t base_addr = f.base_address << 12;
  r.base_begin = base_addr;
  r.base_end = clamp_end(base_addr, lay.base.level_data_extent_bytes);
  // The mip chain's page as the upload sees it: absent when normalization
  // drops it (a raw mip_max_level with no mip page used to yield a range at
  // physical 0), and the base page when level 0 is the packed tail.
  uint32_t mip_page = 0;
  texture_util::GetSubresourcesFromFetchConstant(
      f, nullptr, nullptr, nullptr, nullptr, &mip_page, nullptr, nullptr);
  if (f.mip_max_level > 0 && mip_page && lay.mips_total_extent_bytes) {
    uint32_t mip_addr = mip_page << 12;
    r.mip_begin = mip_addr;
    r.mip_end = clamp_end(mip_addr, lay.mips_total_extent_bytes);
  }
  return r;
}

// Entries inside the small fixed system view table.
constexpr uint32_t kSystemViewSharedMemorySRV = 0;
constexpr uint32_t kSystemViewNullUAV = 1;
// Shared memory as a writable UAV (u0, space0) for memexport draws — the
// top-level AB slot kAbUavSpace0 points here only while encoding a draw whose
// shader actually exports (non-exporting draws keep the null entry).
constexpr uint32_t kSystemViewSharedMemoryUAV = 2;
constexpr uint32_t kSystemViewEntryCount = 3;

// Texture view slots: one per live host texture view (legacy cache entries,
// shared-cache swizzle/sign views, render-target and resolve views). 4096 was
// exhausted by GTA IV's streamed set once the shared route kept its textures
// alive (every legacy lookup then untiled with no slot to keep the result:
// 42 ms/frame); both caches shed LRU entries as the headroom goes, so the
// size bounds the resident working set, not correctness. 16 bytes a slot.
constexpr uint32_t kViewBindlessHeapSlots = 16384;
// Unique samplers (one slot each, never evicted; the space is bounded by the
// sampler parameters). D3D12's heap holds 2000 and rolls over; 256 was hit in
// long sessions, turning every later new sampler into a skipped draw. Clamped
// to the device's argument-buffer sampler limit at heap creation.
constexpr uint32_t kSamplerBindlessHeapSlots = 2048;
// Per-draw constants for a whole open submission must fit: a frame of ~10k
// draws (NBA 2K11's arena light show) filled 32 MB inside one submission and
// dropped ~700k draws a session (sysconst-alloc), since ArenaAllocate can only
// wait for committed submissions.
constexpr uint32_t kUploadArenaSize = 128u * 1024 * 1024;
// XE_METAL_ARENA_SIZE=<bytes>: ring-stress override — a small ring forces
// constant wrapping/reclaim pressure in trace replay, turning any ring
// lifetime bug into a deterministic headless corruption vs the baselines.
inline uint32_t UploadArenaSize() {
  const char* v = std::getenv("XE_METAL_ARENA_SIZE");
  return v ? uint32_t(strtoul(v, nullptr, 10)) : kUploadArenaSize;
}

// A resolve joining a parent snapshot as a vertical strip: FindContainingSnapshot
// gives the row of the strip's adjusted destination base, which draw_util
// aligns down to a 32-row tile row, leaving the rest of the start row in the
// destination offset. Adds that offset to strip_y; false (no join) for an x
// offset, which is not a vertical strip. XE_METAL_STRIP_DEST_OFFSET=0 restores
// joining at the base row.
inline bool ApplyStripJoinDestOffset(const draw_util::ResolveInfo& resolve_info,
                              uint32_t& strip_y) {
  static const bool s_enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_STRIP_DEST_OFFSET"), true);
  if (!s_enabled) {
    return true;
  }
  const auto& dest = resolve_info.copy_dest_coordinate_info;
  if (dest.offset_x_div_8) {
    return false;
  }
  strip_y += uint32_t(dest.offset_y_div_8) << 3;
  return true;
}

inline bool MapPrimitiveType(xenos::PrimitiveType type, MTLPrimitiveType* out) {
  switch (type) {
    case xenos::PrimitiveType::kPointList:
      *out = MTLPrimitiveTypePoint;
      return true;
    case xenos::PrimitiveType::kLineList:
      *out = MTLPrimitiveTypeLine;
      return true;
    case xenos::PrimitiveType::kLineStrip:
      *out = MTLPrimitiveTypeLineStrip;
      return true;
    case xenos::PrimitiveType::kTriangleList:
      *out = MTLPrimitiveTypeTriangle;
      return true;
    case xenos::PrimitiveType::kTriangleStrip:
      *out = MTLPrimitiveTypeTriangleStrip;
      return true;
    case xenos::PrimitiveType::kRectangleList:
      // 3 guest vertices define a rectangle whose 4th corner (v3 = v0 + v2 - v1)
      // the guest GPU synthesizes. IssueDraw expands rect-lists through MSC
      // geometry emulation (the GS emits the true 4-corner rect) BEFORE reaching
      // MapPrimitiveType, so this is only hit as the fallback when the device
      // lacks mesh-shader support (or there's no pixel shader). Drawing 3 verts as
      // one triangle covers only half the screen with degenerate UVs, so skip
      // (render nothing) rather than draw garbage. See openspec
      // reduce-apple-gpu-frametime handoff.
      return false;
    case xenos::PrimitiveType::kTriangleFan:
      // No host triangle-fan primitive; IssueDraw expands it to a triangle list
      // with a generated index buffer. Report the target host primitive here.
      *out = MTLPrimitiveTypeTriangle;
      return true;
    default:
      // Quads and patches need primitive-processor conversion or geometry
      // emulation. Guest line loops are also intentionally not mapped here:
      // PP3-auto maps only the shared processor's host kLineStrip result.
      return false;
  }
}

// SwapIndicesInto (guest index byte-swap into the host arena) and IsPp1Routable
// (the routing predicate) are the shared production contracts, defined once in
// metal_primitive_processor.h so the device-free conformance test exercises the
// same code rather than a replica.


// XE_FRAME_PACING_CENSUS: the command-processor wait site of the current
// WaitForSubmission (-1 = untagged, e.g. a guest thread's lazy read; not
// counted), and the blocked time per site.
enum PacingWaitSite : int {
  kPacingInFlightCap,
  kPacingSyncWait,
  kPacingDrainNeed,
  kPacingDrainRequired,
  kPacingSwapRing,
  kPacingSeamDirect,
  kPacingWaitSiteCount,
};
// Defined in metal_command_processor.mm.
extern thread_local int tls_pacing_wait_site;
extern std::atomic<uint64_t> g_pacing_wait_site_ns[kPacingWaitSiteCount];
struct ScopedPacingWaitSite {
  int previous;
  explicit ScopedPacingWaitSite(int site) : previous(tls_pacing_wait_site) {
    tls_pacing_wait_site = site;
  }
  ~ScopedPacingWaitSite() { tls_pacing_wait_site = previous; }
};

// Monotonic clock for seam timing. Production-only; the accumulator itself is
// clock-free so the device-free tests feed synthetic deltas instead.
inline uint64_t SeamNowNs() {
  return uint64_t(std::chrono::duration_cast<std::chrono::nanoseconds>(
                      std::chrono::steady_clock::now().time_since_epoch())
                      .count());
}

constexpr bool kDepthEnabled = true;

inline bool FenceCommitEnabled() {
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_FENCE_COMMIT");
    return !(value && value[0] == '0' && !value[1]);
  }();
  return s_enabled;
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_CP_INTERNAL_H_
