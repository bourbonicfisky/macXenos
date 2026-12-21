/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_cp_internal.h"

namespace xe {
namespace gpu {
namespace metal {

namespace {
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


}  // namespace

// IssueCopy's diagnostic log switches, read once: getenv on every resolve
// showed in the CP-thread profile (GTA IV on the Mac Pro).
static bool IssueCopyWbGateLog() {
  static const bool s_enabled = std::getenv("XE_METAL_WB_GATE_LOG") != nullptr;
  return s_enabled;
}
static bool IssueCopyGpuResolveLog() {
  static const bool s_enabled =
      std::getenv("XE_METAL_GPU_RESOLVE_LOG") != nullptr;
  return s_enabled;
}
static bool IssueCopyResolveForwardLog() {
  return metal::GetMetalEnvFlags().resolve_forward_log;
}
static bool IssueCopyCanonicalSyncLog() {
  return metal::GetMetalEnvFlags().canonical_sync_log;
}

struct MetalCommandProcessor::ColorResolveWritebackContext {
  uint32_t rw = 0;
  uint32_t rh = 0;
  uint32_t span_base = 0;
  uint32_t span_row_length = 0;
  uint32_t span_rows = 0;
  uint32_t span_pitch = 0;
  uint32_t strip_y_offset = 0;
  uint32_t dest_int_bits = 0;
  uint64_t dest_pixel_format = 0;
  float exp_bias_scale = 1.0f;
  bool canonical_resolve = false;
  bool canonical_prepared = false;
  bool canonical_raw_copy = false;
  bool shared_resolve_route = false;
  bool resolved = false;
  bool lazy_wb_color = false;
  bool color_snap_deferred_outer = false;
  uint32_t lazy_extent_bytes = 0;
  uint32_t lazy_pitch_aligned = 0;
  uint32_t lazy_ox = 0;
  uint32_t lazy_oy = 0;
  void* parent_snap = nullptr;
  void* snap = nullptr;
  void* assembly_snap = nullptr;
  uint32_t assembly_base = 0;
  uint32_t assembly_pitch = 0;
  uint32_t assembly_x = 0;
};

struct MetalCommandProcessor::DepthResolveWritebackContext {
  uint32_t rw = 0;
  uint32_t rh = 0;
  uint32_t strip_x_offset = 0;
  uint32_t strip_y_offset = 0;
  bool is_float24 = false;
  bool resolved = false;
  bool lazy_wb_depth = false;
  bool s_no_writeback_d = false;
  bool depth_snap_deferred = false;
  uint32_t lazy_d_extent_bytes = 0;
  uint32_t lazy_d_pitch_aligned = 0;
  uint32_t lazy_d_ox = 0;
  uint32_t lazy_d_oy = 0;
  void* snap = nullptr;
};

void MetalCommandProcessor::IssueCopyColorWriteback(
    const draw_util::ResolveInfo& resolve_info,
    const ColorResolveWritebackContext& ctx) {
  const uint32_t rw = ctx.rw;
  const uint32_t rh = ctx.rh;
  const uint32_t span_base = ctx.span_base;
  const uint32_t span_row_length = ctx.span_row_length;
  const uint32_t span_rows = ctx.span_rows;
  const uint32_t span_pitch = ctx.span_pitch;
  const uint32_t strip_y_offset = ctx.strip_y_offset;
  const uint32_t dest_int_bits = ctx.dest_int_bits;
  const uint64_t dest_pixel_format = ctx.dest_pixel_format;
  const float exp_bias_scale = ctx.exp_bias_scale;
  const bool canonical_resolve = ctx.canonical_resolve;
  const bool canonical_prepared = ctx.canonical_prepared;
  const bool canonical_raw_copy = ctx.canonical_raw_copy;
  const bool shared_resolve_route = ctx.shared_resolve_route;
  const bool resolved = ctx.resolved;
  const bool lazy_wb_color = ctx.lazy_wb_color;
  bool color_snap_deferred_outer = ctx.color_snap_deferred_outer;
  const uint32_t lazy_extent_bytes = ctx.lazy_extent_bytes;
  const uint32_t lazy_pitch_aligned = ctx.lazy_pitch_aligned;
  const uint32_t lazy_ox = ctx.lazy_ox;
  const uint32_t lazy_oy = ctx.lazy_oy;
  void* const parent_snap = ctx.parent_snap;
  void* const snap = ctx.snap;
  void* const assembly_snap = ctx.assembly_snap;
  const uint32_t assembly_base = ctx.assembly_base;
  const uint32_t assembly_pitch = ctx.assembly_pitch;
  const uint32_t assembly_x = ctx.assembly_x;
  const auto& dc_lazy = resolve_info.copy_dest_coordinate_info;
  // Stage-3 slice: SMALL resolves also write back into REAL guest memory
  // at frame end. JC2's auto-exposure loop is CPU-side: the game reads
  // the resolved 1x1 luminance from RAM to compute the next frame's
  // exposure constant — snapshot-only resolves leave that RAM unwritten.
  const bool s_no_writeback = metal::GetMetalEnvFlags().no_writeback;
  // STAGE 3 (default ON; XE_METAL_STAGE3=0 disables): write back at
  // EVERY size — the composite's temporal history buffer (3.7MB) and
  // the G-buffer dests all live in guest RAM; fetches read RAM (color
  // bridge retired). Viable since the copy_dest_swap fix: the scatter
  // now matches hardware channel order, and SF4's x-offset column
  // resolves REQUIRE exact-address placement (the bridge can't).
  const bool s_stage3 = metal::GetMetalEnvFlags().stage3;
  const uint64_t wb_cap =
      s_stage3 ? UINT32_MAX : 256u * 1024u;
  const uint32_t dest_format =
      uint32_t(resolve_info.copy_dest_info.copy_dest_format);
  const FormatInfo& wb_format_info =
      *FormatInfo::Get(xenos::TextureFormat(dest_format));
  const bool convert_to_1111 =
      resolve_info.rb_copy_control.copy_command ==
      xenos::CopyCommand::kConvertTo1111;
  const uint32_t wb_bpp = convert_to_1111
                              ? wb_format_info.bytes_per_block()
                              : (wb_format_info.bits_per_pixel >> 3u);
  const uint32_t wb_bpp_log2 = wb_bpp ? xe::log2_floor(wb_bpp) : 0u;
  const bool canonical_packed = canonical_resolve && canonical_prepared;
  const bool legacy_blit_format =
      dest_pixel_format == MetalRenderTargetCache::kColorFormat ||
      dest_pixel_format == uint64_t(MTLPixelFormatR32Float) ||
      dest_pixel_format == uint64_t(MTLPixelFormatRGBA16Float);
  // At a draw resolution scale the snapshot is scaled, so only the
  // canonical kernel (which reads representative pixels) can write guest
  // memory; the snapshot blit is a 1x-only source.
  const bool snap_identity_swizzle =
      !snap ||
      (((__bridge id<MTLTexture>)snap).swizzle.red == MTLTextureSwizzleRed &&
       ((__bridge id<MTLTexture>)snap).swizzle.blue == MTLTextureSwizzleBlue);
  const bool writeback_source_available =
      canonical_packed ||
      (resolved && snap && snap_identity_swizzle && legacy_blit_format &&
       draw_resolution_scale_x_ == 1 && draw_resolution_scale_y_ == 1);
  // TASK 6.3: which gate decides whether the INCUMBENT writes this
  // destination. The byte comparison showed Metal leaves the implicated
  // wide-pitch dest ~98.7% zero, so "baseline" there may be UNWRITTEN
  // memory rather than correct output -- in which case the shared route
  // is not producing wrong pixels, it is producing pixels where the
  // incumbent produces none.
  if (IssueCopyWbGateLog()) {
    // Materialization coverage: what Metal PREPARED for this resolve
    // versus the source rect the shared shader will read. If the shader
    // reads tiles outside the prepared span, it reads whatever the
    // canonical buffer happens to hold.
    XELOGW(
        "MetalWbSpan dest={:08X} prepared_span(base={} row_len={} "
        "rows={} pitch={}) edram(base={} pitch={}) src_off=({},{}) "
        "rect={}x{}",
        resolve_info.copy_dest_base, span_base, span_row_length,
        span_rows, span_pitch,
        uint32_t(resolve_info.color_edram_info.base_tiles),
        uint32_t(resolve_info.color_edram_info.pitch_tiles),
        uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8) << 3,
        uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8) << 3,
        rw, rh);
  }
  if (IssueCopyWbGateLog()) {
    const uint64_t wb_bytes = uint64_t(rw) * rh * wb_bpp;
    XELOGW(
        "MetalWbGate dest={:08X} {}x{} bpp={} bytes={} cap={} "
        "src_avail={} canonical_packed={} resolved={} snap={} "
        "legacy_fmt={} no_wb={} size_ok={} => encodes={}",
        resolve_info.copy_dest_base, rw, rh, wb_bpp, wb_bytes, wb_cap,
        writeback_source_available ? 1 : 0, canonical_packed ? 1 : 0,
        resolved ? 1 : 0, snap ? 1 : 0, legacy_blit_format ? 1 : 0,
        s_no_writeback ? 1 : 0, wb_bytes <= wb_cap ? 1 : 0,
        (writeback_source_available && !s_no_writeback &&
         wb_bytes <= wb_cap &&
         (canonical_packed || legacy_blit_format))
            ? 1
            : 0);
  }
  if (lazy_wb_color && resolved) {
    DeferredSnapshotWriteback rec;
    rec.snapshot = snap;
    rec.guest_addr = resolve_info.copy_dest_base;
    rec.extent_start = resolve_info.copy_dest_extent_start;
    rec.extent_length = resolve_info.copy_dest_extent_length;
    rec.extent_bytes = lazy_extent_bytes;
    rec.width = rw;
    rec.height = rh;
    rec.strip_y_offset = strip_y_offset;
    rec.dest_pitch_aligned = lazy_pitch_aligned;
    rec.dest_offset_x = lazy_ox;
    rec.dest_offset_y = lazy_oy;
    rec.dest_height_aligned =
        uint32_t(dc_lazy.height_aligned_div_32) << 5;
    rec.dest_format = dest_format;
    rec.dest_bpp_log2 = wb_bpp_log2;
    rec.dest_endian =
        uint32_t(resolve_info.copy_dest_info.copy_dest_endian);
    rec.dest_number =
        ResolveNumberFormatEnabled()
            ? uint32_t(resolve_info.copy_dest_info.copy_dest_number)
            : 0u;
    rec.layout_swap_rb =
        uint32_t(resolve_info.copy_dest_info.copy_dest_swap);
    rec.is_depth = 0u;
    rec.depth_is_float24 = 0u;
    rec.draw_index = trace_draw_index_;
    rec.enqueue_swap = swap_count_;
    rec.authority_sequence = ++memory_authority_sequence_;
    rec.full_rect_geometry =
        dc_lazy.offset_x_div_8 == 0 && dc_lazy.offset_y_div_8 == 0 &&
        (uint32_t(dc_lazy.pitch_aligned_div_32) << 5) == rw;
    RegisterDeferredSnapshotWriteback(rec);
    if (dest_pixel_format == MetalRenderTargetCache::kColorFormat) {
      ram_color_layouts_[resolve_info.copy_dest_base] = RamColorLayout{
          uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
          uint32_t(resolve_info.copy_dest_info.copy_dest_swap),
          resolve_snapshot_generation_[resolve_info.copy_dest_base]};
    }
    if (texture_cache_) {
      texture_cache_->MarkResolvedTargetRamBacked(
          resolve_info.copy_dest_base, rw, rh, rec.full_rect_geometry,
          rec.dest_endian,
          (lazy_ox == 0 && lazy_oy == 0) ? lazy_pitch_aligned : 0u,
          rec.dest_format);
      if (assembly_snap) {
        texture_cache_->RegisterScaledAssembly(
            assembly_base, assembly_snap, assembly_pitch, rh, assembly_x,
            rw, resolve_info.copy_dest_extent_start,
            resolve_info.copy_dest_extent_length, rec.dest_endian);
      }
      if (parent_snap) {
        texture_cache_->ExtendResolvedTargetCoverage(
            snap, strip_y_offset, rh, resolve_info.copy_dest_extent_start,
            resolve_info.copy_dest_extent_length, rec.dest_endian);
      }
    }
  } else if (writeback_source_available && !s_no_writeback &&
             uint64_t(rw) * rh * wb_bpp <= wb_cap &&
             (canonical_packed || legacy_blit_format)) {
    id<MTLDevice> wb_device = (__bridge id<MTLDevice>)
        static_cast<xe::ui::metal::MetalProvider*>(
            graphics_system_->provider())
            ->device();
    // SHARED RESOLVE ROUTE (XE_METAL_SHARED_RESOLVE, default OFF): the
    // cross-backend copy shader writes EDRAM straight to the guest tiled
    // destination in the shared buffer, exactly as D3D12/Vulkan do. When
    // it dispatches, the record is GPU-current and no staging buffer or
    // CPU scatter is created; when it declines (unsupported shader index,
    // uncommitted destination, pipelines unavailable) the existing paths
    // below run unchanged.
    bool shared_resolve_dispatched = false;
    if (!canonical_packed && IssueCopyGpuResolveLog()) {
      // The legacy-blit writeback: never GPU-current, so every draw
      // sampling its range commits and waits (Tomb Raider: 32 a frame).
      XELOGW(
          "MetalLegacyWriteback draw={} base={:08X} {}x{} bpp={} fmt={} "
          "canonical_resolve={} canonical_prepared={} legacy_blit={}",
          trace_draw_index_, resolve_info.copy_dest_base, rw, rh, wb_bpp,
          dest_format, canonical_resolve ? 1 : 0,
          canonical_prepared ? 1 : 0, legacy_blit_format ? 1 : 0);
    }
    // Array / slice destinations cannot take the canonical scatter;
    // they take the shared resolve shaders even with the general
    // switch off (XE_METAL_SHARED_RESOLVE_ARRAYS=0 drops them back to
    // the CPU writeback). Decided above, before the canonical pack.
    if (shared_resolve_route) {
      if (canonical_prepared) {
        shared_resolve_dispatched =
            DispatchSharedResolveCopy(resolve_info);
      } else {
        static uint32_t s_gate_logs = 0;
        if (s_gate_logs++ < 8) {
          XELOGW(
              "MetalSharedResolve: gate closed (canonical_prepared=0, "
              "canonical_resolve={}) dest={:08X}",
              canonical_resolve ? 1 : 0, resolve_info.copy_dest_base);
        }
      }
    }
    // STAGE B eligibility (XE_METAL_GPU_RESOLVE, default OFF). Every
    // condition is a proof obligation; anything unproven falls back to
    // the staging + CPU-scatter path, which is always correct.
    const auto& dc_pre = resolve_info.copy_dest_coordinate_info;
    uint32_t scatter_extent_bytes =
        resolve_info.copy_dest_extent_start -
        resolve_info.copy_dest_base +
        resolve_info.copy_dest_extent_length;
    bool scatter_eligible = false;
    id<MTLBuffer> shared_scatter_buffer = nil;
    // Wave 4C: 3D/array/slice GPU resolve scatter (XE_METAL_GPU_RESOLVE_3D=0
    // rolls back to CPU staging for 3D destinations at scale > 1).
    const bool s_gpu_resolve_3d = metal::GetMetalEnvFlags().gpu_resolve_3d;
    const bool allow_3d_scatter =
        s_gpu_resolve_3d ||
        (!resolve_info.copy_dest_info.copy_dest_array &&
         !resolve_info.copy_dest_info.copy_dest_slice);
    // The shared route already wrote the destination; the bespoke
    // scatter must not also run for the same resolve (nor for
    // kConvertTo1111, which only has a shared compute shader).
    if (!shared_resolve_dispatched && !convert_to_1111 &&
        GpuResolveScatterEnabled() &&
        canonical_packed && shared_memory_ &&
        scatter_extent_bytes && allow_3d_scatter) {
      shared_scatter_buffer =
          (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
      auto dest_range = metal::GuestRange::FromBaseLength(
          resolve_info.copy_dest_base, scatter_extent_bytes);
      if (shared_scatter_buffer && dest_range &&
          uint64_t(resolve_info.copy_dest_base) + scatter_extent_bytes <=
              shared_scatter_buffer.length) {
        // WRITER ORDERING, the same precondition a memexport store must
        // satisfy: this scatter writes the shared buffer, so an older
        // overlapping producer whose drain lands afterwards would
        // overwrite it (unrecoverably when the buffer aliases RAM).
        // Conservative: ANY overlapping pending producer disqualifies
        // the scatter rather than trying to order against it here.
        // Stage 2 (optimize-metal-gpu-resident-resolve-coherence): an
        // unpublished GPU-resident record under the destination no
        // longer refuses the scatter. Both writers land in the shared
        // buffer in command order, publication walks records in
        // authority-sequence order (older first), the validity bits keep
        // RequestRange from uploading stale RAM over the older bytes,
        // and the straddler refresh already excludes pending
        // GPU-current spans. Staging resolves and memexports still
        // refuse (their bytes are not in the buffer in command order).
        // XE_METAL_GPU_RESOLVE_OVERLAP=0 restores the old refusal.
        static const bool s_overlap_gpu_current = [] {
          const char* v = std::getenv("XE_METAL_GPU_RESOLVE_OVERLAP");
          return !(v && v[0] == '0' && !v[1]);
        }();
        // A pending memexport under the destination is buffer-resident
        // in command order too (the export wrote the shared buffer on
        // the GPU; its RAM convergence copies from the buffer), so it
        // orders the same way. Without this the JC2 lighting chain's
        // resolve into the export region took the host-staged path and
        // every consumer of it awaited the frame (one 6 ms boundary
        // per frame). XE_METAL_GPU_RESOLVE_OVERLAP_MEMEXPORT=0 refuses.
        static const bool s_overlap_memexport = [] {
          const char* v =
              std::getenv("XE_METAL_GPU_RESOLVE_OVERLAP_MEMEXPORT");
          return !(v && v[0] == '0' && !v[1]);
        }();
        bool overlapping_pending = false;
        for (const metal::PendingProducer& p :
             SnapshotPendingProducers()) {
          if (!p.range.Overlaps(*dest_range)) {
            continue;
          }
          if (s_overlap_gpu_current &&
              p.state == metal::TransitState::kGpuCurrentShared) {
            continue;
          }
          if (s_overlap_gpu_current && s_overlap_memexport &&
              p.state == metal::TransitState::kPendingMemexport) {
            continue;
          }
          overlapping_pending = true;
          break;
        }
        // DIAGNOSTIC BISECT (XE_METAL_GPU_RESOLVE_FULLRECT=1): restrict
        // the scatter to full-rect, offset-zero destinations to test
        // whether offset/strip destinations are the divergence source.
        static const bool s_fullrect_only =
            std::getenv("XE_METAL_GPU_RESOLVE_FULLRECT") != nullptr;
        const bool full_rect_dest =
            dc_pre.offset_x_div_8 == 0 && dc_pre.offset_y_div_8 == 0 &&
            (uint32_t(dc_pre.pitch_aligned_div_32) << 5) == rw;
        // Bisect lever: XE_METAL_SCATTER_SKIP_BASE=<hex,...> sends the
        // named destinations to the staging + CPU-scatter path.
        static const char* s_scatter_skip_env =
            std::getenv("XE_METAL_SCATTER_SKIP_BASE");
        bool scatter_skipped = false;
        if (s_scatter_skip_env) {
          for (const char* sp = s_scatter_skip_env; *sp;) {
            char* end;
            uint32_t v = uint32_t(strtoul(sp, &end, 16));
            if (end == sp) {
              break;
            }
            if (v == resolve_info.copy_dest_base) {
              scatter_skipped = true;
              break;
            }
            sp = (*end == ',') ? end + 1 : end;
          }
        }
        scatter_eligible = !overlapping_pending && !scatter_skipped &&
                           (!s_fullrect_only || full_rect_dest);
        if (scatter_eligible &&
            !shared_memory_->RequestRange(
                resolve_info.copy_dest_extent_start,
                resolve_info.copy_dest_extent_length)) {
          // Commit the destination pages from RAM BEFORE the kernel,
          // exactly as the shared route does: the extent's tiled
          // ALIGNMENT PADDING is never written by the scatter, and an
          // uncommitted buffer leaves stale bytes there that
          // edge-sampling consumers read (SF4 10581: a deterministic
          // 74-px route-only residual).
          scatter_eligible = false;
        }
        if (IssueCopyGpuResolveLog()) {
          XELOGW(
              "MetalGpuScatter draw={} base={:08X} {}x{} bpp={} "
              "bpp_log2={} pitch_aligned={} off=({},{}) extent={} "
              "endian={} swap={} fmt={} raw={} 64bpp={} msaa={} "
              "sample_select={} eligible={} full_rect={}",
              trace_draw_index_, resolve_info.copy_dest_base, rw, rh,
              wb_bpp, wb_bpp_log2,
              uint32_t(dc_pre.pitch_aligned_div_32) << 5,
              uint32_t(dc_pre.offset_x_div_8) << 3,
              uint32_t(dc_pre.offset_y_div_8) << 3, scatter_extent_bytes,
              uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
              uint32_t(resolve_info.copy_dest_info.copy_dest_swap),
              dest_format, canonical_raw_copy ? 1 : 0,
              resolve_info.color_edram_info.format_is_64bpp ? 1 : 0,
              uint32_t(resolve_info.color_edram_info.msaa_samples),
              uint32_t(dc_pre.copy_sample_select),
              scatter_eligible ? 1 : 0, full_rect_dest ? 1 : 0);
        }
      }
    }
    // The shared route already wrote the destination; like the bespoke
    // scatter it needs NO staging buffer and NO CPU scatter. Without
    // this the route is ADDITIVE -- both paths run, guest RAM is still
    // written by the CPU scatter, and any "identical output" result is
    // trivially true because the OLD path produced it.
    const bool gpu_resident_resolve =
        shared_resolve_dispatched || scatter_eligible;
    id<MTLBuffer> staging =
        (gpu_resident_resolve || convert_to_1111 || !wb_bpp)
            ? nil
            : [wb_device newBufferWithLength:size_t(rw) * rh * wb_bpp
                                     options:MTLResourceStorageModeShared];
    MetalRenderTargetCache::CanonicalScatterDest scatter_dest{
        resolve_info.copy_dest_base,
        // SAME fallback the CPU scatter applies: a zero aligned pitch
        // means "derive it from the width". Passing the raw zero through
        // makes every outer-tile term vanish and scatters the whole
        // surface to wrong addresses.
        (uint32_t(dc_pre.pitch_aligned_div_32) << 5)
            ? (uint32_t(dc_pre.pitch_aligned_div_32) << 5)
            : ((rw + 31u) & ~31u),
        uint32_t(dc_pre.offset_x_div_8) << 3,
        uint32_t(dc_pre.offset_y_div_8) << 3,
        scatter_extent_bytes,
        resolve_info.copy_dest_info.copy_dest_array != 0,
        (uint32_t(dc_pre.height_aligned_div_32) << 5)
            ? (uint32_t(dc_pre.height_aligned_div_32) << 5)
            : ((rh + 31u) & ~31u),
        uint32_t(resolve_info.copy_dest_info.copy_dest_slice)};
    PrepareTransferCommandBuffer(uint32_t(metal::MetalTransferSite::kResolve));
    // Resolve forwarding: the scatter also writes the shared texture
    // cache's texture of this destination, which then needs no reload.
    MetalSharedTextureCache::ResolveForwardTarget forward_target;
    MetalRenderTargetCache::ResolveForward forward;
    const bool forwarding =
        scatter_eligible && !scatter_dest.is_3d && canonical_packed &&
        shared_texture_cache_ && !trace_writer_.is_open() &&
        shared_texture_cache_->FindResolveForward(
            scatter_dest.dest_base, scatter_dest.dest_pitch_aligned,
            wb_bpp_log2, scatter_dest.dest_offset_x,
            scatter_dest.dest_offset_y, rw, rh,
            scatter_dest.dest_extent_bytes, &forward_target);
    if (!forwarding && IssueCopyResolveForwardLog()) {
      static uint32_t s_forward_logs = 0;
      if (s_forward_logs++ < 300 || (s_forward_logs & 31u) == 0) {
        XELOGI("MetalResolveForward path dest={:08X} {}x{} scatter={} "
               "canonical_packed={} shared_dispatched={}",
               resolve_info.copy_dest_base, rw, rh,
               scatter_eligible ? 1 : 0, canonical_packed ? 1 : 0,
               shared_resolve_dispatched ? 1 : 0);
      }
    }
    if (forwarding) {
      forward.texture = forward_target.mtl_texture;
      forward.kind = forward_target.kind;
      forward.endian = forward_target.endian;
      forward.width = forward_target.width;
      forward.height = forward_target.height;
      forward.origin_y = forward_target.origin_y;
    }
    if (staging || gpu_resident_resolve) {
      bool writeback_encoded = false;
      if (shared_resolve_dispatched) {
        // Already resolved by the shared cross-backend shader straight
        // into the shared buffer at guest tiled addresses: no second
        // kernel, no staging, no CPU scatter.
        writeback_encoded = true;
      } else if (canonical_packed) {
        if (color_snap_deferred_outer && scatter_eligible) {
          writeback_encoded =
              render_target_cache_->ResolveCanonicalColorFused(
                  frame_command_buffer_,
                  resolve_info.color_edram_info.base_tiles,
                  resolve_info.color_edram_info.pitch_tiles,
                  uint32_t(resolve_info.color_edram_info.msaa_samples),
                  resolve_info.color_edram_info.format,
                  resolve_info.color_edram_info.format_is_64bpp != 0,
                  uint32_t(resolve_info.coordinate_info
                               .edram_offset_x_div_8)
                      << 3,
                  uint32_t(resolve_info.coordinate_info
                               .edram_offset_y_div_8)
                      << 3,
                  uint32_t(resolve_info.copy_dest_coordinate_info
                               .copy_sample_select),
                  resolve_info.copy_dest_info.copy_dest_swap != 0,
                  exp_bias_scale, dest_format, wb_bpp_log2,
                  uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
                  canonical_raw_copy, snap, dest_pixel_format,
                  strip_y_offset, (__bridge void*)shared_scatter_buffer,
                  rw, rh, scatter_dest,
                  ResolveNumberFormatEnabled()
                      ? uint32_t(resolve_info.copy_dest_info
                                     .copy_dest_number)
                      : 0u,
                  forwarding ? &forward : nullptr,
                  resolve_info.color_edram_info.fill_half_pixel_offset !=
                      0);
          if (writeback_encoded) {
            color_snap_deferred_outer = false;
          }
        }
        if (color_snap_deferred_outer) {
          render_target_cache_->ResolveCanonicalToSnapshot(
              frame_command_buffer_, /*is_depth=*/false,
              resolve_info.color_edram_info.base_tiles,
              resolve_info.color_edram_info.pitch_tiles,
              uint32_t(resolve_info.color_edram_info.msaa_samples),
              resolve_info.color_edram_info.format,
              resolve_info.color_edram_info.format_is_64bpp != 0,
              uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8)
                  << 3,
              uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8)
                  << 3,
              uint32_t(resolve_info.copy_dest_coordinate_info
                           .copy_sample_select),
              resolve_info.copy_dest_info.copy_dest_swap != 0,
              canonical_raw_copy, snap, dest_pixel_format, rw, rh,
              strip_y_offset, exp_bias_scale, /*dest_x_offset=*/0,
              dest_int_bits, /*depth_pass_direction=*/0,
              resolve_info.color_edram_info.fill_half_pixel_offset != 0);
          color_snap_deferred_outer = false;
        }
        if (!writeback_encoded) {
          writeback_encoded =
              render_target_cache_->ResolveCanonicalColorToBuffer(
                  frame_command_buffer_,
                  resolve_info.color_edram_info.base_tiles,
                  resolve_info.color_edram_info.pitch_tiles,
                  uint32_t(resolve_info.color_edram_info.msaa_samples),
                  resolve_info.color_edram_info.format,
                  resolve_info.color_edram_info.format_is_64bpp != 0,
                  uint32_t(resolve_info.coordinate_info
                               .edram_offset_x_div_8)
                      << 3,
                  uint32_t(resolve_info.coordinate_info
                               .edram_offset_y_div_8)
                      << 3,
                  uint32_t(resolve_info.copy_dest_coordinate_info
                               .copy_sample_select),
                  resolve_info.copy_dest_info.copy_dest_swap != 0,
                  exp_bias_scale, dest_format, wb_bpp_log2,
                  uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
                  canonical_raw_copy,
                  scatter_eligible ? (__bridge void*)shared_scatter_buffer
                                   : (__bridge void*)staging,
                  rw, rh,
                  scatter_eligible ? &scatter_dest : nullptr,
                  // XE_METAL_RESOLVE_NUMBER_FORMAT=0: pack every fixed
                  // destination as an unsigned fraction (the old way).
                  ResolveNumberFormatEnabled()
                      ? uint32_t(
                            resolve_info.copy_dest_info.copy_dest_number)
                      : 0u,
                  forwarding ? &forward : nullptr);
        }
      } else {
        id<MTLCommandBuffer> wb_cb =
            (__bridge id<MTLCommandBuffer>)frame_command_buffer_;
        id<MTLBlitCommandEncoder> wb_blit = [wb_cb blitCommandEncoder];
        wb_blit.label = @"cp:writeback-blit";
        [wb_blit copyFromTexture:(__bridge id<MTLTexture>)snap
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, strip_y_offset, 0)
                       sourceSize:MTLSizeMake(rw, rh, 1)
                         toBuffer:staging
                destinationOffset:0
           destinationBytesPerRow:rw * wb_bpp
         destinationBytesPerImage:rw * rh * wb_bpp];
        [wb_blit endEncoding];
        writeback_encoded = true;
      }
      const auto& dc = resolve_info.copy_dest_coordinate_info;
      uint32_t extent_bytes =
          resolve_info.copy_dest_extent_start - resolve_info.copy_dest_base +
          resolve_info.copy_dest_extent_length;
      // copy_dest_swap only applies to multi-channel color packing
      // (resolve.xesli writes .bgra); R32Float has nothing to swap.
      uint32_t wb_swap_rb =
          dest_pixel_format == MetalRenderTargetCache::kColorFormat &&
          !canonical_resolve &&
          resolve_info.copy_dest_info.copy_dest_swap;
      if (writeback_encoded && !gpu_resident_resolve &&
          IssueCopyGpuResolveLog()) {
        // A CPU-staged color writeback (never GPU-current): the draws
        // that sample its range commit and wait on it.
        XELOGW(
            "MetalCpuWriteback draw={} base={:08X} {}x{} bpp={} fmt={} "
            "slice={} array={} canonical_packed={} shared_dispatched={} "
            "scatter_eligible={}",
            trace_draw_index_, resolve_info.copy_dest_base, rw, rh,
            wb_bpp, dest_format,
            uint32_t(resolve_info.copy_dest_info.copy_dest_slice),
            uint32_t(resolve_info.copy_dest_info.copy_dest_array),
            canonical_packed ? 1 : 0, shared_resolve_dispatched ? 1 : 0,
            scatter_eligible ? 1 : 0);
      }
      if (writeback_encoded) {
        const uint32_t wb_w = convert_to_1111 ? ((rw + 3u) >> 2) : rw;
        const uint32_t wb_h = convert_to_1111 ? ((rh + 3u) >> 2) : rh;
        const uint32_t wb_ox = convert_to_1111
                                   ? ((uint32_t(dc.offset_x_div_8) << 3) >> 2)
                                   : (uint32_t(dc.offset_x_div_8) << 3);
        const uint32_t wb_oy = convert_to_1111
                                   ? ((uint32_t(dc.offset_y_div_8) << 3) >> 2)
                                   : (uint32_t(dc.offset_y_div_8) << 3);
        pending_writebacks_.push_back(PendingWriteback{
            (__bridge_retained void*)staging,
            resolve_info.copy_dest_base,
            wb_w,
            wb_h,
            wb_bpp,
            canonical_packed
                ? 0u
                : uint32_t(
                      resolve_info.copy_dest_info.copy_dest_endian),
            uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
            uint32_t(dc.pitch_aligned_div_32) << 5,
            wb_ox,
            wb_oy,
            extent_bytes,
            uint32_t(dc.height_aligned_div_32) << 5,
            uint32_t(resolve_info.copy_dest_info.copy_dest_slice),
            uint32_t(resolve_info.copy_dest_info.copy_dest_array),
            wb_swap_rb,
            uint32_t(resolve_info.copy_dest_info.copy_dest_swap),
            uint32_t(canonical_packed),
            S7TagsOff() ? 0 : CurrentEncodingSubmission(),
            dest_format,
            trace_draw_index_,
            swap_count_,
            /*depth_encode=*/0u,
            ++memory_authority_sequence_});
        if (gpu_resident_resolve) {
          // The record's bytes are in the shared buffer, not staging.
          RegisterGpuResidentResolve(resolve_info.copy_dest_base,
                                     scatter_extent_bytes);
          if (forward.encoded) {
            shared_texture_cache_->CompleteResolveForward(forward_target);
          }
        }
      }
      if (writeback_encoded &&
          dest_pixel_format == MetalRenderTargetCache::kColorFormat) {
        ram_color_layouts_[resolve_info.copy_dest_base] = RamColorLayout{
            uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
            uint32_t(resolve_info.copy_dest_info.copy_dest_swap),
            resolve_snapshot_generation_[resolve_info.copy_dest_base]};
      }
      // Stage-3 hybrid: RAM now holds (will hold) this dest — fetches
      // of the base must read RAM, not the bridge snapshot. Full-rect
      // geometry (offset 0,0 and pitch == width) lets the exact-cover
      // reader prove snapshot/RAM value equivalence for equal-extent
      // fetches.
      if (writeback_encoded && texture_cache_) {
        const uint32_t wb_pitch_texels =
            (dc.offset_x_div_8 == 0 && dc.offset_y_div_8 == 0)
                ? (uint32_t(dc.pitch_aligned_div_32) << 5)
                : 0u;
        texture_cache_->MarkResolvedTargetRamBacked(
            resolve_info.copy_dest_base, rw, rh,
            dc.offset_x_div_8 == 0 && dc.offset_y_div_8 == 0 &&
                (uint32_t(dc.pitch_aligned_div_32) << 5) == rw,
            uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
            wb_pitch_texels,
            uint32_t(resolve_info.copy_dest_info.copy_dest_format));
        if (assembly_snap) {
          // Draw resolution scaling: this column is in its assembly and
          // in guest RAM.
          texture_cache_->RegisterScaledAssembly(
              assembly_base, assembly_snap, assembly_pitch, rh,
              assembly_x, rw, resolve_info.copy_dest_extent_start,
              resolve_info.copy_dest_extent_length,
              uint32_t(resolve_info.copy_dest_info.copy_dest_endian));
        }
        if (parent_snap) {
          // Draw resolution scaling: this strip's rows are in the parent
          // snapshot and in guest RAM, so they extend the parent
          // registration's scaled cover (no-op at 1x).
          texture_cache_->ExtendResolvedTargetCoverage(
              snap, strip_y_offset, rh,
              resolve_info.copy_dest_extent_start,
              resolve_info.copy_dest_extent_length,
              uint32_t(resolve_info.copy_dest_info.copy_dest_endian));
        }
      }
      if (writeback_encoded && xe_lineage_base() &&
          resolve_info.copy_dest_base == xe_lineage_base()) {
        XELOGW(
            "MetalLineage WB-ENQUEUE draw={} base={:08X} {}x{} bpp={} "
            "endian={} swap_rb={} pitch={} off=({},{}) (queued -> RAM at "
            "drain; ram_backed=true)",
            trace_draw_index_, resolve_info.copy_dest_base, rw, rh, wb_bpp,
            uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
            wb_swap_rb, uint32_t(dc.pitch_aligned_div_32) << 5,
            uint32_t(dc.offset_x_div_8) << 3,
            uint32_t(dc.offset_y_div_8) << 3);
      }
    }
  }
  if (color_snap_deferred_outer && snap && canonical_prepared) {
    PrepareTransferCommandBuffer(
        uint32_t(metal::MetalTransferSite::kResolve));
    render_target_cache_->ResolveCanonicalToSnapshot(
        frame_command_buffer_, /*is_depth=*/false,
        resolve_info.color_edram_info.base_tiles,
        resolve_info.color_edram_info.pitch_tiles,
        uint32_t(resolve_info.color_edram_info.msaa_samples),
        resolve_info.color_edram_info.format,
        resolve_info.color_edram_info.format_is_64bpp != 0,
        uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8) << 3,
        uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8) << 3,
        uint32_t(resolve_info.copy_dest_coordinate_info
                     .copy_sample_select),
        resolve_info.copy_dest_info.copy_dest_swap != 0,
        canonical_raw_copy, snap, dest_pixel_format, rw, rh,
        strip_y_offset, exp_bias_scale, /*dest_x_offset=*/0,
        dest_int_bits, /*depth_pass_direction=*/0,
        resolve_info.color_edram_info.fill_half_pixel_offset != 0);
    color_snap_deferred_outer = false;
  }
}

