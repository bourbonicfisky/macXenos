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
// A resolve joining a parent snapshot as a vertical strip:
// FindContainingSnapshot gives the row of the strip's adjusted destination
// base, which draw_util aligns down to a 32-row tile row, leaving the rest of
// the start row in the destination offset. Adds that offset to strip_y; false
// (no join) for an x offset, which is not a vertical strip.
inline bool ApplyStripJoinDestOffset(const draw_util::ResolveInfo& resolve_info,
                              uint32_t& strip_y) {
  const auto& dest = resolve_info.copy_dest_coordinate_info;
  if (dest.offset_x_div_8) {
    return false;
  }
  strip_y += uint32_t(dest.offset_y_div_8) << 3;
  return true;
}

uint32_t ResolveSourceX(const draw_util::ResolveInfo& info) {
  return uint32_t(info.coordinate_info.edram_offset_x_div_8) << 3;
}
uint32_t ResolveSourceY(const draw_util::ResolveInfo& info) {
  return uint32_t(info.coordinate_info.edram_offset_y_div_8) << 3;
}
uint32_t ResolveSampleSelect(const draw_util::ResolveInfo& info) {
  return uint32_t(info.copy_dest_coordinate_info.copy_sample_select);
}

bool ResolveColorSnapshot(MetalRenderTargetCache& cache,
                          const void* command_buffer,
                          const draw_util::ResolveInfo& info, bool raw_copy,
                          void* snapshot, uint64_t pixel_format, uint32_t width,
                          uint32_t height, uint32_t x_offset, uint32_t y_offset,
                          float exp_bias_scale, uint32_t dest_int_bits) {
  const auto& edram = info.color_edram_info;
  return cache.ResolveCanonicalToSnapshot(
      command_buffer, /*is_depth=*/false, edram.base_tiles, edram.pitch_tiles,
      uint32_t(edram.msaa_samples), edram.format, edram.format_is_64bpp != 0,
      ResolveSourceX(info), ResolveSourceY(info), ResolveSampleSelect(info),
      info.copy_dest_info.copy_dest_swap != 0, raw_copy, snapshot, pixel_format,
      width, height, y_offset, exp_bias_scale, x_offset, dest_int_bits,
      /*depth_pass_direction=*/0, edram.fill_half_pixel_offset != 0);
}

bool ResolveDepthSnapshot(MetalRenderTargetCache& cache,
                          const void* command_buffer,
                          const draw_util::ResolveInfo& info, void* snapshot,
                          uint32_t width, uint32_t height, uint32_t x_offset,
                          uint32_t y_offset, uint32_t depth_pass_direction) {
  const auto& edram = info.depth_edram_info;
  return cache.ResolveCanonicalToSnapshot(
      command_buffer, /*is_depth=*/true, edram.base_tiles, edram.pitch_tiles,
      uint32_t(edram.msaa_samples), edram.format, /*is_64bpp=*/false,
      ResolveSourceX(info), ResolveSourceY(info), ResolveSampleSelect(info),
      /*dest_swap=*/false, /*raw_copy=*/false, snapshot, MTLPixelFormatR32Float,
      width, height, y_offset, 1.0f, x_offset, /*dest_int_bits=*/0,
      depth_pass_direction, edram.fill_half_pixel_offset != 0);
}

MetalRenderTargetCache::CanonicalScatterDest ScatterDestination(
    const draw_util::ResolveInfo& info, uint32_t width, uint32_t height,
    uint32_t extent_bytes) {
  const auto& dest = info.copy_dest_coordinate_info;
  // A zero aligned pitch means "derive it from the width", as for the CPU
  // scatter; passed on as zero, it would drop every outer-tile term.
  const uint32_t pitch = uint32_t(dest.pitch_aligned_div_32) << 5;
  const uint32_t aligned_height = uint32_t(dest.height_aligned_div_32) << 5;
  return {info.copy_dest_base,
          pitch ? pitch : ((width + 31u) & ~31u),
          uint32_t(dest.offset_x_div_8) << 3,
          uint32_t(dest.offset_y_div_8) << 3,
          extent_bytes,
          info.copy_dest_info.copy_dest_array != 0,
          aligned_height ? aligned_height : ((height + 31u) & ~31u),
          uint32_t(info.copy_dest_info.copy_dest_slice)};
}

}  // namespace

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
  uint32_t assembly_y = 0;
  uint32_t assembly_rows = 0;
};

