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
DECLARE_bool(metal_rect_vs_discrete_title_on);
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

// how much resolve-written texture traffic is served from live snapshots
// (metal_scale_coverage_census.h). Counts only.
inline bool ScaleCoverageCensusEnabled() {
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_SCALE_CENSUS");
    return value && value[0] == '1' && value[1] == '\0';
  }();
  return s_enabled;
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

// Snapshot-bridge lineage probe (XE_METAL_LINEAGE=<base hex>): writer-side half.
// Same base + strided-hash as the reader (metal_texture_cache.mm) so the
// resolve/writeback/drain events on the watched base share the fetch clock.
inline uint32_t xe_lineage_base() {
  return metal::GetMetalEnvFlags().lineage_base;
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
  uint32_t pitch = f.pitch;
  uint32_t mip_max_level = f.mip_max_level;
  switch (f.dimension) {
    case xenos::DataDimension::k1D:
      if (f.size_1d.width >= xenos::kTexture2DCubeMaxWidthHeight) {
        uint32_t total = f.size_1d.width + 1;
        uint32_t rows = (total + xenos::kTexture2DCubeMaxWidthHeight - 1) /
                        xenos::kTexture2DCubeMaxWidthHeight;
        w = xenos::kTexture2DCubeMaxWidthHeight;
        h = std::min(rows, xenos::kTexture1DWideMaxRows);
        pitch = xenos::kTexture2DCubeMaxWidthHeight >> 5;
        mip_max_level = 0;
      } else {
        w = f.size_1d.width + 1;
      }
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
      f.dimension, pitch, w, h, d, f.tiled != 0, f.format,
      f.packed_mips != 0, /*has_base=*/true, mip_max_level);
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


}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_CP_INTERNAL_H_