void MetalCommandProcessor::IssueCopyColor(
    const draw_util::ResolveInfo& resolve_info) {
  last_color_resolve_base_ = resolve_info.copy_dest_base;
  last_color_resolve_start_ = resolve_info.copy_dest_extent_start;
  last_color_resolve_length_ = resolve_info.copy_dest_extent_length;

  uint32_t rw = resolve_info.coordinate_info.width_div_8 * 8;
  uint32_t rh = resolve_info.height_div_8 * 8;
  if (rw && rh && render_target_cache_ && texture_cache_ &&
      frame_command_buffer_) {
    // Close the current pass's encoder so its stores are visible to the blit,
    // then copy the color RT region into the snapshot on the frame command
    // buffer (Metal orders the blit after the render encoder and before the
    // later composite encoder that samples the snapshot).
    uint32_t span_base, span_row_length, span_rows, span_pitch;
    resolve_info.GetCopyEdramTileSpan(span_base, span_row_length, span_rows,
                                      span_pitch);
    EndRenderEncoder(
        metal::MetalPassEndReason::kColorResolve, 0,
        frame_open_ && render_target_cache_->ResolveSpanTouchesCurrentAttachments(
                           span_base, span_row_length, span_rows, span_pitch));
    // Ownership truth: ask the base class which render target owns the
    // resolve's EDRAM tiles. The snapshot's pixel format mirrors the
    // source's so the blit is format-compatible.
    // The snapshot format mirrors the first color owner's; the copy itself is
    // per-owner + per-tile with FULL layout remapping (owner pitch vs the
    // resolve's linear span -- a naive rect blit scrambles any owner whose
    // pitch differs, e.g. 4x-MSAA keys twice as wide). Strips coalesce like
    // depth (the guest splits 720p buffers into adjacent strip resolves).
    uint64_t src_pixel_format = 0;
    void* probe = render_target_cache_->GetResolveSourceTexture(
        span_base, span_row_length, span_rows, span_pitch, /*is_depth=*/false,
        &src_pixel_format);
    const bool canonical_resolve =
        render_target_cache_->sample_edram_raster_enabled();
    if (probe || canonical_resolve) {
      // Diagnostic: XE_METAL_PROBE_RESOLVE=<hex dest base> reads back the
      // OWNER texture's top-left region at resolve time (forces a mid-frame
      // commit) — splits "the producing draw rendered zero" from "the
      // resolve remap reads the wrong place".
      const auto& env_probe = metal::GetMetalEnvFlags();
      if (probe && env_probe.probe_resolve &&
          env_probe.probe_resolve_base == resolve_info.copy_dest_base) {
        EndFrameEncoderAndWait(metal::SeamBoundaryReason::kDebugProbe);
        PrepareTransferCommandBuffer(uint32_t(metal::MetalTransferSite::kResolve));
        id<MTLTexture> owner_tex = (__bridge id<MTLTexture>)probe;
        uint32_t pw = std::min<uint32_t>(uint32_t(owner_tex.width), 64);
        id<MTLBuffer> pstage =
            [owner_tex.device newBufferWithLength:pw * 4 * 4
                                          options:MTLResourceStorageModeShared];
        if (pstage) {
          id<MTLCommandQueue> pq =
              (__bridge id<MTLCommandQueue>)static_cast<xe::ui::metal::MetalProvider*>(
                  graphics_system_->provider())->command_queue();
          id<MTLCommandBuffer> pcb = [pq commandBuffer];
          id<MTLBlitCommandEncoder> pbl = [pcb blitCommandEncoder];
          [pbl copyFromTexture:owner_tex
                    sourceSlice:0
                    sourceLevel:0
                   sourceOrigin:MTLOriginMake(0, 0, 0)
                     sourceSize:MTLSizeMake(pw, 4, 1)
                       toBuffer:pstage
              destinationOffset:0
         destinationBytesPerRow:pw * 4
       destinationBytesPerImage:pw * 4 * 4];
          [pbl endEncoding];
          [pcb commit];
          [pcb waitUntilCompleted];
          const uint32_t* w = static_cast<const uint32_t*>(pstage.contents);
          XELOGW(
              "MetalProbeResolve {:08X}: owner {}x{} row0 {:08X} {:08X} "
              "{:08X} {:08X} row2 {:08X} {:08X}",
              resolve_info.copy_dest_base, uint32_t(owner_tex.width),
              uint32_t(owner_tex.height), w[0], w[1], w[8], w[32],
              w[pw * 2], w[pw * 2 + 8]);
        }
      }
      // Honor the GUEST's copy_dest_format: the Xenos resolve CONVERTS. The
      // auto-exposure luminance pyramid resolves k_8_8_8_8 EDRAM into
      // k_32_FLOAT (fmt 36) textures the game (and the next pyramid level)
      // reads as f32 — registering a BGRA8-content snapshot instead made
      // consumers decode BGRA8 bytes as floats (denormals ≈ 0): pyramid
      // levels 2+ rendered genuinely black and the CPU exposure loop read
      // ~0 (the black flicker/darkness). R32Float attachments keep .r of
      // the sampled float4 — exactly the hardware's 8888→k_32_FLOAT rule.
      uint64_t dest_pixel_format = src_pixel_format;
      const auto& env_scaled = metal::GetMetalEnvFlags();
      const bool s_scaled_packed_color = env_scaled.scaled_packed_color;
      const bool s_scaled_16bit_color = env_scaled.scaled_16bit_color;
      const bool s_scaled_ext_fmt = env_scaled.scaled_cover_extended_fmt;
      const bool scaled_snapshot_mode =
          canonical_resolve &&
          (draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1);
      switch (resolve_info.copy_dest_info.copy_dest_format) {
        case xenos::ColorFormat::k_2_10_10_10:
        case xenos::ColorFormat::k_2_10_10_10_AS_16_16_16_16:
          if (s_scaled_packed_color && scaled_snapshot_mode &&
              resolve_info.copy_dest_info.copy_dest_number ==
                  xenos::SurfaceNumberFormat::kUnsignedRepeatingFraction) {
            dest_pixel_format = uint64_t(MTLPixelFormatRGB10A2Unorm);
          }
          break;
        case xenos::ColorFormat::k_8_8_8_8:
        case xenos::ColorFormat::k_8_8_8_8_A:
        case xenos::ColorFormat::k_8_8_8_8_AS_16_16_16_16:
          if (s_scaled_ext_fmt && scaled_snapshot_mode &&
              resolve_info.copy_dest_info.copy_dest_number ==
                  xenos::SurfaceNumberFormat::kSignedRepeatingFraction) {
            dest_pixel_format = uint64_t(MTLPixelFormatRGBA8Snorm);
          } else {
            dest_pixel_format = MetalRenderTargetCache::kColorFormat;
          }
          break;
        case xenos::ColorFormat::k_8:
          if (s_scaled_ext_fmt && scaled_snapshot_mode &&
              !resolve_info.copy_dest_info.copy_dest_swap &&
              resolve_info.copy_dest_info.copy_dest_number ==
                  xenos::SurfaceNumberFormat::kUnsignedRepeatingFraction) {
            dest_pixel_format = uint64_t(MTLPixelFormatR8Unorm);
          }
          break;
        case xenos::ColorFormat::k_16_16:
          if (s_scaled_16bit_color && scaled_snapshot_mode) {
            if (resolve_info.copy_dest_info.copy_dest_number ==
                xenos::SurfaceNumberFormat::kUnsignedRepeatingFraction) {
              dest_pixel_format = uint64_t(MTLPixelFormatRG16Unorm);
            } else if (resolve_info.copy_dest_info.copy_dest_number ==
                       xenos::SurfaceNumberFormat::kSignedRepeatingFraction) {
              dest_pixel_format = uint64_t(MTLPixelFormatRG16Snorm);
            }
          }
          break;
        case xenos::ColorFormat::k_16_16_16_16:
        case xenos::ColorFormat::k_10_11_11:
        case xenos::ColorFormat::k_10_11_11_AS_16_16_16_16:
        case xenos::ColorFormat::k_11_11_10:
        case xenos::ColorFormat::k_11_11_10_AS_16_16_16_16:
          if (s_scaled_16bit_color && scaled_snapshot_mode) {
            if (resolve_info.copy_dest_info.copy_dest_number ==
                xenos::SurfaceNumberFormat::kUnsignedRepeatingFraction) {
              dest_pixel_format = uint64_t(MTLPixelFormatRGBA16Unorm);
            } else if (resolve_info.copy_dest_info.copy_dest_number ==
                       xenos::SurfaceNumberFormat::kSignedRepeatingFraction) {
              dest_pixel_format = uint64_t(MTLPixelFormatRGBA16Snorm);
            }
          }
          break;
        case xenos::ColorFormat::k_16_16_FLOAT:
          dest_pixel_format = uint64_t(MTLPixelFormatRG16Float);
          break;
        case xenos::ColorFormat::k_16_16_16_16_FLOAT:
          dest_pixel_format = uint64_t(MTLPixelFormatRGBA16Float);
          break;
        case xenos::ColorFormat::k_32_FLOAT:
          dest_pixel_format = uint64_t(MTLPixelFormatR32Float);
          break;
        case xenos::ColorFormat::k_32_32_FLOAT:
          if (s_scaled_ext_fmt && scaled_snapshot_mode) {
            dest_pixel_format = uint64_t(MTLPixelFormatRG32Float);
          }
          break;
        default:
          break;
      }
      uint32_t strip_y_offset = 0;
      const uint32_t strip_dest_offset_y =
          uint32_t(resolve_info.copy_dest_coordinate_info.offset_y_div_8)
          << 3;
      void* parent_snap = render_target_cache_->FindContainingSnapshot(
          resolve_info.copy_dest_base, dest_pixel_format, &strip_y_offset, rw,
          rh + strip_dest_offset_y);
      // Half-pass placement audit (XE_METAL_RESOLVE_LOG=1): the guest splits
      // 720p into EDRAM-capacity halves; each half's resolve must land at
      // its own dest rows. Log the raw placement inputs for big resolves.
      const auto& env_rlog = metal::GetMetalEnvFlags();
      if ((env_rlog.resolve_log && rw * rh * 4 >= 1024 * 1024) ||
          env_rlog.resolve_log_all) {
        XELOGW(
            "MetalResolve @draw {}: dest base={:08X} extent=[{:08X},+{}] "
            "rect={}x{} edram_base={} pitch={} msaa={} sample={} dest_pitch={} "
            "off_x={} off_y={} dest_fmt={} dest_num={} swap={} endian={} "
            "exp_bias={} parent={} strip_y={}",
            trace_draw_index_, resolve_info.copy_dest_base,
            resolve_info.copy_dest_extent_start,
            resolve_info.copy_dest_extent_length, rw, rh,
            resolve_info.color_edram_info.base_tiles,
            resolve_info.color_edram_info.pitch_tiles,
            uint32_t(resolve_info.color_edram_info.msaa_samples),
            uint32_t(resolve_info.copy_dest_coordinate_info
                         .copy_sample_select),
            uint32_t(resolve_info.copy_dest_coordinate_info.pitch_aligned_div_32)
                * 32,
            uint32_t(resolve_info.copy_dest_coordinate_info.offset_x_div_8)
                * 8,
            uint32_t(resolve_info.copy_dest_coordinate_info.offset_y_div_8)
                * 8,
            uint32_t(resolve_info.copy_dest_info.copy_dest_format),
            uint32_t(resolve_info.copy_dest_info.copy_dest_number),
            uint32_t(resolve_info.copy_dest_info.copy_dest_swap),
            uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
            int32_t(resolve_info.copy_dest_info.copy_dest_exp_bias),
            parent_snap != nullptr, strip_y_offset);
      }
      // The strip's rows start at its destination offset below the
      // adjusted base: draw_util aligns copy_dest_base down to a 32-row
      // tile row and leaves the rest in offset_y (Tiger Woods PGA Tour 06
      // tiles 720p 4x as 240-row strips; the middle one lands at base row
      // 224 with offset 16 and joined at 224, so rows 464-479 stayed
      // stale). An x offset is not a vertical strip: no join.
      if (parent_snap &&
          !ApplyStripJoinDestOffset(resolve_info, strip_y_offset)) {
        parent_snap = nullptr;
        strip_y_offset = 0;
      }
      // A resolve must NEVER join a parent strip of a different format:
      // "render in the snapshot's REAL format" would silently skip the
      // guest-requested conversion. JC2 exposed this first with an
      // 8888->float luminance resolve whose raw color bytes were consumed
      // as floats; Red Dead adds the inverse HDR-float->8888 frontbuffer
      // case. Keep mixed-format destinations as independent snapshots.
      if (parent_snap &&
          uint64_t(((__bridge id<MTLTexture>)parent_snap).pixelFormat) !=
              dest_pixel_format) {
        parent_snap = nullptr;
        strip_y_offset = 0;
      }
      // A parent-strip join is only valid when the strip actually FITS:
      // same width, and the y range inside the parent texture. SF4's intro
      // double-buffers 1280-pitch column dests 0x11000 apart — the second
      // frame's 544x720 resolve "joined" the first frame's 544-wide
      // snapshot at strip_y=32 (69632/544/4 = exactly 32 rows), rendering
      // 720 rows into a 720-tall texture: the bottom 32 rows clipped and
      // the writeback blit read out of bounds -> stale bottom-of-column
      // bands live (the lower-right smear zones) and every-other-frame
      // ghosting. Reject the join; the resolve gets its own snapshot and
      // stage-3 RAM assembly handles placement.
      if (parent_snap) {
        // Snapshot textures are at the draw resolution scale; compare guest
        // pixels.
        id<MTLTexture> parent_tex = (__bridge id<MTLTexture>)parent_snap;
        if (rw != uint32_t(parent_tex.width) / draw_resolution_scale_x_ ||
            strip_y_offset + rh >
                uint32_t(parent_tex.height) / draw_resolution_scale_y_) {
          parent_snap = nullptr;
          strip_y_offset = 0;
        }
      }
      void* snap = parent_snap;
      bool is_new_snapshot = false;
      // Colour snapshots are only read by presentation (the frontbuffer),
      // exact-cover fetches (guest RAM holds the same bytes) and bridges of
      // resolves that wrote no guest copy. With the canonical write-back on
      // at 1x, a resolve that does not overlap a recent frontbuffer and has
      // no snapshot yet skips creating one: its write-back is the only copy
      // anything needs, and fetches load it from guest memory. USF4 does 38
      // colour resolves a frame, 1 into the frontbuffer
      // (reduce-edram-pass-traffic Lever 3). XE_METAL_SNAPSHOT_ALL=1 is the
      // exact rollback.
      const bool s_snapshot_writeback =
          metal::GetMetalEnvFlags().stage3 &&
          !metal::GetMetalEnvFlags().no_writeback;
      // XE_METAL_SEED_FRONTBUFFER=<hexbase>,<hexlen> (trace replay): a
      // single-frame replay has no previous swap, so every resolve keeps a
      // snapshot and the write-back-only path live runs takes is never
      // exercised. Seeding the frontbuffer range the live run used puts the
      // replay on the same policy.
      if (!last_frontbuffer_bytes_) {
        static const std::pair<uint32_t, uint32_t> s_seed_frontbuffer = [] {
          std::pair<uint32_t, uint32_t> seed = {0, 0};
          const char* value = std::getenv("XE_METAL_SEED_FRONTBUFFER");
          if (value) {
            char* end = nullptr;
            seed.first = uint32_t(std::strtoul(value, &end, 16));
            if (end && *end == ',') {
              seed.second = uint32_t(std::strtoul(end + 1, nullptr, 16));
            }
          }
          return seed;
        }();
        if (s_seed_frontbuffer.second) {
          last_frontbuffer_base_ = s_seed_frontbuffer.first;
          last_frontbuffer_bytes_ = s_seed_frontbuffer.second;
          recent_frontbuffers_[0] = s_seed_frontbuffer;
        }
      }
      const bool convert_to_1111 =
          resolve_info.rb_copy_control.copy_command ==
          xenos::CopyCommand::kConvertTo1111;
      if (convert_to_1111) {
        parent_snap = nullptr;
        strip_y_offset = 0;
        snap = nullptr;
      }
      const bool skip_snapshot =
          convert_to_1111 ||
          (!snap && last_frontbuffer_bytes_ && !ResolveSnapshotsForAllEnabled() &&
           canonical_resolve &&
           s_snapshot_writeback && draw_resolution_scale_x_ == 1 &&
           draw_resolution_scale_y_ == 1 &&
           !ResolveOverlapsRecentFrontbuffer(
               resolve_info.copy_dest_extent_start,
               resolve_info.copy_dest_extent_length) &&
           !render_target_cache_->GetResolveSnapshot(
               resolve_info.copy_dest_base));
      if (skip_snapshot) {
        static uint64_t s_snapshots_skipped = 0;
        ++s_snapshots_skipped;
        if ((s_snapshots_skipped & (s_snapshots_skipped - 1)) == 0) {
          XELOGI("MetalSnapshotPolicy: {} colour snapshots skipped (latest "
                 "dest {:08X} {}x{})",
                 s_snapshots_skipped, resolve_info.copy_dest_base, rw, rh);
        }
      }
      const FormatInfo* resolve_dest_fi = FormatInfo::Get(
          xenos::TextureFormat(resolve_info.copy_dest_info.copy_dest_format));
      const uint32_t resolve_dest_bpp =
          resolve_dest_fi ? (resolve_dest_fi->bits_per_pixel >> 3u) : 0u;
      const uint32_t resolve_dest_bpp_log2 =
          resolve_dest_bpp ? xe::log2_floor(resolve_dest_bpp) : 99u;
      if (!deferred_writebacks_.empty()) {
        const auto& dc_pre = resolve_info.copy_dest_coordinate_info;
        const uint32_t pre_pitch =
            (uint32_t(dc_pre.pitch_aligned_div_32) << 5)
                ? (uint32_t(dc_pre.pitch_aligned_div_32) << 5)
                : ((rw + 31u) & ~31u);
        PrepareDeferredWritebacksForOverwrite(
            nullptr, resolve_info.copy_dest_base,
            resolve_info.copy_dest_extent_start,
            resolve_info.copy_dest_extent_length, rw, rh, 0u, strip_y_offset,
            pre_pitch, uint32_t(dc_pre.offset_x_div_8) << 3,
            uint32_t(dc_pre.offset_y_div_8) << 3, resolve_dest_bpp_log2);
      }
      if (!snap && !skip_snapshot) {
        snap = render_target_cache_->EnsureResolveSnapshot(
            resolve_info.copy_dest_base, rw, rh, dest_pixel_format,
            /*full_overwrite=*/true, /*observed_max_fetch_height=*/0,
            /*strip_base_was_fetched=*/nullptr, resolve_dest_bpp);
        is_new_snapshot = snap != nullptr;
        strip_y_offset = 0;
      }
      // A coalesced parent strip may predate the format decision — always
      // render in the snapshot texture's REAL format.
      if (snap) {
        dest_pixel_format =
            uint64_t(((__bridge id<MTLTexture>)snap).pixelFormat);
      }
      float exp_bias_scale = std::ldexp(
          1.0f,
          int32_t(resolve_info.copy_dest_info.copy_dest_exp_bias));
      // Integer-number-format destination (RB_COPY_DEST_INFO
      // copy_dest_number 2/3): the hardware stores the biased value as an
      // integer and the guest fetches it back as integer (the fetch's
      // texture_integer_scale_bits rescales normalized samples by
      // 2^bits-1). A float snapshot therefore holds value * 2^bias /
      // (2^bits-1) per channel, the RAM texture's normalized bits. Crysis 3
      // resolves its 7e3 HDR scene with exp_bias +6 into integer 11:11:10
      // and fetches it with exp_adjust -6; the fraction pack saturated the
      // whole scene copy to white.
      uint32_t dest_int_bits = 0;
      {
        const xenos::SurfaceNumberFormat dest_number =
            resolve_info.copy_dest_info.copy_dest_number;
        if (dest_number == xenos::SurfaceNumberFormat::kUnsignedInteger ||
            dest_number == xenos::SurfaceNumberFormat::kSignedInteger) {
          const FormatInfo* dest_format_info =
              FormatInfo::Get(xenos::TextureFormat(
                  resolve_info.copy_dest_info.copy_dest_format));
          if (dest_format_info && dest_format_info->fixed) {
            for (uint32_t c = 0; c < 4; ++c) {
              dest_int_bits |=
                  uint32_t(dest_format_info->component_bits[c] & 0xFF)
                  << (c * 8);
            }
          }
        }
      }
      // Raw-copy eligibility is shared resolve semantics, not a Metal
      // decision: ask draw_util rather than re-deriving the condition here,
      // so shared changes to it cannot silently skip this backend.
      const bool canonical_raw_copy = resolve_info.IsColorRawCopySafe();
      bool resolved = false;
      bool canonical_prepared = false;
      // Array / slice destinations (a 3D LUT built one slice at a time)
      // take the shared resolve shaders (3D destination addressing is
      // native there) even with the general switch off.
      const bool array_dest =
          resolve_info.copy_dest_info.copy_dest_array ||
          resolve_info.copy_dest_info.copy_dest_slice;
      // The shared copy shaders run here in their unscaled variants only,
      // against the 1x guest destination. At a draw resolution scale the
      // shared selector still sizes the dispatch for scaled pixels, so the
      // unscaled shader resolves the wrong EDRAM samples and writes past
      // the destination (Dead Space 3 builds its 32x32x32 colour-grading
      // LUT from slice resolves; at 2x and 3x every 3D scene was false
      // colour). Scaled sessions take the CPU writeback, which picks the
      // representative sample. XE_METAL_SHARED_RESOLVE_SCALED=1 restores
      // the shared route at scale.
      static const bool s_shared_resolve_scaled = ParseMetalEnvironmentFlag(
          std::getenv("XE_METAL_SHARED_RESOLVE_SCALED"), false);
      const bool resolve_scaled =
          draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1;
      const bool shared_resolve_route =
          convert_to_1111 ||
          ((!resolve_scaled || s_shared_resolve_scaled) &&
           (SharedResolveShadersEnabled() ||
            (array_dest && SharedResolveArraysEnabled())));
      const auto& dc_lazy = resolve_info.copy_dest_coordinate_info;
      const uint32_t lazy_extent_bytes =
          resolve_info.copy_dest_extent_start -
          resolve_info.copy_dest_base +
          resolve_info.copy_dest_extent_length;
      const uint32_t lazy_pitch_aligned =
          (uint32_t(dc_lazy.pitch_aligned_div_32) << 5)
              ? (uint32_t(dc_lazy.pitch_aligned_div_32) << 5)
              : ((rw + 31u) & ~31u);
      const uint32_t lazy_ox = uint32_t(dc_lazy.offset_x_div_8) << 3;
      const uint32_t lazy_oy = uint32_t(dc_lazy.offset_y_div_8) << 3;
      if (!deferred_writebacks_.empty()) {
        PrepareDeferredWritebacksForOverwrite(
            snap, resolve_info.copy_dest_base,
            resolve_info.copy_dest_extent_start,
            resolve_info.copy_dest_extent_length, rw, rh, 0u, strip_y_offset,
            lazy_pitch_aligned, lazy_ox, lazy_oy, resolve_dest_bpp_log2);
      }
      bool color_snap_deferred_outer = false;
      bool lazy_wb_color = false;
      if (canonical_resolve) {
        // Direct colour resolve: read the open colour attachment instead of
        // packing it into canonical EDRAM first (scope closed at the end of
        // this colour branch). The shared resolve route reads canonical, so
        // it keeps the pack -- for the array route too: with only the
        // array switch on, the direct path skipped the pack and the shared
        // shader resolved whatever canonical EDRAM last held (Rise of the
        // Tomb Raider's colour LUT: every slice the stale magenta tile).
        // Resolves without a snapshot (Lever 3) take it too: the guest
        // write-back reads the attachment the same way.
        const bool direct_color =
            !shared_resolve_route &&
            render_target_cache_->BeginDirectColorResolve(
                resolve_info.color_edram_info.base_tiles,
                resolve_info.color_edram_info.pitch_tiles,
                uint32_t(resolve_info.color_edram_info.msaa_samples),
                resolve_info.color_edram_info.format,
                resolve_info.color_edram_info.format_is_64bpp != 0,
                span_base, span_row_length, span_rows, span_pitch,
                uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8)
                    << 3,
                uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8)
                    << 3,
                rw, rh,
                uint32_t(resolve_info.copy_dest_coordinate_info
                             .copy_sample_select),
                snap);
        canonical_prepared =
            direct_color ||
            render_target_cache_->PrepareCanonicalEdramForResolve(
                span_base, span_row_length, span_rows, span_pitch);
        const auto& env_pre = metal::GetMetalEnvFlags();
        const bool s_resolve_fused_c = env_pre.resolve_fused;
        const bool s_no_writeback_pre = env_pre.no_writeback;
        const bool s_stage3_pre = env_pre.stage3;
        if (LazyWritebackEnabled() && snap && canonical_prepared &&
            !shared_resolve_route && GpuResolveScatterEnabled() &&
            !s_no_writeback_pre && s_stage3_pre && dest_int_bits == 0 &&
            shared_memory_ &&
            !trace_writer_.is_open() && !trace_playback_context() &&
            lazy_read_callback_handle_ != nullptr && !array_dest &&
            lazy_extent_bytes > 0 &&
            lazy_wb_cpu_read_bases_.find(resolve_info.copy_dest_base) ==
                lazy_wb_cpu_read_bases_.end()) {
          const uint32_t pre_dest_fmt =
              uint32_t(resolve_info.copy_dest_info.copy_dest_format);
          const FormatInfo* pre_fi =
              FormatInfo::Get(xenos::TextureFormat(pre_dest_fmt));
          const uint32_t pre_bpp = pre_fi ? (pre_fi->bits_per_pixel >> 3u) : 0;
          const uint32_t pre_bpp_log2 =
              pre_bpp ? xe::log2_floor(pre_bpp) : 99u;
          const bool snap_red_only =
              canonical_raw_copy &&
              dest_pixel_format == uint64_t(MTLPixelFormatR32Float);
          const bool buf_red_only = pre_bpp_log2 == 0u;
          const bool swap_ok =
              !(resolve_info.copy_dest_info.copy_dest_swap &&
                (snap_red_only != buf_red_only ||
                 (buf_red_only && pre_dest_fmt == 2u)));
          id<MTLBuffer> sh_buf =
              (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
          auto dest_range = metal::GuestRange::FromBaseLength(
              resolve_info.copy_dest_base, lazy_extent_bytes);
          if (pre_bpp_log2 <= 3u && swap_ok && sh_buf && dest_range &&
              uint64_t(resolve_info.copy_dest_base) + lazy_extent_bytes <=
                  sh_buf.length) {
            bool overlap_non_lazy = false;
            for (const metal::PendingProducer& p :
                 SnapshotPendingProducers()) {
              if (p.range.Overlaps(*dest_range) &&
                  p.state != metal::TransitState::kGpuCurrentShared &&
                  p.state != metal::TransitState::kPendingMemexport) {
                overlap_non_lazy = true;
                break;
              }
            }
            if (!overlap_non_lazy) {
              lazy_wb_color = true;
            }
          }
        }
        color_snap_deferred_outer =
            !lazy_wb_color && s_resolve_fused_c && snap &&
            (((__bridge id<MTLTexture>)snap).usage &
             MTLTextureUsageShaderWrite) &&
            canonical_prepared && !shared_resolve_route &&
            GpuResolveScatterEnabled() && !s_no_writeback_pre &&
            s_stage3_pre && dest_int_bits == 0 &&
            shared_memory_ && !resolve_info.copy_dest_info.copy_dest_array &&
            !resolve_info.copy_dest_info.copy_dest_slice;
        if (color_snap_deferred_outer) {
          resolved = true;
        } else if (snap && canonical_prepared) {
          const uint32_t src_x =
              uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8)
              << 3;
          const uint32_t src_y =
              uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8)
              << 3;
          const uint32_t sample_sel =
              uint32_t(resolve_info.copy_dest_coordinate_info
                           .copy_sample_select);
          if (direct_color && resolve_info.IsClearingColor() &&
              !parent_snap && strip_y_offset == 0u && !array_dest &&
              render_target_cache_->TrySwapDirectColorResolveSnapshot(
                  frame_command_buffer_, resolve_info.copy_dest_base,
                  resolve_info.color_edram_info.format, src_x, src_y,
                  sample_sel,
                  resolve_info.copy_dest_info.copy_dest_swap != 0,
                  canonical_raw_copy, dest_pixel_format, rw, rh,
                  exp_bias_scale, dest_int_bits,
                  resolve_info.color_edram_info.fill_half_pixel_offset != 0,
                  &snap)) {
            resolved = true;
          } else {
            resolved = render_target_cache_->ResolveCanonicalToSnapshot(
                         frame_command_buffer_, /*is_depth=*/false,
                         resolve_info.color_edram_info.base_tiles,
                         resolve_info.color_edram_info.pitch_tiles,
                         uint32_t(resolve_info.color_edram_info.msaa_samples),
                         resolve_info.color_edram_info.format,
                         resolve_info.color_edram_info.format_is_64bpp != 0,
                         src_x, src_y, sample_sel,
                         resolve_info.copy_dest_info.copy_dest_swap != 0,
                         canonical_raw_copy, snap, dest_pixel_format, rw, rh,
                         strip_y_offset, exp_bias_scale, /*dest_x_offset=*/0,
                         dest_int_bits, /*depth_pass_direction=*/0,
                         resolve_info.color_edram_info
                                 .fill_half_pixel_offset != 0);
            if (resolved) {
              snap = render_target_cache_->GetActiveSnapshotConsumerView(snap);
            }
          }
        }
      } else if (snap) {
        resolved = render_target_cache_->ResolveColorToSnapshot(
            frame_command_buffer_, span_base, span_row_length, span_rows,
            span_pitch,
            uint32_t(resolve_info.color_edram_info.msaa_samples), snap,
            dest_pixel_format, rw, rh, strip_y_offset, exp_bias_scale,
            dest_int_bits);
      }
      // Draw resolution scaling: a column of a destination wider than the
      // resolve (no offset, dest pitch > width, not a vertical strip) also
      // renders into the destination's column assembly at its x offset, so
      // a fetch of the whole destination can be served at scale. The x
      // offset is the column whose tiled address is this base's delta from
      // an assembly's x = 0 base. Only formats scaled cover serves.
      uint32_t assembly_base = 0, assembly_x = 0, assembly_pitch = 0;
      void* assembly_snap = nullptr;
      if (resolved && canonical_resolve && canonical_prepared && !parent_snap &&
          (draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1)) {
        const auto& dca = resolve_info.copy_dest_coordinate_info;
        uint32_t dest_pitch = uint32_t(dca.pitch_aligned_div_32) << 5;
        const bool is_packed_11_11_10 =
            resolve_info.copy_dest_info.copy_dest_format ==
                xenos::ColorFormat::k_10_11_11 ||
            resolve_info.copy_dest_info.copy_dest_format ==
                xenos::ColorFormat::k_10_11_11_AS_16_16_16_16 ||
            resolve_info.copy_dest_info.copy_dest_format ==
                xenos::ColorFormat::k_11_11_10 ||
            resolve_info.copy_dest_info.copy_dest_format ==
                xenos::ColorFormat::k_11_11_10_AS_16_16_16_16;
        uint32_t bpp_log2 =
            (dest_pixel_format == uint64_t(MTLPixelFormatRGBA16Float) ||
             (s_scaled_16bit_color && !is_packed_11_11_10 &&
              (dest_pixel_format == uint64_t(MTLPixelFormatRGBA16Unorm) ||
               dest_pixel_format == uint64_t(MTLPixelFormatRGBA16Snorm))))
                ? 3u
            : (dest_pixel_format == uint64_t(MTLPixelFormatRGBA8Unorm) ||
               dest_pixel_format == uint64_t(MTLPixelFormatR32Float) ||
               dest_pixel_format == uint64_t(MTLPixelFormatRG16Float) ||
               (s_scaled_packed_color &&
                dest_pixel_format == uint64_t(MTLPixelFormatRGB10A2Unorm)) ||
               (s_scaled_16bit_color &&
                (dest_pixel_format == uint64_t(MTLPixelFormatRG16Unorm) ||
                 dest_pixel_format == uint64_t(MTLPixelFormatRG16Snorm) ||
                 (is_packed_11_11_10 &&
                  (dest_pixel_format == uint64_t(MTLPixelFormatRGBA16Unorm) ||
                   dest_pixel_format ==
                       uint64_t(MTLPixelFormatRGBA16Snorm))))))
                ? 2u
                : 0u;
        if (bpp_log2 && dest_pitch > rw && !dca.offset_x_div_8 &&
            !dca.offset_y_div_8) {
          assembly_base = resolve_info.copy_dest_base;
          for (const auto& assembly : scaled_assembly_pitches_) {
            if (assembly.second != dest_pitch ||
                resolve_info.copy_dest_base <= assembly.first) {
              continue;
            }
            uint32_t delta = resolve_info.copy_dest_base - assembly.first;
            for (uint32_t x = 32; x < dest_pitch; x += 32) {
              if (uint32_t(texture_address::Tiled2D(int32_t(x), 0, dest_pitch,
                                                    bpp_log2)) == delta) {
                assembly_base = assembly.first;
                assembly_x = x;
                break;
              }
            }
            if (assembly_x) {
              break;
            }
          }
          if (assembly_x + rw <= dest_pitch) {
            assembly_snap = render_target_cache_->EnsureAssemblySnapshot(
                assembly_base, dest_pitch, rh, dest_pixel_format);
          }
          if (assembly_snap) {
            scaled_assembly_pitches_[assembly_base] = dest_pitch;
            assembly_pitch = dest_pitch;
            if (!render_target_cache_->ResolveCanonicalToSnapshot(
                    frame_command_buffer_, /*is_depth=*/false,
                    resolve_info.color_edram_info.base_tiles,
                    resolve_info.color_edram_info.pitch_tiles,
                    uint32_t(resolve_info.color_edram_info.msaa_samples),
                    resolve_info.color_edram_info.format,
                    resolve_info.color_edram_info.format_is_64bpp != 0,
                    uint32_t(resolve_info.coordinate_info
                                 .edram_offset_x_div_8)
                        << 3,
                    uint32_t(resolve_info.coordinate_info
                                 .edram_offset_y_div_8)
                        << 3,
                    uint32_t(resolve_info.copy_dest_coordinate_info
                                 .copy_sample_select),
                    resolve_info.copy_dest_info.copy_dest_swap != 0,
                    canonical_raw_copy, assembly_snap, dest_pixel_format, rw,
                    rh, /*dest_y_offset=*/0, exp_bias_scale, assembly_x,
                    dest_int_bits, /*depth_pass_direction=*/0,
                    resolve_info.color_edram_info.fill_half_pixel_offset !=
                        0)) {
              assembly_snap = nullptr;
            } else {
              assembly_snap =
                  render_target_cache_->GetActiveSnapshotConsumerView(
                      assembly_snap);
            }
          }
        }
      }
      if (resolved) {
        // Advance provenance for every successful resolve, including a
        // coalesced parent-strip update. Only an encoded color writeback
        // below stamps its layout with this generation; skipped or failed
        // writeback therefore leaves the previous layout provably stale.
        ++resolve_snapshot_generation_[resolve_info.copy_dest_base];
      }
      if (resolved && !parent_snap) {
        // Register (or re-register) every own-snapshot resolve: the entry's
        // dims must track the LAST resolve to the base — base reuse (JC2's
        // mid-frame G-buffer dump into the history base) downgrades them so
        // the covered-fetch bridge fast path correctly falls back to RAM
        // for the composite's full-height temporal read. Parent-strip joins
        // must NOT register: the strip base would alias the parent texture
        // without its y-offset.
        texture_cache_->RegisterResolvedTarget(resolve_info.copy_dest_base,
                                               snap, rw, rh,
                                               /*is_depth=*/false,
                                               canonical_resolve,
                                               resolve_info.copy_dest_extent_start,
                                               resolve_info.copy_dest_extent_length);
        // XE_METAL_TIP_SNAP_VIEW (stabilize 6.6 experiment, default off):
        // maintain a derived 1x1 R32F copy of the snapshot's guest texel
        // (0,0) so 1x1 fetches (the exposure tips) sample the correct
        // texel instead of the middle of the full snapshot. One 4-byte
        // GPU-ordered blit per tip resolve; no wait, no control flow.
        static const bool s_tip_snap_view =
            std::getenv("XE_METAL_TIP_SNAP_VIEW") != nullptr;
        if (s_tip_snap_view &&
            dest_pixel_format == uint64_t(MTLPixelFormatR32Float)) {
          void*& tip = tip_view_textures_[resolve_info.copy_dest_base];
          if (!tip) {
            MTLTextureDescriptor* td = [[MTLTextureDescriptor alloc] init];
            td.textureType = MTLTextureType2DArray;
            td.pixelFormat = MTLPixelFormatR32Float;
            td.width = 1;
            td.height = 1;
            td.arrayLength = 1;
            td.mipmapLevelCount = 1;
            td.usage = MTLTextureUsageShaderRead;
            // Shared: the drain updates this texture CPU-side from the
            // POST-HOLD guest word, so the zero-luminance guard reaches the
            // path the tonemap actually samples. A GPU blit from the
            // snapshot bypassed the guard: one sun-blowout zero tile
            // latched exposure black (most view angles black live).
            td.storageMode = MTLStorageModeShared;
            id<MTLTexture> t = [((__bridge id<MTLTexture>)snap).device
                newTextureWithDescriptor:td];
            tip = (__bridge_retained void*)t;
          }
          if (tip) {
            texture_cache_->RegisterResolvedTipView(
                resolve_info.copy_dest_base, tip);
          }
        }
        if (xe_lineage_base() &&
            resolve_info.copy_dest_base == xe_lineage_base()) {
          XELOGW(
              "MetalLineage RESOLVE-REG draw={} base={:08X} {}x{} fmt={} "
              "(re-registers dims; coverage for the composite fetch)",
              trace_draw_index_, resolve_info.copy_dest_base, rw, rh,
              dest_pixel_format == MetalRenderTargetCache::kColorFormat
                  ? 0u
                  : uint32_t(dest_pixel_format));
        }
      }
      if (metal::GetMetalEnvFlags().resolve_log &&
          (!resolved || (!is_new_snapshot && !parent_snap))) {
        XELOGW(
            "MetalResolve @draw {} COLOR {:08X} {}x{}: resolved={} snap={} "
            "new={} parent={} (bridge {})",
            trace_draw_index_, resolve_info.copy_dest_base, rw, rh,
            resolved, snap != nullptr, is_new_snapshot,
            parent_snap != nullptr,
            resolved && is_new_snapshot ? "registered" : "NOT registered");
      }
      ColorResolveWritebackContext wb_ctx;
      wb_ctx.rw = rw;
      wb_ctx.rh = rh;
      wb_ctx.span_base = span_base;
      wb_ctx.span_row_length = span_row_length;
      wb_ctx.span_rows = span_rows;
      wb_ctx.span_pitch = span_pitch;
      wb_ctx.strip_y_offset = strip_y_offset;
      wb_ctx.dest_int_bits = dest_int_bits;
      wb_ctx.dest_pixel_format = dest_pixel_format;
      wb_ctx.exp_bias_scale = exp_bias_scale;
      wb_ctx.canonical_resolve = canonical_resolve;
      wb_ctx.canonical_prepared = canonical_prepared;
      wb_ctx.canonical_raw_copy = canonical_raw_copy;
      wb_ctx.shared_resolve_route = shared_resolve_route;
      wb_ctx.resolved = resolved;
      wb_ctx.lazy_wb_color = lazy_wb_color;
      wb_ctx.color_snap_deferred_outer = color_snap_deferred_outer;
      wb_ctx.lazy_extent_bytes = lazy_extent_bytes;
      wb_ctx.lazy_pitch_aligned = lazy_pitch_aligned;
      wb_ctx.lazy_ox = lazy_ox;
      wb_ctx.lazy_oy = lazy_oy;
      wb_ctx.parent_snap = parent_snap;
      wb_ctx.snap = snap;
      wb_ctx.assembly_snap = assembly_snap;
      wb_ctx.assembly_base = assembly_base;
      wb_ctx.assembly_pitch = assembly_pitch;
      wb_ctx.assembly_x = assembly_x;
      IssueCopyColorWriteback(resolve_info, wb_ctx);
      if (resolved && !parent_snap && texture_cache_) {
        texture_cache_->RefreshExistingFittedSnapshot(
            resolve_info.copy_dest_base);
      }
    } else {
      static uint32_t s_missing_color_rt_logs = 0;
      if (s_missing_color_rt_logs++ < 8) {
        XELOGW(
            "MetalCommandProcessor: color resolve base={} fmt={} has no "
            "rendered target",
            resolve_info.color_original_base,
            uint32_t(resolve_info.color_edram_info.format));
      }
    }
  }
  if (render_target_cache_) {
    render_target_cache_->EndDirectColorResolve();
  }
}