struct MetalCommandProcessor::DepthResolveWritebackContext {
  uint32_t rw = 0;
  uint32_t rh = 0;
  uint32_t strip_x_offset = 0;
  uint32_t strip_y_offset = 0;
  bool is_float24 = false;
  bool resolved = false;
  bool lazy_wb_depth = false;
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
  const uint32_t assembly_y = ctx.assembly_y;
  const uint32_t assembly_rows = ctx.assembly_rows;
  const auto& dc_lazy = resolve_info.copy_dest_coordinate_info;
  // STAGE 3 (default ON): write back at EVERY size — the composite's temporal
  // history buffer (3.7MB) and the G-buffer dests all live in guest RAM;
  // fetches read RAM (color bridge retired). Viable since the copy_dest_swap
  // fix: the scatter now matches hardware channel order, and SF4's x-offset
  // column resolves REQUIRE exact-address placement (the bridge can't).
  const uint64_t wb_cap =
      UINT32_MAX;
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
        uint32_t(resolve_info.copy_dest_info.copy_dest_number);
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
            assembly_base, assembly_snap, assembly_pitch, assembly_rows,
            assembly_x, assembly_y, rw, rh, resolve_info.copy_dest_extent_start,
            resolve_info.copy_dest_extent_length, rec.dest_endian);
      }
      if (parent_snap) {
        texture_cache_->ExtendResolvedTargetCoverage(
            snap, strip_y_offset, rh, resolve_info.copy_dest_extent_start,
            resolve_info.copy_dest_extent_length, rec.dest_endian);
      }
    }
  } else if (writeback_source_available && uint64_t(rw) * rh * wb_bpp <= wb_cap &&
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
    // Array / slice destinations cannot take the canonical scatter; they take
    // the shared resolve shaders even with the general switch off. Decided
    // above, before the canonical pack.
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
    uint32_t scatter_extent_bytes =
        resolve_info.copy_dest_extent_start -
        resolve_info.copy_dest_base +
        resolve_info.copy_dest_extent_length;
    bool scatter_eligible = false;
    id<MTLBuffer> shared_scatter_buffer = nil;
    // Wave 4C: 3D/array/slice GPU resolve scatter. The shared route already
    // wrote the destination; the bespoke scatter must not also run for the same
    // resolve (nor for kConvertTo1111, which only has a shared compute shader).
    if (!shared_resolve_dispatched && !convert_to_1111 &&
        GpuResolveScatterEnabled() &&
        canonical_packed && shared_memory_ &&
        scatter_extent_bytes) {
      shared_scatter_buffer =
          (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
      auto dest_range = metal::GuestRange::FromBaseLength(
          resolve_info.copy_dest_base, scatter_extent_bytes);
      if (shared_scatter_buffer && dest_range &&
          uint64_t(resolve_info.copy_dest_base) + scatter_extent_bytes <=
              shared_scatter_buffer.length) {
        // WRITER ORDERING, the same precondition a memexport store must
        // satisfy: this scatter writes the shared buffer, so an older
        // overlapping producer whose drain lands afterwards would overwrite it
        // (unrecoverably when the buffer aliases RAM). Conservative: ANY
        // overlapping pending producer disqualifies the scatter rather than
        // trying to order against it here. Stage 2
        // (optimize-metal-gpu-resident-resolve-coherence): an unpublished
        // GPU-resident record under the destination no longer refuses the
        // scatter. Both writers land in the shared buffer in command order,
        // publication walks records in authority-sequence order (older first),
        // the validity bits keep RequestRange from uploading stale RAM over the
        // older bytes, and the straddler refresh already excludes pending
        // GPU-current spans. Staging resolves and memexports still refuse
        // (their bytes are not in the buffer in command order). A pending
        // memexport under the destination is buffer-resident in command order
        // too (the export wrote the shared buffer on the GPU; its RAM
        // convergence copies from the buffer), so it orders the same way.
        // Without this the JC2 lighting chain's resolve into the export region
        // took the host-staged path and every consumer of it awaited the frame
        // (one 6 ms boundary per frame).
        bool overlapping_pending = false;
        for (const metal::PendingProducer& p :
             SnapshotPendingProducers()) {
          if (!p.range.Overlaps(*dest_range)) {
            continue;
          }
          if (p.state == metal::TransitState::kGpuCurrentShared ||
              p.state == metal::TransitState::kPendingMemexport) {
            continue;
          }
          overlapping_pending = true;
          break;
        }
        scatter_eligible = !overlapping_pending;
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
    const MetalRenderTargetCache::CanonicalScatterDest scatter_dest =
        ScatterDestination(resolve_info, rw, rh, scatter_extent_bytes);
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
    if (forwarding) {
      forward = {forward_target.mtl_texture, forward_target.kind,
                 forward_target.endian, forward_target.width,
                 forward_target.height, forward_target.origin_y};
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
                  ResolveSourceX(resolve_info), ResolveSourceY(resolve_info),
                  ResolveSampleSelect(resolve_info),
                  resolve_info.copy_dest_info.copy_dest_swap != 0,
                  exp_bias_scale, dest_format, wb_bpp_log2,
                  uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
                  canonical_raw_copy, snap, dest_pixel_format,
                  strip_y_offset, (__bridge void*)shared_scatter_buffer,
                  rw, rh, scatter_dest,
                  uint32_t(resolve_info.copy_dest_info
                                     .copy_dest_number),
                  forwarding ? &forward : nullptr,
                  resolve_info.color_edram_info.fill_half_pixel_offset !=
                      0);
          if (writeback_encoded) {
            color_snap_deferred_outer = false;
          }
        }
        if (color_snap_deferred_outer) {
          ResolveColorSnapshot(*render_target_cache_, frame_command_buffer_,
              resolve_info, canonical_raw_copy, snap, dest_pixel_format, rw,
              rh, 0, strip_y_offset, exp_bias_scale, dest_int_bits);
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
                  ResolveSourceX(resolve_info), ResolveSourceY(resolve_info),
                  ResolveSampleSelect(resolve_info),
                  resolve_info.copy_dest_info.copy_dest_swap != 0,
                  exp_bias_scale, dest_format, wb_bpp_log2,
                  uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
                  canonical_raw_copy,
                  scatter_eligible ? (__bridge void*)shared_scatter_buffer
                                   : (__bridge void*)staging,
                  rw, rh,
                  scatter_eligible ? &scatter_dest : nullptr,
                  uint32_t(
                            resolve_info.copy_dest_info.copy_dest_number),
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
          // Draw resolution scaling: this tile is in its assembly and
          // in guest RAM.
          texture_cache_->RegisterScaledAssembly(
              assembly_base, assembly_snap, assembly_pitch, assembly_rows,
              assembly_x, assembly_y, rw, rh,
              resolve_info.copy_dest_extent_start,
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
    }
  }
  if (color_snap_deferred_outer && snap && canonical_prepared) {
    PrepareTransferCommandBuffer(
        uint32_t(metal::MetalTransferSite::kResolve));
    ResolveColorSnapshot(*render_target_cache_, frame_command_buffer_,
        resolve_info, canonical_raw_copy, snap, dest_pixel_format, rw, rh, 0,
        strip_y_offset, exp_bias_scale, dest_int_bits);
    color_snap_deferred_outer = false;
  }
}

void MetalCommandProcessor::IssueCopyColor(
    const draw_util::ResolveInfo& resolve_info) {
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
      // Honor the GUEST's copy_dest_format: the
      // Xenos resolve CONVERTS. The auto-exposure luminance pyramid resolves
      // k_8_8_8_8 EDRAM into k_32_FLOAT (fmt 36) textures the game (and the
      // next pyramid level) reads as f32 — registering a BGRA8-content snapshot
      // instead made consumers decode BGRA8 bytes as floats (denormals ≈ 0):
      // pyramid levels 2+ rendered genuinely black and the CPU exposure loop
      // read ~0 (the black flicker/darkness). R32Float attachments keep .r of
      // the sampled float4 — exactly the hardware's 8888→k_32_FLOAT rule.
      uint64_t dest_pixel_format = src_pixel_format;
      const bool scaled_snapshot_mode =
          canonical_resolve &&
          (draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1);
      switch (resolve_info.copy_dest_info.copy_dest_format) {
        case xenos::ColorFormat::k_2_10_10_10:
        case xenos::ColorFormat::k_2_10_10_10_AS_16_16_16_16:
          if (scaled_snapshot_mode &&
              resolve_info.copy_dest_info.copy_dest_number ==
                  xenos::SurfaceNumberFormat::kUnsignedRepeatingFraction) {
            dest_pixel_format = uint64_t(MTLPixelFormatRGB10A2Unorm);
          }
          break;
        case xenos::ColorFormat::k_8_8_8_8:
        case xenos::ColorFormat::k_8_8_8_8_A:
        case xenos::ColorFormat::k_8_8_8_8_AS_16_16_16_16:
          if (scaled_snapshot_mode &&
              resolve_info.copy_dest_info.copy_dest_number ==
                  xenos::SurfaceNumberFormat::kSignedRepeatingFraction) {
            dest_pixel_format = uint64_t(MTLPixelFormatRGBA8Snorm);
          } else {
            dest_pixel_format = MetalRenderTargetCache::kColorFormat;
          }
          break;
        case xenos::ColorFormat::k_8:
          if (scaled_snapshot_mode &&
              !resolve_info.copy_dest_info.copy_dest_swap &&
              resolve_info.copy_dest_info.copy_dest_number ==
                  xenos::SurfaceNumberFormat::kUnsignedRepeatingFraction) {
            dest_pixel_format = uint64_t(MTLPixelFormatR8Unorm);
          }
          break;
        case xenos::ColorFormat::k_16_16:
          if (scaled_snapshot_mode) {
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
          if (scaled_snapshot_mode) {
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
          if (scaled_snapshot_mode) {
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
      // Half-pass placement audit: the guest splits 720p into EDRAM-capacity
      // halves; each half's resolve must land at its own dest rows. Log the raw
      // placement inputs for big resolves. The strip's rows start at its
      // destination offset below the adjusted base: draw_util aligns
      // copy_dest_base down to a 32-row tile row and leaves the rest in
      // offset_y (Tiger Woods PGA Tour 06 tiles 720p 4x as 240-row strips; the
      // middle one lands at base row 224 with offset 16 and joined at 224, so
      // rows 464-479 stayed stale). An x offset is not a vertical strip: no
      // join.
      if (parent_snap &&
          !ApplyStripJoinDestOffset(resolve_info, strip_y_offset)) {
        parent_snap = nullptr;
        strip_y_offset = 0;
      }
      // Above 1x the parent must hold content right up to the strip. Snapshots
      // 1280 wide are padded to 720 rows, and F1 2011's 1280x720 scene starts
      // 384 rows after an unrelated 1280x360 copy: its first strip went into
      // that copy's padding, and the scene's own snapshot, which the fetches
      // read, kept 256 stale rows.
      if (parent_snap &&
          (draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1) &&
          strip_y_offset >
              texture_cache_->GetResolvedRowsWritten(
                  render_target_cache_->GetActiveSnapshotConsumerView(
                      parent_snap))) {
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
      // Colour snapshots are only read by presentation (the frontbuffer),
      // exact-cover fetches (guest RAM holds the same bytes) and bridges of
      // resolves that wrote no guest copy. With the canonical write-back on at
      // 1x, a resolve that does not overlap a recent frontbuffer and has no
      // snapshot yet skips creating one: its write-back is the only copy
      // anything needs, and fetches load it from guest memory. USF4 does 38
      // colour resolves a frame, 1 into the frontbuffer
      // (reduce-edram-pass-traffic Lever 3).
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
          (!snap && last_frontbuffer_bytes_ && canonical_resolve &&
           draw_resolution_scale_x_ == 1 &&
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
      const bool resolve_scaled =
          draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1;
      const bool shared_resolve_route =
          convert_to_1111 ||
          (!resolve_scaled &&
           (SharedResolveShadersEnabled() ||
            array_dest));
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
                ResolveSourceX(resolve_info), ResolveSourceY(resolve_info),
                rw, rh,
                ResolveSampleSelect(resolve_info),
                snap);
        canonical_prepared =
            direct_color ||
            render_target_cache_->PrepareCanonicalEdramForResolve(
                span_base, span_row_length, span_rows, span_pitch);
        if (LazyWritebackEnabled() && snap && canonical_prepared &&
            !shared_resolve_route && GpuResolveScatterEnabled() &&
            dest_int_bits == 0 &&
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
            !lazy_wb_color && snap &&
            (((__bridge id<MTLTexture>)snap).usage &
             MTLTextureUsageShaderWrite) &&
            canonical_prepared && !shared_resolve_route &&
            GpuResolveScatterEnabled() && dest_int_bits == 0 &&
            shared_memory_ && !resolve_info.copy_dest_info.copy_dest_array &&
            !resolve_info.copy_dest_info.copy_dest_slice;
        if (color_snap_deferred_outer) {
          resolved = true;
        } else if (snap && canonical_prepared) {
          if (direct_color && resolve_info.IsClearingColor() &&
              !parent_snap && strip_y_offset == 0u && !array_dest &&
              render_target_cache_->TrySwapDirectColorResolveSnapshot(
                  frame_command_buffer_, resolve_info.copy_dest_base,
                  resolve_info.color_edram_info.format, ResolveSourceX(resolve_info),
                  ResolveSourceY(resolve_info), ResolveSampleSelect(resolve_info),
                  resolve_info.copy_dest_info.copy_dest_swap != 0,
                  canonical_raw_copy, dest_pixel_format, rw, rh,
                  exp_bias_scale, dest_int_bits,
                  resolve_info.color_edram_info.fill_half_pixel_offset != 0,
                  &snap)) {
            resolved = true;
          } else {
            resolved = ResolveColorSnapshot(*render_target_cache_,
                frame_command_buffer_, resolve_info, canonical_raw_copy, snap,
                dest_pixel_format, rw, rh, 0, strip_y_offset, exp_bias_scale,
                dest_int_bits);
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
      // Draw resolution scaling: a tile of a destination wider than the
      // resolve (no offset, not a vertical strip) also renders into the
      // destination's assembly at its place, so a fetch of the whole
      // destination can be served at scale. The place is the one whose tiled
      // address is this base's delta from an assembly's first base. FIFA
      // Street 3 draws 1280x720 with 4x MSAA in two rows of two tiles
      // (640x384 and 640x336); with only the first row joined, its scene was
      // always the 1x copy. Only formats scaled cover serves.
      uint32_t assembly_base = 0, assembly_x = 0, assembly_y = 0,
               assembly_pitch = 0, assembly_rows = 0;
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
             (!is_packed_11_11_10 &&
              (dest_pixel_format == uint64_t(MTLPixelFormatRGBA16Unorm) ||
               dest_pixel_format == uint64_t(MTLPixelFormatRGBA16Snorm))))
                ? 3u
            : (dest_pixel_format == uint64_t(MTLPixelFormatRGBA8Unorm) ||
               dest_pixel_format == uint64_t(MTLPixelFormatR32Float) ||
               dest_pixel_format == uint64_t(MTLPixelFormatRG16Float) ||
               dest_pixel_format == uint64_t(MTLPixelFormatRGB10A2Unorm) ||
               (dest_pixel_format == uint64_t(MTLPixelFormatRG16Unorm) ||
                 dest_pixel_format == uint64_t(MTLPixelFormatRG16Snorm) ||
                 (is_packed_11_11_10 &&
                  (dest_pixel_format == uint64_t(MTLPixelFormatRGBA16Unorm) ||
                   dest_pixel_format ==
                       uint64_t(MTLPixelFormatRGBA16Snorm)))))
                ? 2u
                : 0u;
        // One with only padding beside it never completes, so a fetch narrower
        // than the resolve still reads the 1x copy. That suits the glow of
        // Gears of War 3 and Batman: Arkham Asylum (328 wide, pitch 352): their
        // blurs step by texels, and leave streaks in a scaled one.
        if (bpp_log2 && dest_pitch > rw && !dca.offset_x_div_8 &&
            !dca.offset_y_div_8) {
          assembly_base = resolve_info.copy_dest_base;
          for (const auto& assembly : scaled_assembly_layouts_) {
            if (assembly.second.pitch == dest_pitch &&
                resolve_info.copy_dest_base > assembly.first &&
                metal::FindScaledAssemblyPiece(
                    resolve_info.copy_dest_base - assembly.first, dest_pitch,
                    bpp_log2, assembly.second.first_rows, assembly.second.rows,
                    &assembly_x, &assembly_y)) {
              assembly_base = assembly.first;
              break;
            }
          }
          if (assembly_base != resolve_info.copy_dest_base) {
            // It may have been taken for a first tile before the rows were
            // known. The tiles beside it belong to this assembly too.
            scaled_assembly_layouts_.erase(resolve_info.copy_dest_base);
          }
          ScaledAssemblyLayout& layout =
              scaled_assembly_layouts_[assembly_base];
          if (!assembly_x && !assembly_y) {
            // The first tile. How many rows the destination has is known once
            // it was fetched, so later rows of tiles join from the next frame.
            layout = {dest_pitch, rh,
                      std::max(rh, texture_cache_->TakeScaledAssemblyFetchRows(
                                       assembly_base, dest_pitch))};
          }
          layout.rows = std::max(layout.rows, assembly_y + rh);
          assembly_rows = layout.rows;
          if (assembly_x + rw <= dest_pitch) {
            assembly_snap = render_target_cache_->EnsureAssemblySnapshot(
                assembly_base, dest_pitch, assembly_rows, dest_pixel_format);
          }
          if (assembly_snap) {
            assembly_pitch = dest_pitch;
            if (!ResolveColorSnapshot(*render_target_cache_,
                frame_command_buffer_, resolve_info, canonical_raw_copy,
                assembly_snap, dest_pixel_format, rw, rh, assembly_x, assembly_y,
                exp_bias_scale, dest_int_bits)) {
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
      } else if (resolved && snap) {
        // Joined a parent snapshot: the strip's pixels are in the parent and
        // in guest RAM. A standalone snapshot an earlier resolve registered at
        // the strip's own base is now stale, but the write-back below would
        // mark it as holding this resolve. Madden NFL 13 clears a 1024x1024
        // surface, reuses the memory for a 1024x2048 one and resolves a
        // 1024x512 layer of a uniform into its second half: above 1x the next
        // pass read the cleared surface, and the uniform came out black.
        texture_cache_->RetireResolvedTargetAtBase(resolve_info.copy_dest_base,
                                                   snap);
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
      wb_ctx.assembly_y = assembly_y;
      wb_ctx.assembly_rows = assembly_rows;
      IssueCopyColorWriteback(resolve_info, wb_ctx);
      if (resolved && !parent_snap && texture_cache_) {
        texture_cache_->RefreshExistingFittedSnapshot(
            resolve_info.copy_dest_base);
      } else if (resolved && snap && texture_cache_) {
        texture_cache_->NoteResolvedTargetPieceWritten(snap);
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
  } else if (resolved) {
    id<MTLDevice> wb_device = ((__bridge id<MTLTexture>)snap).device;
    id<MTLBuffer> staging =
        nil;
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
      uint32_t depth_extent_bytes = resolve_info.copy_dest_extent_start -
                                    resolve_info.copy_dest_base +
                                    resolve_info.copy_dest_extent_length;
      if (canonical_depth_writeback && GpuResolveScatterEnabled() &&
          shared_memory_ && depth_extent_bytes) {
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
        const MetalRenderTargetCache::CanonicalScatterDest depth_dest =
            ScatterDestination(resolve_info, rw, rh, depth_extent_bytes);
        if (!depth_dest.is_3d && shared_texture_cache_ &&
            !trace_writer_.is_open() &&
            shared_texture_cache_->FindResolveForward(
                depth_dest.dest_base, depth_dest.dest_pitch_aligned, 2u,
                depth_dest.dest_offset_x, depth_dest.dest_offset_y, rw,
                rh, depth_dest.dest_extent_bytes,
                &depth_forward_target)) {
          depth_forward = {depth_forward_target.mtl_texture, depth_forward_target.kind,
                           depth_forward_target.endian, depth_forward_target.width,
                           depth_forward_target.height, depth_forward_target.origin_y};
        }
        if (depth_snap_deferred) {
          writeback_encoded =
              render_target_cache_->ResolveCanonicalDepthFused(
                  frame_command_buffer_,
                  resolve_info.depth_edram_info.base_tiles,
                  resolve_info.depth_edram_info.pitch_tiles,
                  uint32_t(resolve_info.depth_edram_info.msaa_samples),
                  resolve_info.depth_edram_info.format,
                  ResolveSourceX(resolve_info), ResolveSourceY(resolve_info),
                  ResolveSampleSelect(resolve_info),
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
          ResolveDepthSnapshot(*render_target_cache_, frame_command_buffer_,
              resolve_info, snap, rw, rh, strip_x_offset, strip_y_offset,
              last_depth_pass_direction_);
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
                  ResolveSourceX(resolve_info), ResolveSourceY(resolve_info),
                  ResolveSampleSelect(resolve_info),
                  shared_memory_->GetBuffer(), rw, rh,
                  uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
                  &depth_dest,
                  depth_forward.texture ? &depth_forward : nullptr);
        }
        if (!writeback_encoded) {
          depth_scatter = false;
        }
      } else if (depth_snap_deferred) {
        ResolveDepthSnapshot(*render_target_cache_, frame_command_buffer_,
            resolve_info, snap, rw, rh, strip_x_offset, strip_y_offset,
            last_depth_pass_direction_);
        depth_snap_deferred = false;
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
              ResolveSourceX(resolve_info), ResolveSourceY(resolve_info),
              ResolveSampleSelect(resolve_info),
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
  if (depth_snap_deferred && snap) {
    PrepareTransferCommandBuffer(
        uint32_t(metal::MetalTransferSite::kResolve));
    ResolveDepthSnapshot(*render_target_cache_, frame_command_buffer_,
        resolve_info, snap, rw, rh, strip_x_offset, strip_y_offset,
        last_depth_pass_direction_);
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
    // A piece narrower than its buffer (2026-11-29, Call of Duty: Modern
    // Warfare 2, GitHub #28). The sun shadow map is one 1024x2048 depth
    // texture, two 1024x1024 cascades stacked, fetched from the first cascade's
    // base. The second cascade is resolved with a rectangle trimmed to what it
    // covers: 976, 984 or 1024 wide at x = 0, or 968 wide at x = 32 (base + one
    // 32x32 tile), and so on, with the guest destination pitch still 1024. Only
    // a full-width piece joined the parent. Once one had (typically the first
    // time the camera turns), the parent grew to 2048 rows and served the fetch
    // from then on, but every later narrower piece became a snapshot of its
    // own: the far cascade stayed frozen at that frame, its shadows oversized
    // and misplaced and sliding as the player moves. A piece whose guest rows
    // match the parent's (destination pitch == parent width, no sub-tile x
    // offset) joins at the 32x32-tile position its base encodes, when it fits.
    // The parent still grows only from a full-width strip; until one comes the
    // fetch is a composite of two snapshots and reads memory. The right column
    // of a column-split buffer (Viva Pinata's water depth, Red Dead
    // Redemption's shadow atlas) now joins here, at the x the column join gives
    // it.
    const auto& piece_dest = resolve_info.copy_dest_coordinate_info;
    const uint32_t piece_dest_pitch =
        uint32_t(piece_dest.pitch_aligned_div_32) << 5;
    const bool narrow_piece =
        rw < piece_dest_pitch &&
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
        if (s_narrow_join_logs++ < 8) {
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
    // Column-strip depth destination (2026-10-03, Viva Pinata title screen):
    // the guest resolves a 1280-pitch scene depth as two 640x720 columns, the
    // second at the tiled address of x = 640, and samples the FIRST column's
    // base as the whole 1280x720 buffer. Depth is always served from its
    // snapshot, so the parent object must hold both columns: allocate it at the
    // destination pitch and resolve each column at its x. The later column does
    // not register its own base (it would alias the parent without the x
    // offset). Quadrants (2026-11-11, NBA Street Homecourt): a 4x MSAA 1280x720
    // scene is four tiles, 640x384 twice and 640x336 twice, and its depth
    // resolves as four pieces of one 1280-pitch buffer the depth-of-field pass
    // fetches from the first piece's base. The lower pair is a strip too narrow
    // for the vertical join and a column that does not start at row 0, so each
    // became a snapshot of its own and the parent kept rows 0 to 383:
    // everything below row 384 was blurred as if far away. A column that starts
    // on the row where the parent's first column ended joins the parent there.
    if (!snap && render_target_cache_->sample_edram_raster_enabled() &&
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
          if (dest_pitch < 1280 ||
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
              // MLB 2K7's shadow map is 680 wide with a pitch of 704, and is
              // read back as color: not the first of two columns.
              raw_depth_w = x || metal::IsScaledAssemblyColumn(dest_pitch, rw)
                                ? dest_pitch
                                : rw;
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
              ResolveSourceX(resolve_info), ResolveSourceY(resolve_info),
              rw, rh,
              ResolveSampleSelect(resolve_info),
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
      const bool depth_span_has_stencil =
          render_target_cache_->SpanMayHaveNonZeroStencil(
              span_base, span_row_length, span_rows, span_pitch);
      if (LazyWritebackDepthEnabled() && !depth_span_has_stencil &&
          depth_prepared && strip_x_offset == 0 && GpuResolveScatterEnabled() &&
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
          !lazy_wb_depth && depth_prepared &&
          (((__bridge id<MTLTexture>)snap).usage &
           MTLTextureUsageShaderWrite) &&
          strip_x_offset == 0 &&
          GpuResolveScatterEnabled() && shared_memory_ &&
          !resolve_info.copy_dest_info.copy_dest_array &&
          !resolve_info.copy_dest_info.copy_dest_slice;
      if (depth_snap_deferred) {
        resolved = true;
      } else if (depth_prepared) {
        resolved = ResolveDepthSnapshot(*render_target_cache_,
            frame_command_buffer_, resolve_info, snap, rw, rh, strip_x_offset,
            strip_y_offset, last_depth_pass_direction_);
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
    wb_ctx.depth_snap_deferred = depth_snap_deferred;
    wb_ctx.lazy_d_extent_bytes = lazy_d_extent_bytes;
    wb_ctx.lazy_d_pitch_aligned = lazy_d_pitch_aligned;
    wb_ctx.lazy_d_ox = lazy_d_ox;
    wb_ctx.lazy_d_oy = lazy_d_oy;
    wb_ctx.snap = snap;
    IssueCopyDepthWriteback(resolve_info, wb_ctx);
    // A copy fitted to the fetch's size follows every piece, not only the
    // first. Far Cry 3 (2026-12-27) resolves its 1280x704 depth as columns of
    // 864 and 416 and fetches fewer rows than the snapshot has: the copy was
    // refreshed between the two, so everything right of x = 864 was lit with
    // the depth of two frames before.
    if (resolved && is_new_snapshot && texture_cache_) {
      texture_cache_->RefreshExistingFittedSnapshot(
          resolve_info.copy_dest_base);
    } else if (resolved && snap && texture_cache_) {
      texture_cache_->NoteResolvedTargetPieceWritten(snap);
    }
    // Draw resolution scaling: populate an exact-sized RGBA8Unorm companion
    // holding the raw packed D24S8/D24FS8 depth+stencil words before
    // EndDirectDepthResolve() so color-aliased k_8_8_8_8 restores read
    // full-resolution depth and stencil instead of 1x guest RAM. Only for depth
    // that has been read this way: most, such as shadow maps, never is.
    if ((draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1) &&
        resolved && raw_depth_base && raw_depth_w && raw_depth_h &&
        strip_y_offset == 0 && texture_cache_ &&
        texture_cache_->WasDepthTargetFetchedRaw(raw_depth_base) &&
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
                ResolveSourceX(resolve_info), ResolveSourceY(resolve_info),
                ResolveSampleSelect(resolve_info),
                raw_depth_snap, rw, rh, strip_y_offset, strip_x_offset,
                resolve_info.depth_edram_info.fill_half_pixel_offset != 0)) {
          texture_cache_->SetResolvedTargetRawDepthTexture(
              raw_depth_base, raw_depth_snap, raw_depth_w, raw_depth_h,
              piece_dest_pitch, strip_x_offset, rw, is_new_snapshot,
              uint32_t(resolve_info.copy_dest_info.copy_dest_endian));
        }
      }
    }
    render_target_cache_->EndDirectDepthResolve();
  }
}

void MetalCommandProcessor::IssueCopyClears(
    const draw_util::ResolveInfo& resolve_info) {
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
        ResolveSourceX(resolve_info);
    const uint32_t clear_source_y =
        ResolveSourceY(resolve_info);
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
  // Commit encoded draws BEFORE processing the resolve (default-on).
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
  // keep resolve-size splits enabled at >=3x.
  const bool no_resolve_commit =
      discrete_mirror_ && draw_resolution_scale_x_ < 3 && draw_resolution_scale_y_ < 3;
  constexpr uint32_t kResolveCommitMinBytes = 1024u * 1024u;
  if (!no_resolve_commit && draws_since_commit_ > 0 &&
      resolve_info.copy_dest_extent_length >= kResolveCommitMinBytes) {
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
  // Log the first copies of a session.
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
        ResolveSampleSelect(resolve_info),
        uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
        uint32_t(resolve_info.copy_dest_info.copy_dest_number),
        int32_t(resolve_info.copy_dest_info.copy_dest_exp_bias),
        resolve_info.copy_dest_coordinate_info.offset_x_div_8 << 3,
        resolve_info.copy_dest_coordinate_info.offset_y_div_8 << 3);
  }
  return true;
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe
