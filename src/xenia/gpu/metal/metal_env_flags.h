/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_ENV_FLAGS_H_
#define XENIA_GPU_METAL_METAL_ENV_FLAGS_H_

#include <cstdint>
#include <cstdlib>
#include <cstring>

#include "xenia/gpu/metal/metal_edram_authority.h"

namespace xe {
namespace gpu {
namespace metal {

// Process-lifetime cache of XE_METAL_* environment switches referenced across
// multiple Metal translation units or call sites. Parsed once on first use so
// every consumer agrees on the same contract and hot loops never call getenv().
struct MetalEnvFlags {
  // Behavior / rollback switches (default ON unless disabled via env).
  bool stage3 = true;
  bool no_writeback = false;
  bool scaled_packed_color = true;
  bool scaled_16bit_color = true;
  bool scaled_cover_extended_fmt = true;
  bool scaled_raw_depth_cover = true;
  bool resolve_fused = true;
  bool resolve_clear_skip_pack = true;
  bool lazy_canonical_clear = true;
  bool attachment_clear_load = true;
  bool producer_index = true;
  bool residency_heap_coalesce = true;
  bool tex_route_signed = true;
  bool tex_1555 = true;
  bool dead_sign_serve = true;
  bool gpu_resolve_3d = true;
  bool raster_sync_memo_expand = true;
  bool resolve_null_cb_legacy = false;
  bool mip_zero_guard_live = false;
  bool packed16_fallback = false;
  bool d2c_real = false;
  bool sync_wait = false;
  bool tex_side_load = true;
  bool tex_side_load_force = false;
  int gpu_index_swap_mode = -1;  // -1: discrete GPUs only, 0: off, 1: all GPUs

  // Diagnostic / logging / census / trace switches (default OFF).
  bool resolve_log = false;
  bool resolve_log_all = false;
  bool untile_timing = false;
  bool lazy_order_census = false;
  bool lazy_order_census_selftest = false;
  bool zpd_trace = false;
  bool shared_resolve_sentinel = false;
  bool resolve_forward_log = false;
  bool canonical_sync_log = false;
  bool producer_index_verify = false;
  bool direct_color_verify = false;
  bool overwrite_log = false;
  bool clear_load_log = false;
  bool msaa_stencil_census = false;
  bool msaa_clear_fold_log = false;
  bool hostread_log = false;
  bool gamma_parity = false;
  bool sampler_census = false;
  bool rt_consumer_all = false;
  bool expo_trace = false;
  bool probe_resolve = false;

  // Numeric diagnostic parameters.
  uint32_t lineage_base = 0;
  int64_t draw_trace = -1;
  uint64_t upload_watch = 0;
  uint32_t dump_snapshot = 0;
  uint64_t expo_trace_hash = 0;
  uint32_t probe_resolve_base = 0;
};

inline const MetalEnvFlags& GetMetalEnvFlags() {
  static const MetalEnvFlags kFlags = []() {
    auto flag_on = [](const char* name) {
      return ParseMetalEnvironmentFlag(std::getenv(name), true);
    };
    auto not_exact_zero = [](const char* name) {
      const char* v = std::getenv(name);
      return !(v && v[0] == '0' && !v[1]);
    };
    auto is_set = [](const char* name) { return std::getenv(name) != nullptr; };

    MetalEnvFlags f;
    if (const char* v = std::getenv("XE_METAL_STAGE3")) {
      f.stage3 = v[0] != '0';
    }
    f.no_writeback = is_set("XE_METAL_NO_WRITEBACK");
    f.scaled_packed_color = flag_on("XE_METAL_SCALED_PACKED_COLOR");
    f.scaled_16bit_color = flag_on("XE_METAL_SCALED_16BIT_COLOR");
    f.scaled_cover_extended_fmt = flag_on("XE_METAL_SCALED_COVER_EXTENDED_FMT");
    f.scaled_raw_depth_cover = flag_on("XE_METAL_SCALED_RAW_DEPTH_COVER");
    f.resolve_fused = flag_on("XE_METAL_RESOLVE_FUSED");
    f.resolve_clear_skip_pack = flag_on("XE_METAL_RESOLVE_CLEAR_SKIP_PACK");
    f.lazy_canonical_clear = flag_on("XE_METAL_LAZY_CANONICAL_CLEAR");
    f.attachment_clear_load = flag_on("XE_METAL_ATTACHMENT_CLEAR_LOAD");
    f.producer_index = not_exact_zero("XE_METAL_PRODUCER_INDEX");
    f.residency_heap_coalesce = flag_on("XE_METAL_RESIDENCY_HEAP_COALESCE");
    f.tex_route_signed = not_exact_zero("XE_METAL_TEX_ROUTE_SIGNED");
    f.tex_1555 = not_exact_zero("XE_METAL_TEX_1555");
    f.dead_sign_serve = flag_on("XE_METAL_DEAD_SIGN_SERVE");
    f.gpu_resolve_3d = flag_on("XE_METAL_GPU_RESOLVE_3D");
    f.raster_sync_memo_expand = flag_on("XE_METAL_RASTER_SYNC_MEMO_EXPAND");
    f.resolve_null_cb_legacy = is_set("XE_METAL_RESOLVE_NULL_CB_LEGACY");
    f.mip_zero_guard_live = is_set("XE_METAL_MIP_ZERO_GUARD_LIVE");
    f.packed16_fallback = is_set("XE_METAL_PACKED16_FALLBACK");
    f.d2c_real = is_set("XE_METAL_D2C_REAL");
    f.sync_wait = is_set("XE_METAL_SYNC_WAIT");
    if (const char* v = std::getenv("XE_METAL_TEX_SIDE_LOAD")) {
      f.tex_side_load = !(v[0] == '0' && !v[1]);
      f.tex_side_load_force = v[0] == '2' && !v[1];
    }
    if (const char* v = std::getenv("XE_METAL_GPU_INDEX_SWAP")) {
      f.gpu_index_swap_mode = std::strcmp(v, "0") != 0 ? 1 : 0;
    }

    if (const char* v = std::getenv("XE_METAL_RESOLVE_LOG")) {
      f.resolve_log = true;
      f.resolve_log_all = v[0] == '2';
    }
    f.untile_timing = is_set("XE_METAL_UNTILE_TIMING");
    if (const char* v = std::getenv("XE_METAL_LAZY_ORDER_CENSUS")) {
      f.lazy_order_census = true;
      f.lazy_order_census_selftest = std::strcmp(v, "selftest") == 0;
    }
    f.zpd_trace = is_set("XE_METAL_ZPD_TRACE");
    f.shared_resolve_sentinel = is_set("XE_METAL_SHARED_RESOLVE_SENTINEL");
    f.resolve_forward_log = is_set("XE_METAL_RESOLVE_FORWARD_LOG");
    f.canonical_sync_log = is_set("XE_METAL_CANONICAL_SYNC_LOG");
    f.producer_index_verify = is_set("XE_METAL_PRODUCER_INDEX_VERIFY");
    f.direct_color_verify = is_set("XE_METAL_DIRECT_COLOR_VERIFY");
    f.overwrite_log = is_set("XE_METAL_OVERWRITE_LOG");
    f.clear_load_log = is_set("XE_METAL_CLEAR_LOAD_LOG");
    f.msaa_stencil_census = is_set("XE_METAL_MSAA_STENCIL_CENSUS");
    f.msaa_clear_fold_log = is_set("XE_METAL_MSAA_CLEAR_FOLD_LOG");
    f.hostread_log = is_set("XE_METAL_HOSTREAD_LOG");
    f.gamma_parity = is_set("XE_METAL_GAMMA_PARITY");
    f.sampler_census = is_set("XE_METAL_SAMPLER_CENSUS");
    f.rt_consumer_all = is_set("XE_METAL_RT_CONSUMER_ALL");
    if (const char* v = std::getenv("XE_METAL_EXPO_TRACE")) {
      f.expo_trace = true;
      f.expo_trace_hash = std::strtoull(v, nullptr, 16);
    }
    if (const char* v = std::getenv("XE_METAL_PROBE_RESOLVE")) {
      f.probe_resolve = true;
      f.probe_resolve_base = uint32_t(std::strtoul(v, nullptr, 16));
    }

    if (const char* v = std::getenv("XE_METAL_LINEAGE")) {
      f.lineage_base = uint32_t(std::strtoul(v, nullptr, 16));
    }
    if (const char* v = std::getenv("XE_METAL_DRAW_TRACE")) {
      f.draw_trace = std::strtoll(v, nullptr, 10);
    }
    if (const char* v = std::getenv("XE_METAL_UPLOAD_WATCH")) {
      f.upload_watch = std::strtoull(v, nullptr, 16);
    }
    if (const char* v = std::getenv("XE_METAL_DUMP_SNAPSHOT")) {
      f.dump_snapshot = uint32_t(std::strtoul(v, nullptr, 16));
    }
    return f;
  }();
  return kFlags;
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_ENV_FLAGS_H_