void MetalCommandProcessor::IssueCopyDepthWriteback(
    const draw_util::ResolveInfo& resolve_info,
    const DepthResolveWritebackContext& ctx) {
  const uint32_t rw = ctx.rw;
  const uint32_t rh = ctx.rh;
  const uint32_t strip_x_offset = ctx.strip_x_offset;
  const uint32_t strip_y_offset = ctx.strip_y_offset;
  const bool is_float24 = ctx.is_float24;
  const bool resolved = ctx.resolved;
  const bool lazy_wb_depth = ctx.lazy_wb_depth;
  const bool s_no_writeback_d = ctx.s_no_writeback_d;
  bool depth_snap_deferred = ctx.depth_snap_deferred;
  const uint32_t lazy_d_extent_bytes = ctx.lazy_d_extent_bytes;
  const uint32_t lazy_d_pitch_aligned = ctx.lazy_d_pitch_aligned;
  const uint32_t lazy_d_ox = ctx.lazy_d_ox;
  const uint32_t lazy_d_oy = ctx.lazy_d_oy;
  void* const snap = ctx.snap;
  const auto& dc_d_lazy = resolve_info.copy_dest_coordinate_info;
  // DEPTH RAM writeback: texture consumers get the snapshot (bridge),
  // but VFETCH consumers read guest RAM — JC2's memexport light-atlas VS
  // vfetches the 1024x1024 depth resolve at 121E1000, which stayed
  // permanently zero without this (the black-ambient root, one level
  // above the skipped exports). Blit the R32F snapshot to staging; the
  // canonical path stages the selected raw D24S8/D24FS8 word (including
  // stencil); the legacy fallback still packs its R32F snapshot.
  if (lazy_wb_depth && resolved) {
    DeferredSnapshotWriteback rec;
    rec.snapshot = snap;
    rec.guest_addr = resolve_info.copy_dest_base;
    rec.extent_start = resolve_info.copy_dest_extent_start;
    rec.extent_length = resolve_info.copy_dest_extent_length;
    rec.extent_bytes = lazy_d_extent_bytes;
    rec.width = rw;
    rec.height = rh;
    rec.strip_x_offset = strip_x_offset;
    rec.strip_y_offset = strip_y_offset;
    rec.dest_pitch_aligned = lazy_d_pitch_aligned;
    rec.dest_offset_x = lazy_d_ox;
    rec.dest_offset_y = lazy_d_oy;
    rec.dest_height_aligned =
        uint32_t(dc_d_lazy.height_aligned_div_32) << 5;
    rec.dest_format = 0u;
    rec.dest_bpp_log2 = 2u;
    rec.dest_endian =
        uint32_t(resolve_info.copy_dest_info.copy_dest_endian);
    rec.dest_number = 0u;
    rec.layout_swap_rb = 0u;
    rec.is_depth = 1u;
    rec.depth_is_float24 = is_float24 ? 1u : 0u;
    rec.draw_index = trace_draw_index_;
    rec.enqueue_swap = swap_count_;
    rec.authority_sequence = ++memory_authority_sequence_;
    rec.full_rect_geometry = false;
    RegisterDeferredSnapshotWriteback(rec);
  } else if (resolved && !s_no_writeback_d) {
    id<MTLDevice> wb_device = ((__bridge id<MTLTexture>)snap).device;
    // The staging buffer is allocated only when the GPU-resident scatter
    // below cannot take the resolve: a 720p depth resolve is a 3.6 MB
    // shared buffer, ~15 per Red Dead frame, that used to be created and
    // freed unused (~0.6% of the command-processor thread).
    // XE_METAL_DEPTH_STAGING_EAGER=1 restores the up-front allocation.
    static const bool s_depth_staging_eager =
        std::getenv("XE_METAL_DEPTH_STAGING_EAGER") != nullptr;
    id<MTLBuffer> staging =
        s_depth_staging_eager
            ? [wb_device newBufferWithLength:size_t(rw) * rh * 4u
                                     options:MTLResourceStorageModeShared]
            : nil;
    if (staging || !s_depth_staging_eager) {
      const bool canonical_depth_writeback =
          render_target_cache_->sample_edram_raster_enabled();
      bool writeback_encoded = false;
      // Stage B for depth (optimize-metal-gpu-resident-resolve-coherence):
      // scatter the raw guest words straight into the shared buffer under
      // the same eligibility as color; the record is then GPU-resident and
      // never needs a staging copy or a CPU drain wait.
      bool depth_scatter = false;
      // Resolve forwarding of the scatter (see the colour path).
      MetalSharedTextureCache::ResolveForwardTarget depth_forward_target;
      MetalRenderTargetCache::ResolveForward depth_forward;
      {
        const auto& dc_d = resolve_info.copy_dest_coordinate_info;
        uint32_t depth_extent_bytes = resolve_info.copy_dest_extent_start -
                                      resolve_info.copy_dest_base +
                                      resolve_info.copy_dest_extent_length;
        const bool allow_3d_depth_scatter =
            metal::GetMetalEnvFlags().gpu_resolve_3d ||
            (!resolve_info.copy_dest_info.copy_dest_array &&
             !resolve_info.copy_dest_info.copy_dest_slice);
        if (canonical_depth_writeback && GpuResolveScatterEnabled() &&
            shared_memory_ && depth_extent_bytes &&
            allow_3d_depth_scatter) {
          id<MTLBuffer> depth_scatter_buffer =
              (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
          auto dest_range = metal::GuestRange::FromBaseLength(
              resolve_info.copy_dest_base, depth_extent_bytes);
          if (depth_scatter_buffer && dest_range &&
              uint64_t(resolve_info.copy_dest_base) + depth_extent_bytes <=
                  depth_scatter_buffer.length) {
            bool overlapping_pending = false;
            for (const metal::PendingProducer& p :
                 SnapshotPendingProducers()) {
              if (p.range.Overlaps(*dest_range) &&
                  p.state != metal::TransitState::kGpuCurrentShared) {
                overlapping_pending = true;
                break;
              }
            }
            depth_scatter =
                !overlapping_pending &&
                shared_memory_->RequestRange(
                    resolve_info.copy_dest_extent_start,
                    resolve_info.copy_dest_extent_length);
          }
        }
        // Same null-buffer hazard as the color writeback (see there).
        PrepareTransferCommandBuffer(uint32_t(metal::MetalTransferSite::kResolve));
        if (depth_scatter) {
          MetalRenderTargetCache::CanonicalScatterDest depth_dest{
              resolve_info.copy_dest_base,
              (uint32_t(dc_d.pitch_aligned_div_32) << 5)
                  ? (uint32_t(dc_d.pitch_aligned_div_32) << 5)
                  : ((rw + 31u) & ~31u),
              uint32_t(dc_d.offset_x_div_8) << 3,
              uint32_t(dc_d.offset_y_div_8) << 3, depth_extent_bytes,
              resolve_info.copy_dest_info.copy_dest_array != 0,
              (uint32_t(dc_d.height_aligned_div_32) << 5)
                  ? (uint32_t(dc_d.height_aligned_div_32) << 5)
                  : ((rh + 31u) & ~31u),
              uint32_t(resolve_info.copy_dest_info.copy_dest_slice)};
          if (!depth_dest.is_3d && shared_texture_cache_ &&
              !trace_writer_.is_open() &&
              shared_texture_cache_->FindResolveForward(
                  depth_dest.dest_base, depth_dest.dest_pitch_aligned, 2u,
                  depth_dest.dest_offset_x, depth_dest.dest_offset_y, rw,
                  rh, depth_dest.dest_extent_bytes,
                  &depth_forward_target)) {
            depth_forward.texture = depth_forward_target.mtl_texture;
            depth_forward.kind = depth_forward_target.kind;
            depth_forward.endian = depth_forward_target.endian;
            depth_forward.width = depth_forward_target.width;
            depth_forward.height = depth_forward_target.height;
            depth_forward.origin_y = depth_forward_target.origin_y;
          }
          if (depth_snap_deferred) {
            writeback_encoded =
                render_target_cache_->ResolveCanonicalDepthFused(
                    frame_command_buffer_,
                    resolve_info.depth_edram_info.base_tiles,
                    resolve_info.depth_edram_info.pitch_tiles,
                    uint32_t(resolve_info.depth_edram_info.msaa_samples),
                    resolve_info.depth_edram_info.format,
                    uint32_t(resolve_info.coordinate_info
                                 .edram_offset_x_div_8)
                        << 3,
                    uint32_t(resolve_info.coordinate_info
                                 .edram_offset_y_div_8)
                        << 3,
                    uint32_t(resolve_info.copy_dest_coordinate_info
                                 .copy_sample_select),
                    snap, strip_y_offset, last_depth_pass_direction_,
                    shared_memory_->GetBuffer(), rw, rh,
                    uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
                    depth_dest,
                    depth_forward.texture ? &depth_forward : nullptr,
                    resolve_info.depth_edram_info.fill_half_pixel_offset !=
                        0);
            if (writeback_encoded) {
              depth_snap_deferred = false;
            }
          }
          if (depth_snap_deferred) {
            render_target_cache_->ResolveCanonicalToSnapshot(
                frame_command_buffer_, /*is_depth=*/true,
                resolve_info.depth_edram_info.base_tiles,
                resolve_info.depth_edram_info.pitch_tiles,
                uint32_t(resolve_info.depth_edram_info.msaa_samples),
                resolve_info.depth_edram_info.format,
                /*is_64bpp=*/false,
                uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8)
                    << 3,
                uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8)
                    << 3,
                uint32_t(resolve_info.copy_dest_coordinate_info
                             .copy_sample_select),
                /*dest_swap=*/false,
                /*raw_copy=*/false, snap, MTLPixelFormatR32Float, rw, rh,
                strip_y_offset, 1.0f, strip_x_offset, /*dest_int_bits=*/0,
                last_depth_pass_direction_,
                resolve_info.depth_edram_info.fill_half_pixel_offset != 0);
            depth_snap_deferred = false;
          }
          if (!writeback_encoded) {
            writeback_encoded =
                render_target_cache_->ResolveCanonicalDepthToBuffer(
                    frame_command_buffer_,
                    resolve_info.depth_edram_info.base_tiles,
                    resolve_info.depth_edram_info.pitch_tiles,
                    uint32_t(resolve_info.depth_edram_info.msaa_samples),
                    resolve_info.depth_edram_info.format,
                    uint32_t(resolve_info.coordinate_info
                                 .edram_offset_x_div_8)
                        << 3,
                    uint32_t(resolve_info.coordinate_info
                                 .edram_offset_y_div_8)
                        << 3,
                    uint32_t(resolve_info.copy_dest_coordinate_info
                                 .copy_sample_select),
                    shared_memory_->GetBuffer(), rw, rh,
                    uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
                    &depth_dest,
                    depth_forward.texture ? &depth_forward : nullptr);
          }
          if (!writeback_encoded) {
            depth_scatter = false;
          }
        } else if (depth_snap_deferred) {
          render_target_cache_->ResolveCanonicalToSnapshot(
              frame_command_buffer_, /*is_depth=*/true,
              resolve_info.depth_edram_info.base_tiles,
              resolve_info.depth_edram_info.pitch_tiles,
              uint32_t(resolve_info.depth_edram_info.msaa_samples),
              resolve_info.depth_edram_info.format,
              /*is_64bpp=*/false,
              uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8)
                  << 3,
              uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8)
                  << 3,
              uint32_t(resolve_info.copy_dest_coordinate_info
                           .copy_sample_select),
              /*dest_swap=*/false,
              /*raw_copy=*/false, snap, MTLPixelFormatR32Float, rw, rh,
              strip_y_offset, 1.0f, strip_x_offset, /*dest_int_bits=*/0,
              last_depth_pass_direction_,
              resolve_info.depth_edram_info.fill_half_pixel_offset != 0);
          depth_snap_deferred = false;
        }
        if (IssueCopyGpuResolveLog()) {
          // Same census as MetalGpuScatter for the depth path: which depth
          // resolves stay on the CPU writeback (their consumers then
          // commit and wait on the record instead of ordering after it).
          XELOGW(
              "MetalDepthScatter draw={} base={:08X} {}x{} fmt={} msaa={} "
              "pitch_aligned={} off=({},{}) extent={} canonical={} "
              "encoded={} scatter={}",
              trace_draw_index_, resolve_info.copy_dest_base, rw, rh,
              uint32_t(resolve_info.depth_edram_info.format),
              uint32_t(resolve_info.depth_edram_info.msaa_samples),
              uint32_t(dc_d.pitch_aligned_div_32) << 5,
              uint32_t(dc_d.offset_x_div_8) << 3,
              uint32_t(dc_d.offset_y_div_8) << 3, depth_extent_bytes,
              canonical_depth_writeback ? 1 : 0, writeback_encoded ? 1 : 0,
              depth_scatter ? 1 : 0);
        }
      }
      if (!depth_scatter && !staging) {
        staging = [wb_device newBufferWithLength:size_t(rw) * rh * 4u
                                         options:MTLResourceStorageModeShared];
      }
      if (depth_scatter) {
        // Encoded above, straight into the shared buffer.
      } else if (!staging) {
        // Allocation failed: nothing to write back into.
      } else if (canonical_depth_writeback) {
        writeback_encoded =
            render_target_cache_->ResolveCanonicalDepthToBuffer(
                frame_command_buffer_,
                resolve_info.depth_edram_info.base_tiles,
                resolve_info.depth_edram_info.pitch_tiles,
                uint32_t(resolve_info.depth_edram_info.msaa_samples),
                resolve_info.depth_edram_info.format,
                uint32_t(resolve_info.coordinate_info
                             .edram_offset_x_div_8)
                    << 3,
                uint32_t(resolve_info.coordinate_info
                             .edram_offset_y_div_8)
                    << 3,
                uint32_t(resolve_info.copy_dest_coordinate_info
                             .copy_sample_select),
                (__bridge void*)staging, rw, rh);
      } else {
        id<MTLCommandBuffer> wb_cb =
            (__bridge id<MTLCommandBuffer>)frame_command_buffer_;
        id<MTLBlitCommandEncoder> wb_blit = [wb_cb blitCommandEncoder];
        wb_blit.label = @"cp:depth-writeback-blit";
        [wb_blit copyFromTexture:(__bridge id<MTLTexture>)snap
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(strip_x_offset, strip_y_offset, 0)
                       sourceSize:MTLSizeMake(rw, rh, 1)
                         toBuffer:staging
                destinationOffset:0
           destinationBytesPerRow:rw * 4
         destinationBytesPerImage:rw * rh * 4];
        [wb_blit endEncoding];
        writeback_encoded = true;
      }
      const auto& dc = resolve_info.copy_dest_coordinate_info;
      uint32_t extent_bytes = resolve_info.copy_dest_extent_start -
                              resolve_info.copy_dest_base +
                              resolve_info.copy_dest_extent_length;
      if (writeback_encoded && !depth_scatter &&
          IssueCopyGpuResolveLog()) {
        // CPU-staged depth writeback (never GPU-current).
        XELOGW(
            "MetalCpuWriteback draw={} base={:08X} {}x{} depth fmt={} "
            "slice={} array={} canonical={}",
            trace_draw_index_, resolve_info.copy_dest_base, rw, rh,
            uint32_t(resolve_info.copy_dest_info.copy_dest_format),
            uint32_t(resolve_info.copy_dest_info.copy_dest_slice),
            uint32_t(resolve_info.copy_dest_info.copy_dest_array),
            canonical_depth_writeback ? 1 : 0);
      }
      if (writeback_encoded) {
        void* staging_retained = nullptr;
        if (!depth_scatter) {
          staging_retained = (__bridge_retained void*)staging;
        }
        pending_writebacks_.push_back(PendingWriteback{
            staging_retained,
            resolve_info.copy_dest_base, rw, rh, 4u,
            depth_scatter
                ? 0u
                : uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
            uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
            uint32_t(dc.pitch_aligned_div_32) << 5,
            uint32_t(dc.offset_x_div_8) << 3,
            uint32_t(dc.offset_y_div_8) << 3, extent_bytes,
            uint32_t(dc.height_aligned_div_32) << 5,
            uint32_t(resolve_info.copy_dest_info.copy_dest_slice),
            uint32_t(resolve_info.copy_dest_info.copy_dest_array),
            /*swap_rb=*/0u,
            /*layout_swap_rb=*/0u,
            /*packed_bytes=*/0u,
            S7TagsOff() ? 0 : CurrentEncodingSubmission(),
            uint32_t(resolve_info.copy_dest_info.copy_dest_format),
            trace_draw_index_, swap_count_,
            /*depth_encode=*/canonical_depth_writeback
                ? 0u
                : (is_float24 ? 2u : 1u),
            ++memory_authority_sequence_});
        if (depth_scatter) {
          pending_writebacks_.back().gpu_current = 1u;
          RegisterGpuResidentResolve(resolve_info.copy_dest_base,
                                     extent_bytes);
          if (depth_forward.encoded) {
            shared_texture_cache_->CompleteResolveForward(
                depth_forward_target);
          }
        }
      }
    }
  }
  if (depth_snap_deferred && snap) {
    PrepareTransferCommandBuffer(
        uint32_t(metal::MetalTransferSite::kResolve));
    render_target_cache_->ResolveCanonicalToSnapshot(
        frame_command_buffer_, /*is_depth=*/true,
        resolve_info.depth_edram_info.base_tiles,
        resolve_info.depth_edram_info.pitch_tiles,
        uint32_t(resolve_info.depth_edram_info.msaa_samples),
        resolve_info.depth_edram_info.format,
        /*is_64bpp=*/false,
        uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8) << 3,
        uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8) << 3,
        uint32_t(resolve_info.copy_dest_coordinate_info
                     .copy_sample_select),
        /*dest_swap=*/false,
        /*raw_copy=*/false, snap, MTLPixelFormatR32Float, rw, rh,
        strip_y_offset, 1.0f, strip_x_offset, /*dest_int_bits=*/0,
        last_depth_pass_direction_,
        resolve_info.depth_edram_info.fill_half_pixel_offset != 0);
    depth_snap_deferred = false;
  }
}

void MetalCommandProcessor::IssueCopyDepth(
    const draw_util::ResolveInfo& resolve_info) {
  // Depth resolve: deferred lighting samples the depth buffer as a texture to
  // reconstruct position (JC2/Sonic sample fmt 22/23 -> we returned null ->
  // black lighting). Our depth RT is Depth32Float, which Metal only samples as
  // depth2d while MSC shaders declare texture2d_array<float>; convert it to an
  // R32Float snapshot with a small fullscreen pass, and register that. The
  // source is the depth target the pass rendered (by the resolve's EDRAM
  // base), e.g. the shadow map and the scene depth are distinct textures.
  uint32_t rw = resolve_info.coordinate_info.width_div_8 * 8;
  uint32_t rh = resolve_info.height_div_8 * 8;
  if (rw && rh && kDepthEnabled && render_target_cache_ && texture_cache_ &&
      frame_command_buffer_) {
    uint32_t span_base, span_row_length, span_rows, span_pitch;
    resolve_info.GetCopyEdramTileSpan(span_base, span_row_length, span_rows,
                                      span_pitch);
    EndRenderEncoder(
        metal::MetalPassEndReason::kDepthResolve, 0,
        frame_open_ && render_target_cache_->ResolveSpanTouchesCurrentAttachments(
                           span_base, span_row_length, span_rows, span_pitch));
    // Multi-strip resolve: if this strip's destination lands inside an
    // existing (full-height) snapshot, convert into that snapshot at the row
    // offset — shaders sample the FIRST strip's base as the whole buffer.
    uint32_t strip_y_offset = 0;
    const uint32_t depth_strip_dest_offset_y =
        uint32_t(resolve_info.copy_dest_coordinate_info.offset_y_div_8) << 3;
    void* parent_snap = render_target_cache_->FindContainingSnapshot(
        resolve_info.copy_dest_base, uint64_t(MTLPixelFormatR32Float),
        &strip_y_offset, rw, rh + depth_strip_dest_offset_y);
    if (metal::GetMetalEnvFlags().resolve_log) {
      XELOGW(
          "MetalResolve @draw {} DEPTH: dest base={:08X} extent=[{:08X},+{}] "
          "rect={}x{} edram_base={} msaa={} parent={} parent_fmt={} strip_y={}",
          trace_draw_index_, resolve_info.copy_dest_base,
          resolve_info.copy_dest_extent_start,
          resolve_info.copy_dest_extent_length, rw, rh,
          resolve_info.depth_edram_info.base_tiles,
          uint32_t(resolve_info.depth_edram_info.msaa_samples),
          parent_snap != nullptr,
          parent_snap
              ? uint64_t(((__bridge id<MTLTexture>)parent_snap).pixelFormat)
              : 0,
          strip_y_offset);
    }
    // A piece narrower than its buffer (2026-11-29, Call of Duty: Modern
    // Warfare 2, GitHub #28). The sun shadow map is one 1024x2048 depth
    // texture, two 1024x1024 cascades stacked, fetched from the first
    // cascade's base. The second cascade is resolved with a rectangle
    // trimmed to what it covers: 976, 984 or 1024 wide at x = 0, or 968
    // wide at x = 32 (base + one 32x32 tile), and so on, with the guest
    // destination pitch still 1024. Only a full-width piece joined the
    // parent. Once one had (typically the first time the camera turns), the
    // parent grew to 2048 rows and served the fetch from then on, but every
    // later narrower piece became a snapshot of its own: the far cascade
    // stayed frozen at that frame, its shadows oversized and misplaced and
    // sliding as the player moves. A piece whose guest rows match the
    // parent's (destination pitch == parent width, no sub-tile x offset)
    // joins at the 32x32-tile position its base encodes, when it fits.
    // The parent still grows only from a full-width strip; until one comes
    // the fetch is a composite of two snapshots and reads memory. The right
    // column of a column-split buffer (Viva Pinata's water depth, Red Dead
    // Redemption's shadow atlas) now joins here, at the x the column join
    // gives it. XE_METAL_DEPTH_NARROW_STRIP=0 restores the equal-width rule.
    static const bool s_depth_narrow_strip = metal::ParseMetalEnvironmentFlag(
        std::getenv("XE_METAL_DEPTH_NARROW_STRIP"), true);
    const auto& piece_dest = resolve_info.copy_dest_coordinate_info;
    const uint32_t piece_dest_pitch =
        uint32_t(piece_dest.pitch_aligned_div_32) << 5;
    const bool narrow_piece =
        s_depth_narrow_strip && rw < piece_dest_pitch &&
        !piece_dest.offset_x_div_8 &&
        !resolve_info.copy_dest_info.copy_dest_array &&
        !resolve_info.copy_dest_info.copy_dest_slice;
    uint32_t narrow_join_x = 0;
    uint32_t narrow_parent_base = 0;
    if (narrow_piece) {
      // FindContainingSnapshot's linear row count assumed x = 0; find the
      // parent again by tile position.
      uint32_t tile_x = 0, tile_y = 0;
      parent_snap = render_target_cache_->FindContainingDepthTileSnapshot(
          resolve_info.copy_dest_base, piece_dest_pitch, rw,
          rh + (uint32_t(piece_dest.offset_y_div_8) << 3), &tile_x, &tile_y,
          &narrow_parent_base);
      strip_y_offset = tile_y;
      narrow_join_x = tile_x;
    }
    // The strip's rows start at its destination offset below the adjusted
    // base, as for colour.
    if (parent_snap &&
        !ApplyStripJoinDestOffset(resolve_info, strip_y_offset)) {
      parent_snap = nullptr;
      strip_y_offset = 0;
      narrow_join_x = 0;
    }
    // Address containment alone doesn't prove that this resolve is a
    // vertical strip of the earlier snapshot. Tiled column resolves may
    // have nearby adjusted bases whose byte delta happens to look like a row
    // offset. Joining those clips the bottom and makes later columns sample
    // stale/repeated depth. Require the same concrete texture compatibility
    // and fit used by the color path.
    if (parent_snap) {
      id<MTLTexture> parent_tex = (__bridge id<MTLTexture>)parent_snap;
      const uint32_t parent_w =
          uint32_t(parent_tex.width) / draw_resolution_scale_x_;
      const bool width_fits =
          narrow_piece ? (piece_dest_pitch == parent_w &&
                          narrow_join_x + rw <= parent_w)
                       : rw == parent_w;
      if (parent_tex.pixelFormat != MTLPixelFormatR32Float || !width_fits ||
          strip_y_offset + rh >
              uint32_t(parent_tex.height) / draw_resolution_scale_y_) {
        parent_snap = nullptr;
        strip_y_offset = 0;
        narrow_join_x = 0;
      } else if (narrow_piece) {
        static uint32_t s_narrow_join_logs = 0;
        if (s_narrow_join_logs++ < 8 ||
            metal::GetMetalEnvFlags().resolve_log) {
          XELOGI(
              "MetalResolve: depth piece {:08X} {}x{} (pitch {}) joins the "
              "{}-wide parent at ({}, {})",
              resolve_info.copy_dest_base, rw, rh, piece_dest_pitch,
              parent_w, narrow_join_x, strip_y_offset);
        }
      }
    }
    if (!parent_snap) {
      render_target_cache_->NoteSnapshotStripContinuation(
          resolve_info.copy_dest_base, rw, rh, MTLPixelFormatR32Float,
          texture_cache_->WasDepthTargetFetched(resolve_info.copy_dest_base),
          [this](uint32_t snap_base) {
            return texture_cache_->GetMaxDepthFetchHeight(snap_base);
          });
    }
    void* snap = parent_snap;
    bool is_new_snapshot = false;
    uint32_t strip_x_offset = narrow_join_x;
    uint32_t raw_depth_base = 0;
    uint32_t raw_depth_w = 0;
    uint32_t raw_depth_h = 0;
    if (narrow_piece && parent_snap && narrow_parent_base &&
        strip_y_offset == 0) {
      raw_depth_base = narrow_parent_base;
      raw_depth_w = piece_dest_pitch;
      raw_depth_h = rh;
    }
    // Column-strip depth destination (2026-10-03, Viva Pinata title
    // screen): the guest resolves a 1280-pitch scene depth as two 640x720
    // columns, the second at the tiled address of x = 640, and samples the
    // FIRST column's base as the whole 1280x720 buffer. Depth is always
    // served from its snapshot, so the parent object must hold both
    // columns: allocate it at the destination pitch and resolve each column
    // at its x. The later column does not register its own base (it would
    // alias the parent without the x offset). XE_METAL_DEPTH_COLUMN_JOIN=0
    // restores one snapshot per column base.
    // Quadrants (2026-11-11, NBA Street Homecourt): a 4x MSAA 1280x720
    // scene is four tiles, 640x384 twice and 640x336 twice, and its depth
    // resolves as four pieces of one 1280-pitch buffer the depth-of-field
    // pass fetches from the first piece's base. The lower pair is a strip
    // too narrow for the vertical join and a column that does not start at
    // row 0, so each became a snapshot of its own and the parent kept rows
    // 0 to 383: everything below row 384 was blurred as if far away. A
    // column that starts on the row where the parent's first column ended
    // joins the parent there. XE_METAL_DEPTH_QUADRANT_JOIN=0 restores
    // columns from row 0 only.
    static const bool s_depth_column_join = metal::ParseMetalEnvironmentFlag(
        std::getenv("XE_METAL_DEPTH_COLUMN_JOIN"), true);
    static const bool s_depth_quadrant_join =
        metal::ParseMetalEnvironmentFlag(
            std::getenv("XE_METAL_DEPTH_QUADRANT_JOIN"), true);
    if (!snap && s_depth_column_join &&
        render_target_cache_->sample_edram_raster_enabled() &&
        !resolve_info.copy_dest_info.copy_dest_array) {
      const auto& dca = resolve_info.copy_dest_coordinate_info;
      uint32_t dest_pitch = uint32_t(dca.pitch_aligned_div_32) << 5;
      if (dest_pitch > rw && !dca.offset_x_div_8 && !dca.offset_y_div_8) {
        uint32_t base0 = resolve_info.copy_dest_base;
        uint32_t x = 0;
        uint32_t y = 0;
        for (const auto& column : depth_column_pitches_) {
          if (column.second != dest_pitch ||
              resolve_info.copy_dest_base <= column.first) {
            continue;
          }
          uint32_t delta = resolve_info.copy_dest_base - column.first;
          for (uint32_t xx = 32; xx < dest_pitch; xx += 32) {
            if (uint32_t(texture_address::Tiled2D(int32_t(xx), 0, dest_pitch,
                                                  2)) == delta) {
              base0 = column.first;
              x = xx;
              break;
            }
          }
          if (x) {
            break;
          }
          // The second row of columns. The parent is 1280 wide, so its
          // snapshot has 720 rows whatever the first column's height.
          auto first_rows = depth_column_rows_.find(column.first);
          if (!s_depth_quadrant_join || dest_pitch < 1280 ||
              first_rows == depth_column_rows_.end() ||
              !first_rows->second || (first_rows->second & 31) ||
              first_rows->second + rh > 720) {
            continue;
          }
          for (uint32_t xx = 0; xx < dest_pitch; xx += 32) {
            if (uint32_t(texture_address::Tiled2D(
                    int32_t(xx), int32_t(first_rows->second), dest_pitch,
                    2)) == delta) {
              base0 = column.first;
              x = xx;
              y = first_rows->second;
              break;
            }
          }
          if (y) {
            break;
          }
        }
        if (x + rw <= dest_pitch) {
          void* column_snap = render_target_cache_->EnsureResolveSnapshot(
              base0, dest_pitch, rh, MTLPixelFormatR32Float);
          if (column_snap) {
            if (!depth_column_pitches_.count(base0)) {
              XELOGI(
                  "MetalResolve: depth column parent base={:08X} pitch={} "
                  "rows={} (first column {}x{})",
                  base0, dest_pitch, rh, rw, rh);
            }
            depth_column_pitches_[base0] = dest_pitch;
            if (!x && !y) {
              depth_column_rows_[base0] = rh;
            } else if (y) {
              static uint32_t s_quadrant_logs = 0;
              if (s_quadrant_logs++ < 8) {
                XELOGI(
                    "MetalResolve: depth quadrant {:08X} {}x{} joins the "
                    "parent at {:08X} at ({}, {})",
                    resolve_info.copy_dest_base, rw, rh, base0, x, y);
              }
            }
            snap = column_snap;
            strip_x_offset = x;
            strip_y_offset = y;
            if (!y) {
              raw_depth_base = base0;
              raw_depth_w = dest_pitch;
              raw_depth_h = rh;
            }
            // The x = 0 column (re)registers the parent base; a later column
            // is a join and must not register.
            is_new_snapshot = !x && !y;
          }
        }
      }
    }
    if (!deferred_writebacks_.empty()) {
      const auto& dc_d_pre = resolve_info.copy_dest_coordinate_info;
      const uint32_t pre_d_pitch =
          (uint32_t(dc_d_pre.pitch_aligned_div_32) << 5)
              ? (uint32_t(dc_d_pre.pitch_aligned_div_32) << 5)
              : ((rw + 31u) & ~31u);
      PrepareDeferredWritebacksForOverwrite(
          nullptr, resolve_info.copy_dest_base,
          resolve_info.copy_dest_extent_start,
          resolve_info.copy_dest_extent_length, rw, rh, strip_x_offset,
          strip_y_offset, pre_d_pitch,
          uint32_t(dc_d_pre.offset_x_div_8) << 3,
          uint32_t(dc_d_pre.offset_y_div_8) << 3, 2u);
    }
    if (!snap) {
      snap = render_target_cache_->EnsureResolveSnapshot(
          resolve_info.copy_dest_base, rw, rh, MTLPixelFormatR32Float,
          /*full_overwrite=*/true,
          texture_cache_->GetMaxDepthFetchHeight(resolve_info.copy_dest_base),
          [this](uint32_t strip_base) {
            return texture_cache_->WasDepthTargetFetched(strip_base);
          });
      is_new_snapshot = snap != nullptr;
      strip_y_offset = 0;
      if (is_new_snapshot) {
        raw_depth_base = resolve_info.copy_dest_base;
        raw_depth_w = rw;
        raw_depth_h = rh;
      }
    }
    // Per-owner conversion (the span can be owned piecewise): depth owners
    // read directly, color owners (raw EDRAM bits, e.g. the restored trace
    // snapshot) decode the guest 24-bit depth.
    bool is_float24 = resolve_info.depth_edram_info.format ==
                      uint32_t(xenos::DepthRenderTargetFormat::kD24FS8);
    const bool s_no_writeback_d = metal::GetMetalEnvFlags().no_writeback;
    const bool s_resolve_fused_d = metal::GetMetalEnvFlags().resolve_fused;
    const auto& dc_d_lazy = resolve_info.copy_dest_coordinate_info;
    const uint32_t lazy_d_extent_bytes =
        resolve_info.copy_dest_extent_start - resolve_info.copy_dest_base +
        resolve_info.copy_dest_extent_length;
    const uint32_t lazy_d_pitch_aligned =
        (uint32_t(dc_d_lazy.pitch_aligned_div_32) << 5)
            ? (uint32_t(dc_d_lazy.pitch_aligned_div_32) << 5)
            : ((rw + 31u) & ~31u);
    const uint32_t lazy_d_ox = uint32_t(dc_d_lazy.offset_x_div_8) << 3;
    const uint32_t lazy_d_oy = uint32_t(dc_d_lazy.offset_y_div_8) << 3;
    if (!deferred_writebacks_.empty()) {
      PrepareDeferredWritebacksForOverwrite(
          snap, resolve_info.copy_dest_base,
          resolve_info.copy_dest_extent_start,
          resolve_info.copy_dest_extent_length, rw, rh, strip_x_offset,
          strip_y_offset, lazy_d_pitch_aligned, lazy_d_ox, lazy_d_oy, 2u);
    }
    bool resolved = false;
    bool depth_snap_deferred = false;
    bool lazy_wb_depth = false;
    if (snap && render_target_cache_->sample_edram_raster_enabled()) {
      const bool direct_depth =
          render_target_cache_->BeginDirectDepthResolve(
              resolve_info.depth_edram_info.base_tiles,
              resolve_info.depth_edram_info.pitch_tiles,
              uint32_t(resolve_info.depth_edram_info.msaa_samples),
              resolve_info.depth_edram_info.format, span_base,
              span_row_length, span_rows, span_pitch,
              uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8)
                  << 3,
              uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8)
                  << 3,
              rw, rh,
              uint32_t(resolve_info.copy_dest_coordinate_info
                           .copy_sample_select),
              snap);
      const bool depth_prepared =
          direct_depth ||
          render_target_cache_->PrepareCanonicalEdramForResolve(
              span_base, span_row_length, span_rows, span_pitch);
      // Lazy depth RAM writeback materializes from the R32F snapshot, which
      // carries no stencil plane and zeroes the low 8 stencil bits. Only defer
      // when every tile in the resolve span is proven stencil-zero (e.g. shadow
      // maps); spans with live stencil use the exact fused/canonical path so
      // games that read resolved D24S8/D24FS8 stencil from RAM (Forza Horizon,
      // Midnight Club: LA player-car motion-blur masks) keep their stencil.
      static const bool s_lazy_depth_stencil_guard =
          metal::ParseMetalEnvironmentFlag(
              std::getenv("XE_METAL_LAZY_WRITEBACK_DEPTH_STENCIL_GUARD"), true);
      const bool depth_span_has_stencil =
          s_lazy_depth_stencil_guard &&
          render_target_cache_->SpanMayHaveNonZeroStencil(
              span_base, span_row_length, span_rows, span_pitch);
      if (LazyWritebackDepthEnabled() && !depth_span_has_stencil &&
          depth_prepared && !s_no_writeback_d &&
          strip_x_offset == 0 && GpuResolveScatterEnabled() &&
          shared_memory_ && !trace_writer_.is_open() &&
          !trace_playback_context() &&
          lazy_read_callback_handle_ != nullptr &&
          !resolve_info.copy_dest_info.copy_dest_array &&
          !resolve_info.copy_dest_info.copy_dest_slice &&
          lazy_d_extent_bytes > 0 &&
          lazy_wb_cpu_read_bases_.find(resolve_info.copy_dest_base) ==
              lazy_wb_cpu_read_bases_.end()) {
        id<MTLBuffer> sh_buf =
            (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
        auto dest_range = metal::GuestRange::FromBaseLength(
            resolve_info.copy_dest_base, lazy_d_extent_bytes);
        if (sh_buf && dest_range &&
            uint64_t(resolve_info.copy_dest_base) + lazy_d_extent_bytes <=
                sh_buf.length) {
          bool overlap_non_lazy = false;
          for (const metal::PendingProducer& p : SnapshotPendingProducers()) {
            if (p.range.Overlaps(*dest_range) &&
                p.state != metal::TransitState::kGpuCurrentShared) {
              overlap_non_lazy = true;
              break;
            }
          }
          if (!overlap_non_lazy) {
            lazy_wb_depth = true;
          }
        }
      }
      depth_snap_deferred =
          !lazy_wb_depth && s_resolve_fused_d && depth_prepared &&
          (((__bridge id<MTLTexture>)snap).usage &
           MTLTextureUsageShaderWrite) &&
          !s_no_writeback_d && strip_x_offset == 0 &&
          GpuResolveScatterEnabled() && shared_memory_ &&
          !resolve_info.copy_dest_info.copy_dest_array &&
          !resolve_info.copy_dest_info.copy_dest_slice;
      if (depth_snap_deferred) {
        resolved = true;
      } else if (depth_prepared) {
        resolved = render_target_cache_->ResolveCanonicalToSnapshot(
            frame_command_buffer_, /*is_depth=*/true,
            resolve_info.depth_edram_info.base_tiles,
            resolve_info.depth_edram_info.pitch_tiles,
            uint32_t(resolve_info.depth_edram_info.msaa_samples),
            resolve_info.depth_edram_info.format,
            /*is_64bpp=*/false,
            uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8) << 3,
            uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8) << 3,
            uint32_t(resolve_info.copy_dest_coordinate_info
                         .copy_sample_select),
            /*dest_swap=*/false,
            /*raw_copy=*/false, snap, MTLPixelFormatR32Float, rw, rh,
            strip_y_offset, 1.0f, strip_x_offset, /*dest_int_bits=*/0,
            last_depth_pass_direction_,
            resolve_info.depth_edram_info.fill_half_pixel_offset != 0);
      }
    } else if (snap) {
      resolved = render_target_cache_->ResolveDepthToSnapshot(
          frame_command_buffer_, span_base, span_row_length, span_rows,
          span_pitch,
          uint32_t(resolve_info.depth_edram_info.msaa_samples), is_float24,
          snap, rw, rh, strip_y_offset);
    }
    if (resolved) {
      // A depth resolve cannot produce color layout metadata. Advance
      // provenance even when it reuses an existing snapshot so any prior
      // color layout at this base is rejected.
      ++resolve_snapshot_generation_[resolve_info.copy_dest_base];
      if (snap && last_depth_pass_direction_ != 0) {
        const uint32_t base = resolve_info.copy_dest_base;
        frame_depth_candidates_.erase(
            std::remove_if(frame_depth_candidates_.begin(),
                           frame_depth_candidates_.end(),
                           [base](const FrameSceneDepthCandidate& c) {
                             return c.copy_dest_base == base;
                           }),
            frame_depth_candidates_.end());
        frame_depth_candidates_.push_back({base, last_depth_pass_direction_});
      }
    }
    if (resolved && is_new_snapshot) {
      texture_cache_->RegisterResolvedTarget(resolve_info.copy_dest_base,
                                             snap, rw, rh, /*is_depth=*/true,
                                             /*requires_fetch_swizzle=*/true,
                                             resolve_info.copy_dest_extent_start,
                                             resolve_info.copy_dest_extent_length);
    } else if (resolved && snap) {
      // Joined a parent snapshot (vertical strip, narrow piece, or
      // column/quadrant): retire any stale standalone bridge registered at this
      // strip's base on an earlier frame so it neither serves frozen depth nor
      // falsely keeps DepthFetchIsComposite true on the parent.
      texture_cache_->RetireResolvedTargetAtBase(resolve_info.copy_dest_base,
                                                 snap);
    }
    DepthResolveWritebackContext wb_ctx;
    wb_ctx.rw = rw;
    wb_ctx.rh = rh;
    wb_ctx.strip_x_offset = strip_x_offset;
    wb_ctx.strip_y_offset = strip_y_offset;
    wb_ctx.is_float24 = is_float24;
    wb_ctx.resolved = resolved;
    wb_ctx.lazy_wb_depth = lazy_wb_depth;
    wb_ctx.s_no_writeback_d = s_no_writeback_d;
    wb_ctx.depth_snap_deferred = depth_snap_deferred;
    wb_ctx.lazy_d_extent_bytes = lazy_d_extent_bytes;
    wb_ctx.lazy_d_pitch_aligned = lazy_d_pitch_aligned;
    wb_ctx.lazy_d_ox = lazy_d_ox;
    wb_ctx.lazy_d_oy = lazy_d_oy;
    wb_ctx.snap = snap;
    IssueCopyDepthWriteback(resolve_info, wb_ctx);
    if (resolved && is_new_snapshot && texture_cache_) {
      texture_cache_->RefreshExistingFittedSnapshot(
          resolve_info.copy_dest_base);
    }
    // Draw resolution scaling: populate an exact-sized RGBA8Unorm companion
    // holding the raw packed D24S8/D24FS8 depth+stencil words before
    // EndDirectDepthResolve() so color-aliased k_8_8_8_8 restores read
    // full-resolution depth and stencil instead of 1x guest RAM.
    if (metal::GetMetalEnvFlags().scaled_raw_depth_cover &&
        (draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1) &&
        resolved && raw_depth_base && raw_depth_w && raw_depth_h &&
        strip_y_offset == 0 &&
        render_target_cache_->sample_edram_raster_enabled() &&
        !resolve_info.copy_dest_info.copy_dest_array &&
        !resolve_info.copy_dest_info.copy_dest_slice) {
      void* raw_depth_snap = render_target_cache_->EnsureRawDepthSnapshot(
          raw_depth_base, raw_depth_w, raw_depth_h);
      if (raw_depth_snap) {
        PrepareTransferCommandBuffer(
            uint32_t(metal::MetalTransferSite::kResolve));
        if (render_target_cache_->ResolveCanonicalDepthRawRgba8ToSnapshot(
                frame_command_buffer_,
                resolve_info.depth_edram_info.base_tiles,
                resolve_info.depth_edram_info.pitch_tiles,
                uint32_t(resolve_info.depth_edram_info.msaa_samples),
                resolve_info.depth_edram_info.format,
                uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8)
                    << 3,
                uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8)
                    << 3,
                uint32_t(resolve_info.copy_dest_coordinate_info
                             .copy_sample_select),
                raw_depth_snap, rw, rh, strip_y_offset, strip_x_offset,
                resolve_info.depth_edram_info.fill_half_pixel_offset != 0)) {
          texture_cache_->SetResolvedTargetRawDepthTexture(
              raw_depth_base, raw_depth_snap, raw_depth_w, raw_depth_h,
              strip_x_offset, rw, is_new_snapshot,
              uint32_t(resolve_info.copy_dest_info.copy_dest_endian));
        }
      }
    }
    render_target_cache_->EndDirectDepthResolve();
  }
}

void MetalCommandProcessor::IssueCopyClears(
    const draw_util::ResolveInfo& resolve_info) {
  // Resolve CLEARS: guests set render-target base values this way (JC2's
  // quarter-res scene multiplies by DESTINATION — an unset base of 0 blackens
  // the chain; shadow cascades clear depth between renders).
  {
    if (metal::GetMetalEnvFlags().resolve_log) {
      XELOGW("MetalResolveClearReq @draw {}: copy_depth={} clear_color={} "
             "clear_depth={} copy_control={:08X} cb={}",
             trace_draw_index_, uint32_t(resolve_info.IsCopyingDepth()),
             uint32_t(resolve_info.IsClearingColor()),
             uint32_t(resolve_info.IsClearingDepth()),
             resolve_info.rb_copy_control.value,
             frame_command_buffer_ != nil);
    }
  }
  if ((resolve_info.IsClearingColor() || resolve_info.IsClearingDepth()) &&
      render_target_cache_ && frame_command_buffer_) {
    uint32_t span_base, span_row_length, span_rows, span_pitch;
    resolve_info.GetCopyEdramTileSpan(span_base, span_row_length, span_rows,
                                      span_pitch);
    {
      // Census own/other: the copied surface's span, plus the other surface a
      // dual clear names through its own edram_info.
      bool touches = false;
      if (frame_open_) {
        touches = render_target_cache_->ResolveSpanTouchesCurrentAttachments(
            span_base, span_row_length, span_rows, span_pitch);
        if (!touches && resolve_info.IsClearingDepth()) {
          uint32_t b, rl, r;
          draw_util::GetResolveEdramTileSpan(resolve_info.depth_edram_info,
                                             resolve_info.coordinate_info,
                                             resolve_info.height_div_8, b, rl,
                                             r);
          touches = render_target_cache_->ResolveSpanTouchesCurrentAttachments(
              b, rl, r, resolve_info.depth_edram_info.pitch_tiles);
        }
        if (!touches && resolve_info.IsClearingColor()) {
          uint32_t b, rl, r;
          draw_util::GetResolveEdramTileSpan(resolve_info.color_edram_info,
                                             resolve_info.coordinate_info,
                                             resolve_info.height_div_8, b, rl,
                                             r);
          touches = render_target_cache_->ResolveSpanTouchesCurrentAttachments(
              b, rl, r, resolve_info.color_edram_info.pitch_tiles);
        }
      }
      EndRenderEncoder(metal::MetalPassEndReason::kResolveClear, 0, touches);
    }
    if (metal::GetMetalEnvFlags().resolve_log) {
      XELOGW(
          "MetalResolveClear @draw {}: color={} depth={} span base={} "
          "rowlen={} rows={} pitch={} c_edram(base={} pitch={} msaa={}) "
          "d_edram(base={} pitch={} msaa={}) clearval c={:08X} d={:08X}",
          trace_draw_index_, uint32_t(resolve_info.IsClearingColor()),
          uint32_t(resolve_info.IsClearingDepth()), span_base, span_row_length,
          span_rows, span_pitch, resolve_info.color_edram_info.base_tiles,
          resolve_info.color_edram_info.pitch_tiles,
          uint32_t(resolve_info.color_edram_info.msaa_samples),
          resolve_info.depth_edram_info.base_tiles,
          resolve_info.depth_edram_info.pitch_tiles,
          uint32_t(resolve_info.depth_edram_info.msaa_samples),
          resolve_info.rb_color_clear, resolve_info.rb_depth_clear);
    }
    // Each clear must use ITS OWN surface's tile span: GetCopyEdramTileSpan
    // returns the span of the surface being COPIED (color unless
    // IsCopyingDepth), but a dual clear also names the OTHER surface via its
    // own edram_info. Passing the color span (base 768) to the depth clear
    // found no depth owners there and silently did nothing — the guest's
    // depth never cleared between the 720p half-passes, and the composite's
    // depth tests ran against the previous half's stale depth (the hard
    // half-screen seam: sky/objects failing GE tests only below y=384).
    const bool canonical_clear =
        render_target_cache_->sample_edram_raster_enabled();
    const uint32_t clear_source_x =
        uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8) << 3;
    const uint32_t clear_source_y =
        uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8) << 3;
    const uint32_t clear_width =
        uint32_t(resolve_info.coordinate_info.width_div_8) << 3;
    const uint32_t clear_height = resolve_info.height_div_8 << 3;
    // Match the reference backends' command order. If the declared depth and
    // color spans alias, the later color clear is the final physical producer.
    if (resolve_info.IsClearingDepth()) {
      uint32_t dbase, drowlen, drows;
      draw_util::GetResolveEdramTileSpan(resolve_info.depth_edram_info,
                                         resolve_info.coordinate_info,
                                         resolve_info.height_div_8, dbase,
                                         drowlen, drows);
      bool cleared = canonical_clear &&
                     render_target_cache_->PerformAttachmentDepthResolveClear(
                         frame_command_buffer_, dbase, drowlen, drows,
                         resolve_info.depth_edram_info.pitch_tiles,
                         resolve_info.depth_edram_info.base_tiles,
                         resolve_info.depth_edram_info.pitch_tiles,
                         uint32_t(resolve_info.depth_edram_info.msaa_samples),
                         resolve_info.depth_edram_info.format, clear_source_x,
                         clear_source_y, clear_width, clear_height,
                         resolve_info.rb_depth_clear);
      cleared = cleared ||
                (canonical_clear &&
                 render_target_cache_->PerformCanonicalResolveClear(
                     frame_command_buffer_, dbase, drowlen, drows,
                     resolve_info.depth_edram_info.pitch_tiles,
                     resolve_info.depth_edram_info.base_tiles,
                     resolve_info.depth_edram_info.pitch_tiles,
                     uint32_t(resolve_info.depth_edram_info.msaa_samples),
                     /*is_depth=*/true, /*is_64bpp=*/false, clear_source_x,
                     clear_source_y, clear_width, clear_height,
                     resolve_info.rb_depth_clear, resolve_info.rb_depth_clear));
      if (!cleared) {
        render_target_cache_->PerformResolveClear(
            frame_command_buffer_, dbase, drowlen, drows,
            resolve_info.depth_edram_info.pitch_tiles, /*is_depth=*/true,
            resolve_info.rb_depth_clear);
      }
    }
    if (resolve_info.IsClearingColor()) {
      // The packed clear value's low and high dwords (Canary 16e1eb8e2): for
      // 64bpp formats RB_COLOR_CLEAR_LO is the low dword (red | green << 16
      // for 16_16_16_16, red for 32_32_FLOAT) and RB_COLOR_CLEAR the high;
      // 32bpp clears take only RB_COLOR_CLEAR.
      const bool color_64bpp =
          resolve_info.color_edram_info.format_is_64bpp != 0;
      const uint32_t color_clear_lo = color_64bpp
                                          ? resolve_info.rb_color_clear_lo
                                          : resolve_info.rb_color_clear;
      const uint32_t color_clear_hi = resolve_info.rb_color_clear;
      uint32_t cbase, crowlen, crows;
      draw_util::GetResolveEdramTileSpan(resolve_info.color_edram_info,
                                         resolve_info.coordinate_info,
                                         resolve_info.height_div_8, cbase,
                                         crowlen, crows);
      bool cleared = canonical_clear &&
                     render_target_cache_->PerformAttachmentColorResolveClear(
                         frame_command_buffer_, cbase, crowlen, crows,
                         resolve_info.color_edram_info.pitch_tiles,
                         resolve_info.color_edram_info.base_tiles,
                         resolve_info.color_edram_info.pitch_tiles,
                         uint32_t(
                             resolve_info.color_edram_info.msaa_samples),
                         resolve_info.color_edram_info.format_is_64bpp != 0,
                         clear_source_x, clear_source_y, clear_width,
                         clear_height, color_clear_lo, color_clear_hi);
      cleared = cleared ||
                (canonical_clear &&
                     render_target_cache_->PerformCanonicalResolveClear(
                         frame_command_buffer_, cbase, crowlen, crows,
                         resolve_info.color_edram_info.pitch_tiles,
                         resolve_info.color_edram_info.base_tiles,
                         resolve_info.color_edram_info.pitch_tiles,
                         uint32_t(
                             resolve_info.color_edram_info.msaa_samples),
                         /*is_depth=*/false,
                         resolve_info.color_edram_info.format_is_64bpp != 0,
                         clear_source_x, clear_source_y, clear_width,
                         clear_height, color_clear_lo, color_clear_hi));
      if (!cleared) {
        if (IssueCopyCanonicalSyncLog()) {
          XELOGW("MetalCanonicalSync colour-clear FALLBACK draw={} canonical={} "
                 "base={} pitch={} msaa={} 64bpp={} span=[{},+{}x{}] "
                 "rect=({},{} {}x{})",
                 trace_draw_index_, canonical_clear,
                 resolve_info.color_edram_info.base_tiles,
                 resolve_info.color_edram_info.pitch_tiles,
                 uint32_t(resolve_info.color_edram_info.msaa_samples),
                 resolve_info.color_edram_info.format_is_64bpp, cbase, crowlen,
                 crows, clear_source_x, clear_source_y, clear_width,
                 clear_height);
        }
        render_target_cache_->PerformResolveClear(
            frame_command_buffer_, cbase, crowlen, crows,
            resolve_info.color_edram_info.pitch_tiles, /*is_depth=*/false,
            resolve_info.rb_color_clear);
      }
    }
  }
}

bool MetalCommandProcessor::IssueCopy() {
  // First slice of the EDRAM->guest resolve (the gameplay gray-screen blocker):
  // decode the resolve with the reusable draw_util helper and record the guest
  // destination base so the texture cache can bridge it to our color RT. No data
  // is copied yet -- this pass logs what JC2 resolves so the RT-as-texture bridge
  // can be built against real addresses/formats.
  // GetResolveInfo decodes the resolve rectangle from vf0 on the host. The
  // D3D9 convention says the CPU normally writes these vertices, but the
  // authority contract must cover the factual address rather than assume its
  // writer. Resolve an aliased pending producer before the host dereference.
  xenos::xe_gpu_vertex_fetch_t resolve_fetch =
      register_file_->GetVertexFetch(0);
  if (resolve_fetch.type == xenos::FetchConstantType::kVertex &&
      resolve_fetch.size == 3 * 2) {
    uint32_t resolve_vertices_address =
        xenos::CpuToGpu(resolve_fetch.address * sizeof(uint32_t));
    if (!PrepareGuestMemoryForHostRead(
            resolve_vertices_address,
            resolve_fetch.size * sizeof(uint32_t))) {
      XELOGE(
          "MetalCommandProcessor: failed to converge resolve vf0 {:08X}+{}",
          resolve_vertices_address,
          resolve_fetch.size * uint32_t(sizeof(uint32_t)));
      return false;
    }
  }

  Shader* active_vs = active_vertex_shader();
  if (active_vs && !active_vs->is_ucode_analyzed()) {
    StringBuffer ucode_disasm;
    active_vs->AnalyzeUcode(ucode_disasm);
  }
  draw_util::ResolveInfo resolve_info;
  if (!draw_util::GetResolveInfo(*register_file_, *memory_, trace_writer_,
                                 draw_resolution_scale_x_,
                                 draw_resolution_scale_y_,
                                 /*fixed_rg16_truncated_to_minus_1_to_1=*/false,
                                 /*fixed_rgba16_truncated_to_minus_1_to_1=*/false,
                                 resolve_info, active_vs)) {
    return true;
  }
  // A depth target written under an aliased color owner (Dark's G-buffer)
  // must reach the owner's words before they are resolved.
  if (render_target_cache_) {
    render_target_cache_->FlushAliasedDepthMerge();
  }
  // Copy command 2 (compare to k_DXT3A_AS_1_1_1_1) is dispatched through the
  // shared resolve compute shader (resolve_dxt3aas1111_cs) against canonical
  // EDRAM below; if shared pipelines are unavailable, skip the copy but still
  // perform any clears.
  if (resolve_info.rb_copy_control.copy_command ==
          xenos::CopyCommand::kConvertTo1111 &&
      !resolve_shader_pipelines_.initialized()) {
    static uint32_t s_convert_1111_logs = 0;
    if (s_convert_1111_logs++ < 4) {
      XELOGW("Metal: resolve copy command 2 (DXT3A as 1_1_1_1) copy skipped");
    }
    resolve_info.copy_dest_extent_length = 0;
  }
  {
    // Upstream-delta census (2026-10-09): depth resolved out of a
    // multisampled surface (Canary cc4981a46: tiled MSAA titles resolve
    // sample 0 depth and test against it again).
    static const bool s_resolve_census =
        std::getenv("XE_GPU_DELTA_CENSUS") != nullptr;
    if (s_resolve_census && resolve_info.IsCopyingDepth() &&
        resolve_info.depth_edram_info.msaa_samples !=
            xenos::MsaaSamples::k1X) {
      uint64_t n = DeltaCensusKeyedCount(
          5, uint64_t(resolve_info.depth_edram_info.msaa_samples) |
                 (uint64_t(resolve_info.copy_dest_coordinate_info
                               .copy_sample_select)
                  << 4));
      if (DeltaCensusLogCount(n)) {
        XELOGI(
            "DeltaCensus msaa_depth_resolve samples={} sample_select={} "
            "dest={:08X} count={}",
            1u << uint32_t(resolve_info.depth_edram_info.msaa_samples),
            uint32_t(resolve_info.copy_dest_coordinate_info.copy_sample_select),
            resolve_info.copy_dest_base, n);
      }
    }
  }
  if (ScaleCoverageCensusEnabled()) {
    metal::ScaleCoverageCensus::Get().RecordResolve(
        resolve_info.copy_dest_extent_start,
        resolve_info.copy_dest_extent_length);
  }
  // Commit encoded draws BEFORE processing the resolve (default-on;
  // XE_METAL_NO_RESOLVE_COMMIT=1 restores the old whole-frame buffer for A/B).
  // Found via the resolve-owner probe: sessions WITHOUT a submission boundary
  // here page-faulted 60-84x/session (the recurring 'draws@N' +
  // 'rtcache:resolve-color-snapshot' fault) and every faulted command buffer
  // DISCARDED its encoded work — scene color lost -> the black flicker bursts.
  // With the boundary: 0 faults, no flicker, ~4 commits/frame at an unchanged
  // 28.4 fps (measured live). This is also the XeniOS submission shape:
  // command buffers split at hazard boundaries.
  // LARGE resolves only: a boundary at EVERY resolve measured 39 commits/frame
  // -> 23.1 fps (-19%), while the proven-0-fault probe configuration bounded
  // only the scene-sized resolve. 1MB splits the scene G-buffers/frontbuffer
  // (1.9-3.7MB) from the pyramid/quarter chain (4-256KB).
  // On discrete GPUs (!hasUnifiedMemory / discrete_mirror_), per-commit driver
  // and encode-stream drain overhead dominates at 1x/2x while the GPU finishes
  // frames well inside watchdog limits, so skip resolve-size splits by default
  // below 3x. At 3x (4K), 9x pixel work per frame can exceed the macOS AMD GPU
  // watchdog on heavy scene-transition frames (Crysis 2 3x on RX 6900 XT), so
  // keep resolve-size splits enabled at >=3x unless overridden.
  static const int s_no_resolve_commit_override = [] {
    const char* v = std::getenv("XE_METAL_NO_RESOLVE_COMMIT");
    if (!v || !v[0]) return -1;
    return (v[0] == '0' && !v[1]) ? 0 : 1;
  }();
  static const bool s_explicit_resolve_commit_knob =
      std::getenv("XE_METAL_RESOLVE_COMMIT_MIN_BYTES") != nullptr ||
      std::getenv("XE_METAL_RESOLVE_COMMIT_MIN_DRAWS") != nullptr;
  const bool skip_discrete_resolve_split =
      discrete_mirror_ && !s_explicit_resolve_commit_knob &&
      draw_resolution_scale_x_ < 3 && draw_resolution_scale_y_ < 3;
  const bool no_resolve_commit =
      s_no_resolve_commit_override >= 0
          ? (s_no_resolve_commit_override != 0)
          : skip_discrete_resolve_split;
  // A/B knobs (defaults = the behavior above): XE_METAL_RESOLVE_COMMIT_MIN_BYTES
  // moves the size threshold; XE_METAL_RESOLVE_COMMIT_MIN_DRAWS=N also commits
  // at any resolve once N draws are encoded (resolves already end the pass,
  // so this adds submissions without adding pass breaks; the GPU starts on
  // the frame sooner and the command processor waits less at the flip).
  static const uint32_t s_resolve_commit_min_bytes = [] {
    const char* v = std::getenv("XE_METAL_RESOLVE_COMMIT_MIN_BYTES");
    return v ? uint32_t(std::strtoul(v, nullptr, 10)) : 1024u * 1024u;
  }();
  static const uint32_t s_resolve_commit_min_draws = [] {
    const char* v = std::getenv("XE_METAL_RESOLVE_COMMIT_MIN_DRAWS");
    return v ? uint32_t(std::strtoul(v, nullptr, 10)) : 0u;
  }();
  if (!no_resolve_commit && draws_since_commit_ > 0 &&
      (resolve_info.copy_dest_extent_length >= s_resolve_commit_min_bytes ||
       (s_resolve_commit_min_draws &&
        draws_since_commit_ >= s_resolve_commit_min_draws))) {
    EndFrameEncoder(metal::SeamBoundaryReason::kResolveSizeSplit);
  }
  // CRITICAL: the resolve paths below all guard on frame_command_buffer_. If
  // the frame was committed (just above, or by a mid-frame hazard flush,
  // writeback wait, --serialize_draw_range), the buffer is NULL and every
  // resolve op would be SILENTLY SKIPPED — the consumer then samples a stale
  // or never-written snapshot (missing scene / transient black blips; found
  // by the draw-range bisect: one commit after the last scene draw dropped
  // the scene resolve and lost the whole frame). Recreate it up front.
  PrepareTransferCommandBuffer(uint32_t(metal::MetalTransferSite::kResolve));
  // RT-as-texture bridge. A color resolve is the boundary of a render pass: blit
  // what the pass drew into ITS color target (looked up by the resolve's EDRAM
  // base + format — the same key the draws bound it with) out into a
  // per-destination snapshot texture registered at the resolve's guest base, so
  // a later deferred / composite pass that fetches this base samples the real
  // rendered pixels (its guest RAM is never populated by our backend).
  if (!resolve_info.IsCopyingDepth() && resolve_info.copy_dest_extent_length) {
    IssueCopyColor(resolve_info);
  } else if (resolve_info.IsCopyingDepth() &&
             resolve_info.copy_dest_extent_length) {
    IssueCopyDepth(resolve_info);
  }
  IssueCopyClears(resolve_info);
  // Gamma-parity diagnostic (XE_METAL_GAMMA_PARITY=1): record each color
  static uint32_t s_copy_count = 0;
  if (s_copy_count++ < 256) {
    XELOGI(
        "MetalCommandProcessor::IssueCopy draw={} dest_base={:08X} "
        "extent=[{:08X}+{}] depth={} fmt={} w_div8={} h_div8={} "
        "src(base_tiles={} pitch_tiles={} msaa={} fmt={}) "
        "edram_off=({},{}) dest_pitch={} dest_swap={} sample_select={} "
        "dest_endian={} dest_number={} dest_exp_bias={} dest_coord=({},{})",
        trace_draw_index_, resolve_info.copy_dest_base,
        resolve_info.copy_dest_extent_start,
        resolve_info.copy_dest_extent_length, resolve_info.IsCopyingDepth(),
        uint32_t(resolve_info.copy_dest_info.copy_dest_format),
        resolve_info.coordinate_info.width_div_8, resolve_info.height_div_8,
        resolve_info.IsCopyingDepth() ? resolve_info.depth_edram_info.base_tiles
                                      : resolve_info.color_edram_info.base_tiles,
        resolve_info.IsCopyingDepth() ? resolve_info.depth_edram_info.pitch_tiles
                                      : resolve_info.color_edram_info.pitch_tiles,
        resolve_info.IsCopyingDepth()
            ? uint32_t(resolve_info.depth_edram_info.msaa_samples)
            : uint32_t(resolve_info.color_edram_info.msaa_samples),
        resolve_info.IsCopyingDepth() ? resolve_info.depth_edram_info.format
                                      : resolve_info.color_edram_info.format,
        resolve_info.coordinate_info.edram_offset_x_div_8 << 3,
        resolve_info.coordinate_info.edram_offset_y_div_8 << 3,
        resolve_info.copy_dest_coordinate_info.pitch_aligned_div_32 << 5,
        uint32_t(resolve_info.copy_dest_info.copy_dest_swap),
        uint32_t(resolve_info.copy_dest_coordinate_info.copy_sample_select),
        uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
        uint32_t(resolve_info.copy_dest_info.copy_dest_number),
        int32_t(resolve_info.copy_dest_info.copy_dest_exp_bias),
        resolve_info.copy_dest_coordinate_info.offset_x_div_8 << 3,
        resolve_info.copy_dest_coordinate_info.offset_y_div_8 << 3);
  }
  // Experiment (XE_METAL_SERIALIZE_RESOLVES): commit+wait after each resolve so
  // every snapshot blit fully completes before any later draw samples it. Far
  // cheaper than per-draw serialization (dozens of resolves/frame). If the tile
  // stipple clears under this, the defect is a resolve->sample inter-pass GPU
  // hazard (bindless-sampled snapshots not ordered after their resolve blit).
  static const bool s_serialize_resolves =
      std::getenv("XE_METAL_SERIALIZE_RESOLVES") != nullptr;
  if (s_serialize_resolves) {
    EndFrameEncoderAndWait(metal::SeamBoundaryReason::kDebugProbe);
  }
  return true;
}


}  // namespace metal
}  // namespace gpu
}  // namespace xe
