/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_RENDER_TARGET_CACHE_H_
#define XENIA_GPU_METAL_METAL_RENDER_TARGET_CACHE_H_

#include <algorithm>
#include <cstdint>
#include <functional>
#include <optional>
#include <unordered_map>
#include <vector>

#include "xenia/gpu/edram_layout.h"
#include "xenia/gpu/metal/metal_d2c_classifier.h"
#include "xenia/gpu/metal/metal_depth_semantics_flags.h"
#include "xenia/gpu/metal/metal_edram_authority.h"
#include "xenia/gpu/metal/metal_host_depth_reconcile.h"
#include "xenia/gpu/metal/metal_pass_attachment_use.h"
#include "xenia/gpu/metal/metal_pipeline_storage.h"
#include "xenia/gpu/render_target_cache.h"
#include "xenia/gpu/render_target_transfer_class.h"
#include "xenia/gpu/xenos.h"

namespace xe {
class Memory;
namespace gpu {
class TraceWriter;
namespace metal {

class MetalCommandProcessor;
class MetalEncodeStream;

// Metal implementation of the shared copy-based EDRAM ownership model. The
// base class owns the EDRAM 80x16-tile ownership ranges and computes the
// transfers each draw's render targets need; this subclass creates the
// MTLTextures and executes the transfers. Current scope (2026-08-01,
// implement-metal-depth-semantics closeout): canonical per-sample EDRAM +
// real 2x/4x MSAA default-on; host-depth ownership with two-source
// pointwise reconciliation PROMOTED default-on (XE_METAL_HOST_DEPTH=0 exact
// rollback); same-frame d2c classification via the key-identity classifier;
// transfer tail verified word-level with bounded residual reporting (64bpp
// classes unengaged/unclaimed, residual-report tripwire); resolve does
// snapshot registration AND guest-RAM writeback. 1x resolution scale;
// gamma uses separate linear RGBA16Unorm host storage when the exact rollout
// gate is enabled; the legacy collapsed RGBA8 path remains the rollback.
// Metal objects held as opaque void* (retained) so the header stays C++.
class MetalRenderTargetCache final : public RenderTargetCache {
 public:
  // MTLPixelFormatRGBA8Unorm — THE CANONICAL COLOR STORAGE. Storage bytes
  // equal guest EDRAM bytes for drawn 8888 content (shader .r = guest
  // byte0 = guest red), so every raw crossing (EDRAM dump, snapshot
  // restore, guest-RAM writeback) is a straight byte copy, and the
  // reinterpret passes (c2d/d2c/c2f/f2c, resolve clears) all use word =
  // r | g<<8 | b<<16 | a<<24. Present samples logically, so the BGRA8
  // drawable is unaffected. (Was BGRA8: drawn content then disagreed
  // with the raw crossings by an R<->B swap.)
  static const uint64_t kColorFormat;
  // MTLPixelFormatDepth32Float_Stencil8 — full depth + stencil planes.
  static const uint64_t kDepthFormat;

  // Whether the environment selects canonical per-sample EDRAM with real-MSAA
  // raster views (the default). Draw resolution scaling is implemented only on
  // that path, so a session without it renders at 1x.
  static bool CanonicalRasterConfigured();

  MetalRenderTargetCache(const RegisterFile& register_file,
                         const Memory& memory, TraceWriter* trace_writer,
                         MetalCommandProcessor& command_processor,
                         void* device, uint32_t draw_resolution_scale_x,
                         uint32_t draw_resolution_scale_y);
  ~MetalRenderTargetCache();

  bool Initialize();
  void Shutdown();

  // The canonical EDRAM pack/materialize/resolve kernels address a render
  // target's rows from its base within one addressing period.
  bool AreNextPeriodRenderTargetsSupported() const override { return false; }
  // The canonical EDRAM authority (marking, packs, ownership, fates) and the
  // pack/unpack addresser stop at the last EDRAM tile: an attachment whose
  // base-shifted rows wrap the ring would never publish its wrapped rows.
  bool AreWrappedWindowOffsetBasesSupported() const override { return false; }
  // Off: predicated tiles reuse one base, so the base with a tile's offset
  // lands before tile 0 and the attachment wraps the EDRAM ring, which the
  // canonical authority cannot publish (LEGO Star Wars II's three tiles all
  // showed the top tile). With the wrap guard above, XE_METAL_WINDOW_OFFSET_
  // IN_EDRAM=1 is safe but engages nothing: 0 of 398 corpus window-offset draws
  // reach the bases (xenia-mac-evidence/window-offset-20261026/).
  bool IsWindowOffsetInEdramSupported() const override;
  // On: host render targets are grown to the rows of the ranges they are used
  // with and raster views follow the range starts, so a range starting at the
  // scissor top is drawn where the guest drew it.
  bool AreScissorRangeStartsSupported() const override;
  // On: a single-sampled depth target stays bound with depth writes while an
  // 8_8_8_8 target at its base writes only the stencil byte (Dark's G-buffer
  // material mask); the depth bits are merged into the color owner before its
  // words are read (FlushAliasedDepthMerge).
  bool AreAliasedDepthWritesSupported() const override;
  // Writes the pending aliased depth target's bits (8:31) into its color
  // owner's words. Called before anything reads the color owner's words
  // (ownership transfers, resolves, EDRAM readback).
  void FlushAliasedDepthMerge();
  Path GetPath() const override {
    return Path::kHostRenderTargets;
  }

  // Failed-publication hook (command processor): lineage recorded before a
  // failed publication may describe content that never reached its
  // destination — nothing before this point may prove a d2c return.
  void InvalidateD2cLineage() { d2c_lineage_.InvalidateAll(); }

  bool Update(bool is_rasterization_done,
              reg::RB_DEPTHCONTROL normalized_depth_control,
              uint32_t normalized_color_mask, const Shader& vertex_shader,
              int32_t window_offset_tiles) override;

  // --- Metal accessors for the command processor (valid after Update) ---
  // id<MTLTexture> of the bound depth / color-0 target, or nullptr.
  void* current_depth_texture() const;
  void* current_color_texture(uint32_t index, uint64_t* pixel_format_out) const;
  // Raster-only working views. Under the staged 4.1 gate, multisampled keys
  // return their real 2x/4x companions while compatibility consumers keep
  // using current_*_texture() until resolves migrate in task 4.3.
  void* current_depth_raster_texture() const;
  void* current_color_raster_texture(uint32_t index,
                                     uint64_t* pixel_format_out) const;
  uint32_t current_raster_sample_count() const;
  // Makes the current draw's exact attachment tile spans coherent with the
  // canonical per-sample EDRAM before the render pass opens. Returns false if
  // a required scheduled conversion couldn't be encoded.
  bool PrepareCurrentRasterViews();
  // Materialize overwrite skip: the current draw provably writes every sample
  // of `slots` (bit 0 depth and stencil, 1 + i colour i) inside the guest
  // pixel rectangle [rect[0], rect[2]) x [rect[1], rect[3]). A slot whose
  // whole materialized span lies inside opens on a clear instead of the
  // materialize (the deferred clear load path). Set before
  // PrepareCurrentRasterViews, consumed by it.
  // filled_edges: bit 0 for the left and bit 1 for the top edge if the draw
  // leaves it to be filled (half_pixel_offset_fill_axes).
  // right: the draw only touches guest pixels to the left of this column.
  void SetDrawOverwrite(uint32_t slots, const float rect[4],
                        uint32_t filled_edges = 0,
                        uint32_t right = UINT32_MAX) {
    draw_right_ = right;
    draw_overwrite_slots_ = slots;
    draw_filled_edges_ = filled_edges;
    for (uint32_t i = 0; i < 4; ++i) {
      draw_overwrite_rect_[i] = rect[i];
    }
  }
  // Whether `right` of SetDrawOverwrite makes a difference.
  bool NeedsDrawRight() const { return canonical_authority_.has_split_tiles(); }
  // True when any slot has a pending clear load OR in-pass materialize that
  // requires opening a fresh render pass (BeginFrameEncoder must not reuse an
  // existing encoder).
  bool HasAnyPendingPassLoad() const;
  // True when slot 0 (depth+stencil) has a pending clear load or in-pass
  // materialize (BeginFrameEncoder binds both depth and stencil planes so it
  // runs in-pass instead of flushing).
  bool HasPendingDepthPassLoad() const;
  // The clear colour (RGBA, host attachment units) for colour attachment
  // `color_index`, or false when no clear load is pending for it. When
  // `is_overwrite_out` is non-null, receives true if the deferral came from a
  // provable full-overwrite draw (the pass may open with DontCare instead of
  // Clear).
  bool TakePendingClearLoad(uint32_t color_index, double clear_color[4],
                            bool* is_overwrite_out = nullptr,
                            bool* preserve_outside_out = nullptr);
  // The depth / stencil clear for the depth attachment (both planes must be
  // bound by the pass), or false when none is pending.
  bool TakePendingDepthClearLoad(double* clear_depth, uint32_t* clear_stencil,
                                 bool* is_overwrite_out = nullptr,
                                 bool* clear_stencil_zero_out = nullptr,
                                 bool* preserve_outside_out = nullptr);
  // Encodes the deferred materializes of every pending slot the pass does not
  // bind: colour slot i unless bit i of `bound_color_mask`, depth unless
  // `depth_bound` (both planes).
  bool FlushPendingClearLoads(const void* command_buffer,
                              uint32_t bound_color_mask, bool depth_bound);
  // Wave 2 in-pass fragment materialize / direct cross-MSAA transfer hooks
  // for BeginFrameEncoder:
  // 1) HasPendingInPassMaterializesToFlush: true if any pending in-pass
  //    materialize cannot run inside this pass (unbound, size mismatch, or
  //    source aliases a bound attachment) and must flush out-of-pass first.
  bool HasPendingInPassMaterializesToFlush(uint32_t bound_color_mask,
                                           bool depth_both_planes,
                                           uint32_t pass_width,
                                           uint32_t pass_height,
                                           const void* const bound_textures[5]) const;
  // 2) FlushPendingInPassMaterializesOutside: flushes any pending in-pass
  //    materialize that cannot run inside this pass.
  bool FlushPendingInPassMaterializesOutside(
      const void* command_buffer, uint32_t bound_color_mask,
      bool depth_both_planes, uint32_t pass_width, uint32_t pass_height,
      const void* const bound_textures[5]);
  // 3) PendingInPassMaterializeAllowsDontCare: true when slot (0=depth,
  //    1..4=color) has a pending in-pass materialize whose full_cover covers
  //    the entire attachment & pass extent so loadAction may be DontCare.
  bool PendingInPassMaterializeAllowsDontCare(uint32_t slot,
                                              uint32_t pass_width,
                                              uint32_t pass_height) const;
  // True when `rect` ([x0, y0, x1, y1] in guest pixels) completely covers
  // every live EDRAM tile currently owned by the accumulated attachment in
  // `slot` (0=depth, 1..4=color), so the attachment can open with
  // MTLLoadActionDontCare even when its backing texture is EDRAM-padded taller
  // than the active viewport.
  bool DrawRectCoversLiveAttachment(uint32_t slot, void* texture,
                                    const float rect[4]) const;
  // 4) EncodePendingInPassMaterializes: emits Draw 0 (direct host-to-host
  //    transfer or canonical fragment materialize) inside the newly opened
  //    render pass via `stream`. Returns true if any draw was emitted.
  bool EncodePendingInPassMaterializes(MetalEncodeStream& stream,
                                       uint32_t sample_count,
                                       const uint64_t color_pixel_formats[4],
                                       bool has_depth, bool has_stencil,
                                       uint32_t pass_width,
                                       uint32_t pass_height);
  // Whether FlushPendingClearLoads with these arguments would encode anything.
  bool HasPendingClearLoadsOutside(uint32_t bound_color_mask,
                                   bool depth_bound) const {
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      if (pending_clear_load_[i + 1u].valid &&
          !(bound_color_mask & (1u << i))) {
        return true;
      }
    }
    return pending_clear_load_[0].valid && !depth_bound;
  }
  // Pass census: does any tile of the resolve span [edram_base, rows x
  // row_length_used at pitch_tiles) belong to a render target in the
  // accumulated (currently bound) attachment set? Ownership-truth query, no
  // side effects.
  bool ResolveSpanTouchesCurrentAttachments(uint32_t edram_base,
                                            uint32_t row_length_used,
                                            uint32_t rows,
                                            uint32_t pitch_tiles) const;
  // Host depth a canonical depth->depth transfer leaves in the destination
  // view when the source view held `host_depth` (pack with the truncating
  // 24-bit encode, materialize decode, Stage B lane reconcile for float24).
  // The MSAA fast-clear fold pins a folded depth clear to this value so it
  // matches the transfer path it replaces.
  float CanonicalDepthTransferResult(
      float host_depth, xenos::DepthRenderTargetFormat format) const;
  // Packs every dirty attachment interval needed by canonical diagnostics.
  // The caller must submit/wait the returned command-buffer work before
  // reading canonical storage.
  bool PrepareCanonicalEdramForReadback();
  bool PrepareCanonicalEdramForResolve(uint32_t span_base,
                                       uint32_t row_length_used,
                                       uint32_t rows, uint32_t span_pitch);
  // Records successful raster writes after a draw has been emitted. Only the
  // exact spans and slots actually used by that draw become authoritative.
  // `host_y0`/`host_y1` bound the draw's host scissor rows (raster-view
  // pixels); the pack census marks the tile rows they cover dirty.
  void MarkCurrentRasterTargetsWritten(uint32_t color_write_mask,
                                       bool depth_or_stencil_written,
                                       uint32_t host_y0 = 0,
                                       uint32_t host_y1 = UINT32_MAX,
                                       uint32_t host_x0 = 0,
                                       bool half_pixel_offset_fill_draw = false,
                                       bool half_pixel_offset_clears_origin = false,
                                       bool half_tile_x_hpo_fill = false,
                                       bool stencil_written = true);
  // Conservative per-tile stencil state: true if any tile in the EDRAM resolve
  // span may hold non-zero stencil (only proven whole-tile depth clears with
  // clear_stencil == 0 clear this flag). Used to ensure lazy depth RAM
  // writeback (which scatters from the stencil-less R32F snapshot) never drops
  // stencil bits needed by games that read resolved D24S8/D24FS8 back from RAM
  // (e.g. Forza Horizon and Midnight Club: LA player-car motion blur masks).
  bool SpanMayHaveNonZeroStencil(uint32_t span_base, uint32_t row_length_used,
                                 uint32_t rows, uint32_t span_pitch) const;
  // Pack census: classifies the materialized tiles this draw touches first
  // (see PackCensus::fate_*). `color_read_mask` has a bit per color slot
  // (1 << rt) whose old content the draw can observe; `full_width` is false
  // when the scissor misses part of a row.
  void NoteMaterializeFirstUse(uint32_t color_write_mask,
                               uint32_t color_read_mask, bool depth_written,
                               bool depth_read, bool full_width, bool rect,
                               uint32_t host_y0, uint32_t host_y1);
  // The largest guest MSAA sample count (1, 2 or 4) among the accumulated
  // attachments; 1 when none.
  uint32_t current_msaa_samples() const;
  // Pack census (XE_METAL_PASS_CENSUS=1): canonical pack/materialize
  // operations by requester, with the share of packed tiles no draw dirtied
  // since the attachment's previous pack. One line; `reset` clears the window.
  std::string FormatPackCensus(bool reset);
  // A stable identity for "did the attachment set change" pass management.
  uint64_t current_attachment_key() const;
  // Human-readable composition behind current_attachment_key(). That key is a
  // one-way rolling hash, so an rt= hash recurring in GPU fault reports cannot
  // otherwise be resolved back to concrete render targets. Lives here because
  // the accumulated-target accessor is protected on the base cache.
  std::string DescribeCurrentAttachments() const;

  // The most recent BGRA8-format color target drawn into (pre-resolve present
  // fallback for splash/menus).
  void* presentable_color_target() const { return presentable_color_target_; }
  // When MSAA draw passes store without the multisample resolve, the
  // presentable target's 1-sample copy is stale; resolve it from its MSAA
  // attachment into `command_buffer` (id<MTLCommandBuffer>) before the
  // presentable fallback reads it. No-op for a 1-sample target.
  void ResolvePresentableMsaaCopy(void* command_buffer);
  uint32_t width() const { return 1280; }
  uint32_t height() const { return 720; }

  // --- Resolve source (ownership truth) ---
  // Returns the id<MTLTexture> of the render target owning the resolve source
  // tiles (base class GetResolveCopyRectanglesToDump), or nullptr. is_depth
  // selects the plane; pixel_format_out receives the texture's MTLPixelFormat.
  void* GetResolveSourceTexture(uint32_t edram_base, uint32_t row_length_used,
                                uint32_t rows, uint32_t pitch_tiles,
                                bool is_depth, uint64_t* pixel_format_out);

  // Depth resolve into the R32Float snapshot at rows
  // [dest_y_offset, dest_y_offset+height): iterates the base class's
  // per-owner dump rectangles (a span can be owned PIECEWISE by several RTs)
  // and converts each region from its owner — depth RTs read directly, color
  // RTs (raw EDRAM bits, e.g. the restored trace snapshot) decode the guest
  // 24-bit depth (unorm24 / 20e4 float24). Returns true if anything resolved.
  bool ResolveDepthToSnapshot(const void* command_buffer, uint32_t span_base,
                              uint32_t row_length_used, uint32_t rows,
                              uint32_t span_pitch, uint32_t span_msaa_samples,
                              bool is_float24, void* dest_snapshot,
                              uint32_t width, uint32_t height,
                              uint32_t dest_y_offset);

  // Color resolve into the snapshot: per-owner, per-tile blits with FULL tile
  // remapping between the owner's layout (its own pitch — e.g. a 4x-MSAA key
  // is twice as wide) and the resolve span's linear layout. The naive
  // whole-rect blit assumed owner pixel (x,y) == resolve pixel (x,y), which
  // scrambles any owner whose pitch differs from the resolve's.
  bool ResolveColorToSnapshot(const void* command_buffer, uint32_t span_base,
                              uint32_t row_length_used, uint32_t rows,
                              uint32_t span_pitch, uint32_t span_msaa_samples,
                              void* dest_snapshot, uint64_t dest_pixel_format,
                              uint32_t width, uint32_t height,
                              uint32_t dest_y_offset, float exp_bias_scale,
                              uint32_t dest_int_bits = 0);
  bool ResolveCanonicalToSnapshot(
      const void* command_buffer, bool is_depth, uint32_t base_tiles,
      uint32_t pitch_tiles, uint32_t msaa_samples, uint32_t format,
      bool is_64bpp, uint32_t source_x, uint32_t source_y,
      uint32_t sample_select, bool dest_swap, bool raw_copy,
      void* dest_snapshot,
      uint64_t dest_pixel_format, uint32_t width, uint32_t height,
      uint32_t dest_y_offset, float exp_bias_scale,
      uint32_t dest_x_offset = 0, uint32_t dest_int_bits = 0,
      uint32_t depth_pass_direction = 0, bool fill_half_pixel_offset = false);
  // Draw resolution scaling: resolve raw packed D24S8/D24FS8 depth+stencil
  // words into an RGBA8Unorm snapshot texture at host draw-resolution scale,
  // reading either the active direct depth+stencil attachment or canonical
  // EDRAM. Used when a title restores depth+stencil by sampling the resolved
  // depth buffer as k_8_8_8_8 color (Far Cry 3, GTA IV).
  bool ResolveCanonicalDepthRawRgba8ToSnapshot(
      const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
      uint32_t msaa_samples, uint32_t format, uint32_t source_x,
      uint32_t source_y, uint32_t sample_select, void* dest_snapshot,
      uint32_t width, uint32_t height, uint32_t dest_y_offset,
      uint32_t dest_x_offset = 0, bool fill_half_pixel_offset = false);
  // Zero-copy RT-to-snapshot texture swap for full-surface 1:1 direct color
  // resolves that immediately clear the source RT (resolve_info.IsClearingColor).
  // Swaps backing MTLTexture views in O(1) with zero GPU work or copy bandwidth.
  // Updates *snap_in_out to the new snapshot texture on success.
  bool TrySwapDirectColorResolveSnapshot(
      const void* command_buffer, uint32_t dest_base, uint32_t format,
      uint32_t source_x, uint32_t source_y, uint32_t sample_select,
      bool dest_swap, bool raw_copy, uint64_t dest_pixel_format, uint32_t width,
      uint32_t height, float exp_bias_scale, uint32_t dest_int_bits,
      bool fill_half_pixel_offset, void** snap_in_out);
  struct CanonicalScatterDest;
  // Direct colour resolve (reduce-edram-pass-traffic Lever 4, default on;
  // XE_METAL_DIRECT_COLOR_RESOLVE=0 rolls back): between Begin
  // returning true and End, the colour ResolveCanonicalToSnapshot and
  // ResolveCanonicalColorToBuffer read the open 32bpp colour attachment
  // instead of canonical EDRAM, and the caller skips
  // PrepareCanonicalEdramForResolve. Begin succeeds only when that attachment
  // (same base, pitch, format and MSAA as the resolve; not a raw-view format)
  // holds the newest value of every tile of the span and contains every host
  // pixel the resolve's samples read (at the draw resolution scale too); the
  // tracker is left untouched.
  bool BeginDirectColorResolve(uint32_t base_tiles, uint32_t pitch_tiles,
                               uint32_t msaa_samples, uint32_t format,
                               bool is_64bpp, uint32_t span_base,
                               uint32_t span_row_length, uint32_t span_rows,
                               uint32_t span_pitch, uint32_t source_x,
                               uint32_t source_y, uint32_t width,
                               uint32_t height, uint32_t sample_select,
                               const void* snapshot);
  void EndDirectColorResolve();
  // Memory-pressure trim: shrinks cold resolve snapshot spares down to 25% of
  // budget on warning or 0 on critical, returning bytes queued for release.
  uint64_t TrimColdSnapshotSparesForMemoryPressure(bool critical);
  // Direct depth resolve: between Begin returning true and End, depth resolves
  // read the authoritative Depth32Float_Stencil8 attachment directly instead of
  // packing depth+stencil into canonical EDRAM first.
  bool BeginDirectDepthResolve(uint32_t base_tiles, uint32_t pitch_tiles,
                               uint32_t msaa_samples, uint32_t format,
                               uint32_t span_base, uint32_t span_row_length,
                               uint32_t span_rows, uint32_t span_pitch,
                               uint32_t source_x, uint32_t source_y,
                               uint32_t width, uint32_t height,
                               uint32_t sample_select, const void* snapshot);
  void EndDirectDepthResolve();
  // Resolve forwarding: a texture of the shared texture cache that a scatter
  // resolve also writes (xe_resolve_forward_store), with the load's
  // conversion (kind 1 RGBA8Unorm, 2 RGBA16Float, 3 R32Float) and the
  // texture's fetch endianness. `encoded` is set when the dispatch wrote it.
  struct ResolveForward {
    void* texture = nullptr;  // id<MTLTexture>
    uint32_t kind = 0;
    uint32_t endian = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t origin_y = 0;  // texture row of the destination's row 0
    bool encoded = false;
  };
  bool ResolveCanonicalDepthToBuffer(
      const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
      uint32_t msaa_samples, uint32_t format, uint32_t source_x,
      uint32_t source_y, uint32_t sample_select, void* destination_buffer,
      uint32_t width, uint32_t height, uint32_t dest_endian = 0,
      const CanonicalScatterDest* scatter = nullptr,
      ResolveForward* forward = nullptr);
  // Stage B (implement-metal-gpu-visible-resolve-authority): when supplied,
  // the packed resolve dispatch writes GUEST-TILED into `destination_buffer`
  // (which must then be the shared-memory buffer, whose offset is the guest
  // physical address) instead of linearly into a staging buffer, removing both
  // the staging allocation and the CPU tiled scatter. 2D destinations only.
  // Omitting it is byte-identical to the pre-Stage-B dispatch.
  // Canonical per-sample EDRAM buffer (id<MTLBuffer>), for dispatchers that
  // bind it as the resolve SOURCE. Non-owning; may be null before the
  // canonical path initializes.
  void* canonical_edram_buffer() const { return canonical_edram_; }

  struct CanonicalScatterDest {
    uint32_t dest_base;
    uint32_t dest_pitch_aligned;
    uint32_t dest_offset_x;
    uint32_t dest_offset_y;
    uint32_t dest_extent_bytes;
    bool is_3d = false;
    uint32_t height_aligned = 0;
    uint32_t slice = 0;
  };
  bool ResolveCanonicalColorToBuffer(
      const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
      uint32_t msaa_samples, uint32_t format, bool is_64bpp,
      uint32_t source_x, uint32_t source_y, uint32_t sample_select,
      bool dest_swap, float exp_bias_scale, uint32_t dest_format,
      uint32_t dest_bpp_log2, uint32_t dest_endian, bool raw_copy,
      void* destination_buffer, uint32_t width, uint32_t height,
      const CanonicalScatterDest* scatter = nullptr,
      // RB_COPY_DEST_INFO copy_dest_number: fixed-point destinations pack
      // as unsigned/signed fraction or integer accordingly.
      uint32_t dest_number = 0, ResolveForward* forward = nullptr);
  // Fused resolve: writes both the scaled snapshot texture and the 1x
  // guest-tiled shared memory destination (plus optional resolve-forward
  // texture) in a single compute dispatch.
  bool ResolveCanonicalColorFused(
      const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
      uint32_t msaa_samples, uint32_t format, bool is_64bpp,
      uint32_t source_x, uint32_t source_y, uint32_t sample_select,
      bool dest_swap, float exp_bias_scale, uint32_t dest_format,
      uint32_t dest_bpp_log2, uint32_t dest_endian, bool raw_copy,
      void* dest_snapshot, uint64_t dest_pixel_format, uint32_t dest_y_offset,
      void* destination_buffer, uint32_t width, uint32_t height,
      const CanonicalScatterDest& scatter, uint32_t dest_number = 0,
      ResolveForward* forward = nullptr, bool fill_half_pixel_offset = false);
  bool ResolveCanonicalDxt3a1111(
      const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
      uint32_t msaa_samples, uint32_t source_x, uint32_t source_y,
      uint32_t sample_select, uint32_t width, uint32_t height,
      void* destination_buffer, uint32_t dest_base, uint32_t dest_pitch_blocks,
      uint32_t dest_offset_bx, uint32_t dest_offset_by,
      uint32_t dest_extent_bytes, uint32_t dest_endian, uint32_t copy_func,
      uint32_t copy_ref, uint32_t copy_mask);
  bool ResolveCanonicalDepthFused(
      const void* command_buffer, uint32_t base_tiles, uint32_t pitch_tiles,
      uint32_t msaa_samples, uint32_t format, uint32_t source_x,
      uint32_t source_y, uint32_t sample_select, void* dest_snapshot,
      uint32_t dest_y_offset, uint32_t depth_pass_direction,
      void* destination_buffer, uint32_t width, uint32_t height,
      uint32_t dest_endian, const CanonicalScatterDest& scatter,
      ResolveForward* forward = nullptr, bool fill_half_pixel_offset = false);
  struct SnapshotScatterParams {
    uint32_t width;
    uint32_t height;
    uint32_t strip_y_offset;
    uint32_t dest_base;
    uint32_t dest_pitch_aligned;
    uint32_t dest_offset_x;
    uint32_t dest_offset_y;
    uint32_t dest_extent_bytes;
    uint32_t dest_format;
    uint32_t dest_bpp_log2;
    uint32_t dest_endian;
    uint32_t dest_number;
    uint32_t depth_is_float24;
    uint32_t pad0;
  };
  bool EncodeSnapshotScatterToRam(const void* command_buffer, void* snapshot,
                                  void* destination_buffer, bool is_depth,
                                  const SnapshotScatterParams& params);
  void SetSnapshotRetireCallback(std::function<void(void*)> cb) {
    snapshot_retire_callback_ = std::move(cb);
  }
  bool PerformCanonicalResolveClear(
      const void* command_buffer, uint32_t span_base,
      uint32_t row_length_used, uint32_t rows, uint32_t span_pitch,
      uint32_t base_tiles, uint32_t surface_pitch_tiles,
      uint32_t msaa_samples, bool is_depth, bool is_64bpp,
      uint32_t source_x, uint32_t source_y, uint32_t width, uint32_t height,
      uint32_t clear_lo, uint32_t clear_hi);

  // Colour resolve clear drawn straight into the attachment that holds the
  // newest value of every span tile, which stays the authority: no pack, no
  // canonical clear, no materialize before the next draw. Returns false (the
  // caller falls back to PerformCanonicalResolveClear) when no single
  // non-raw-view attachment with the surface's exact key holds every tile,
  // the span wraps, or the rectangle leaves the texture.
  bool PerformAttachmentColorResolveClear(
      const void* command_buffer, uint32_t span_base,
      uint32_t row_length_used, uint32_t rows, uint32_t span_pitch,
      uint32_t base_tiles, uint32_t surface_pitch_tiles,
      uint32_t msaa_samples, bool is_64bpp, uint32_t source_x,
      uint32_t source_y, uint32_t width, uint32_t height, uint32_t clear_lo,
      uint32_t clear_hi);
  // Depth resolve clear drawn straight into the depth attachment that holds the
  // newest value of every span tile (e.g. USF4 partial-width 544x720 / 192x720
  // clears). Avoids per-row canonical packs, canonical clear, and subsequent
  // depth materialize.
  bool PerformAttachmentDepthResolveClear(
      const void* command_buffer, uint32_t span_base,
      uint32_t row_length_used, uint32_t rows, uint32_t span_pitch,
      uint32_t base_tiles, uint32_t surface_pitch_tiles,
      uint32_t msaa_samples, uint32_t depth_format, uint32_t source_x,
      uint32_t source_y, uint32_t width, uint32_t height, uint32_t clear_val);

  // Resolve CLEAR: writes the guest clear value into every render target
  // owning the span's tiles (fullscreen draw, in-shader tile-range discard).
  // Guests set render-target base values this way — e.g. JC2's quarter-res
  // scene multiplies by DESTINATION (blend dst-color), so an unset base value
  // of 0 blackens the whole chain. clear_value is the raw EDRAM word
  // (color: 8888 bits; depth: (depth24 << 8)).
  void PerformResolveClear(const void* command_buffer, uint32_t span_base,
                           uint32_t row_length_used, uint32_t rows,
                           uint32_t span_pitch, bool is_depth,
                           uint32_t clear_value);

  // --- RT-as-texture snapshot bridge (kept from bring-up; stage 3 replaces
  // it with direct guest-memory resolves) ---
  void* EnsureResolveSnapshot(
      uint32_t dest_base, uint32_t width, uint32_t height,
      uint64_t pixel_format, bool full_overwrite = false,
      uint32_t observed_max_fetch_height = 0,
      const std::function<bool(uint32_t)>& strip_base_was_fetched = nullptr,
      uint32_t guest_bytes_per_texel = 0);
  // Draw resolution scaling: the snapshot assembling the columns of a
  // destination wider than its resolves (SF4 resolves a 1280-pitch scene as
  // 544-wide columns at adjusted bases), keyed apart from the per-resolve
  // snapshots. `base` is the destination's x = 0 base; width is its pitch.
  void* EnsureAssemblySnapshot(uint32_t base, uint32_t width, uint32_t height,
                               uint64_t pixel_format);
  // Draw resolution scaling: exact-sized RGBA8Unorm companion snapshot holding
  // raw packed D24S8/D24FS8 words of a depth resolve, isolated from color and
  // R32Float depth snapshots by kRawDepthSnapshotKeyFlag.
  void* EnsureRawDepthSnapshot(uint32_t base, uint32_t width, uint32_t height);
  void* GetResolveSnapshot(uint32_t dest_base) const;
  // Returns the consumer-facing texture view for a snapshot backing texture
  // (its hardware BGRA swizzle view when populated via a dest_swap DMA blit or
  // zero-copy swap; otherwise `backing_snapshot` itself).
  void* GetActiveSnapshotConsumerView(void* backing_snapshot) const;
  // The snapshot of `pixel_format` that holds `dest_base` a whole number of
  // rows below its own base: the parent a later vertical strip joins. A
  // buffer's address says nothing about what it holds: Grand Theft Auto V
  // cycles three 1280x720 buffers that each take the scene depth (as 384 +
  // 336 row tiles) in one frame and the final colour in another, so a colour
  // snapshot and a depth snapshot share a base. It also resolves sub-rectangles
  // (e.g. the 352x344 cell phone rect at 05CDF000) inside a 1280x720 G-buffer
  // range whose offset to strip 1 (05CEA000) is an exact multiple of the
  // smaller snapshot's row pitch (32 rows). Filtering by format, `strip_width`
  // and `strip_height` fit inside the loop prevents a mismatched snapshot in
  // unordered-map order from hiding the real parent.
  void* FindContainingSnapshot(uint32_t dest_base, uint64_t pixel_format,
                               uint32_t* y_offset_out,
                               uint32_t strip_width = 0,
                               uint32_t strip_height = 0) const;
  // A resolve that FindContainingSnapshot did not place, whose destination
  // starts a whole number of rows into a snapshot of the same width and
  // format (at its end, or inside its padding) and runs past its bottom, is
  // the next vertical strip of one buffer (Ridge Racer Unbounded renders
  // 1152x720 as 1152x384 + 1152x336 predicated tiles, the second at base +
  // 384 rows; Burnout Paradise stacks three 1280x640 shadow cascades).
  // Remembers the combined height so the parent's next resolve allocates it
  // and later strips land inside; EnsureResolveSnapshot only assumes the full
  // 720 rows for 1280-wide scenes.
  void NoteSnapshotStripContinuation(
      uint32_t dest_base, uint32_t width, uint32_t height,
      uint64_t pixel_format, bool dest_fetched_directly = false,
      const std::function<uint32_t(uint32_t)>& parent_max_fetch_height =
          nullptr);
  // The R32F (depth) snapshot, `pitch` texels wide, that holds a
  // width x height piece whose base is a 32x32 tile of that 32bpp surface:
  // returns it and the tile's texel position, or nullptr.
  void* FindContainingDepthTileSnapshot(uint32_t dest_base, uint32_t pitch,
                                        uint32_t width, uint32_t height,
                                        uint32_t* x_out, uint32_t* y_out,
                                        uint32_t* parent_base_out = nullptr) const;

  // Frees textures retired mid-frame (a snapshot that had to grow). They cannot
  // be released at retire time because draws already encoded into the open frame
  // command buffer still reference them via bindless gpuAddresses — freeing
  // early GPU-page-faults when those draws execute. The command processor calls
  // this only after the frame command buffer has completed (commit + wait).
  void DrainDeferredReleases(uint64_t completed_submission);
  // Consulted before a deferred texture is freed: returns true when a texture
  // cache bridge still named it (and was retired just now). The texture is
  // then held until the CURRENT encoding submission completes, since draws
  // encoded after the replacement may have sampled it through that bridge.
  // Optional Private-texture allocator for resolve snapshots (texture heaps
  // on discrete AMD GPUs): returns a retained id<MTLTexture> or nullptr.
  // Snapshot releases already wait for their submission (deferred list).
  void SetSnapshotTextureAllocator(std::function<void*(void*)> allocator) {
    snapshot_texture_allocator_ = std::move(allocator);
  }
  void SetDeferredReleaseGuard(std::function<bool(void*)> guard) {
    deferred_release_guard_ = std::move(guard);
  }

  // Cache-clear release (implement-metal-cache-clearing step 5).
  //
  // Overridden because this cache keeps derived state keyed by render-target
  // IDENTITY, and the shared clear destroys every render target that does not
  // currently own EDRAM data. A recycled address would then false-hit that
  // state -- for the c2d/d2c ping-pong record that means silently changing the
  // bit-transport decision, i.e. a rendering change caused by a cache clear.
  // Vulkan's subclass destroys framebuffers and render passes before
  // delegating for exactly this reason.
  //
  // RETAINED, deliberately: canonical EDRAM and its pipelines (the promoted
  // EDRAM authority, not derived content), every render target still owning
  // EDRAM data (the shared clear's own rule), and the resolve snapshots (see
  // MetalTextureCache::ClearCache for why a non-RAM-backed snapshot is the
  // only copy of its content).
  bool IsHostMsaaDemoted(xenos::MsaaSamples samples) const;
  bool IsEdramDepthCurrently1xOwner(
      uint32_t depth_base, uint32_t pitch_1x,
      xenos::DepthRenderTargetFormat depth_format) const;
  bool IsEdramDepthCurrently2xOwner(
      uint32_t depth_base, uint32_t pitch_2x,
      xenos::DepthRenderTargetFormat depth_format) const;
  // Returns the MsaaSamples (0=1x, 1=2x, 2=4x) of the live EDRAM canonical
  // owner at `base_tiles` if it matches `(base_tiles, is_depth)` and its
  // 1x-equivalent pitch equals `pitch_1x`; returns -1 if the tile is currently
  // unowned (kNone), or -2 if owned by a different surface/pitch/kind.
  int32_t GetEdramTileMsaaOwner(uint32_t base_tiles, bool is_depth,
                                uint32_t pitch_1x) const;

  // Hardware Variable Rate Shading (MTLRasterizationRateMap, Apple7+ / M4):
  // XE_METAL_VRS=offscreen|foveated-wide|foveated|1.5x|half (default off).
  // Selects/binds pass.rasterizationRateMap on eligible single-sample >=2x
  // passes and expands any VRS-encoded attachments that a non-VRS pass loads.
  void PrepareRenderPassVrs(const void* command_buffer, void* pass_descriptor,
                            uint32_t bound_color_mask, bool has_depth,
                            uint32_t pass_min_width, uint32_t pass_min_height,
                            uint32_t raster_sample_count, bool scratch_only,
                            bool has_inpass_mat,
                            void (*before_encode)(void*) = nullptr,
                            void* before_encode_ctx = nullptr,
                            uint32_t active_overwrite_color_mask = 0u);
  // Expands a VRS-encoded render target back to linear screen-space pixels in
  // place (no-op if target is already linear).
  bool ExpandVrsRenderTarget(const void* command_buffer,
                             RenderTarget* render_target);

  void ClearCache() override;

  // Cache-clear step: release the COLOR resolve snapshots that the bridges
  // MetalTextureCache::ReleaseDerivedResolveBridges just classified as derived
  // (RAM-backed, non-depth) actually named, and only those.
  //
  // Each entry is (destination base, the texture that bridge pointed at). The
  // texture is VERIFIED against the snapshot currently at that base before
  // anything is released: EnsureResolveSnapshot replaces the texture at a key
  // when a later resolve needs a larger one, so a bridge can name an older
  // object than the snapshot now living there. Releasing on base alone would
  // then destroy a newer snapshot that the present path or another consumer
  // still uses. A mismatch is skipped, not released.
  //
  // Reports the bases whose texture MATCHED and was released through
  // `released_bases_out`. A caller owning per-base state must key it off that
  // list, never off the requested list: a mismatch means a NEWER generation
  // currently lives at that base, and its tip texture, RAM layout, snapshot
  // generation, and held writeback content all belong to that newer generation
  // and must survive intact.
  //
  // The classification lives with the bridge because the writeback state does;
  // this side only releases what that decision names. Snapshots at other bases
  // -- including every depth/R32F snapshot and any snapshot no bridge refers
  // to -- are retained.
  uint32_t ReleaseResolveSnapshotsForBases(
      const std::vector<std::pair<uint32_t, void*>>& bases,
      std::vector<uint32_t>* released_bases_out);
  uint32_t resolve_snapshot_count() const {
    return uint32_t(resolve_snapshots_.size());
  }

  // Replay-boundary retirement (fix-metal-trace-replay-state-reset, carrier
  // C1): immediate release of EVERY resolve snapshot texture -- color AND
  // depth/R32F, bridge-served or not -- and erasure of the map. No live
  // retention rules: at the replay restore boundary the trace is about to
  // re-deliver authoritative RAM + EDRAM, so cross-loop snapshot texels are
  // exactly the state that must die. The next loop's resolves re-create and
  // creation-clear, reproducing loop-0 (fresh-playback) semantics. Immediate
  // release is legal ONLY at the quiesced boundary the caller asserts
  // (MetalCommandProcessor::ResetDerivedReplayState). Returns the number of
  // textures released.
  uint32_t ReleaseAllResolveSnapshots();

  // Replay-boundary pool retirement (carrier C5) -- deliberately STRONGER
  // than ClearCache: the shared clear keeps every EDRAM-owning render target
  // because its content may be the only copy of guest data, but the imminent
  // RestoreEdramSnapshot re-seeds ownership and content from the
  // authoritative snapshot, so pool texels (including MSAA companions, which
  // the restore never rewrites) are pure stale lineage here. Destroys ALL
  // pool render targets (their textures + MSAA companions retire to the
  // deferred list), invalidates d2c lineage, drops the borrowed presentable
  // target, invalidates accumulated attachment state (its pointers name
  // destroyed targets), and drains the deferred-release list outright.
  // Canonical EDRAM and its pipelines are untouched (authority, not derived
  // content -- the restore rewrites the buffer itself). Call ONLY at the
  // quiesced replay-reset boundary.
  void ResetForReplayRestore();

  // Frame-dissection tooling: enumerates the render targets owning each EDRAM
  // tile range (full-EDRAM span through the base class's dump-rectangle
  // machinery) so the command processor can reconstruct the 10MB tile-major
  // EDRAM image for --capture_dir / DumpEdramToFile — making the existing
  // per-draw capture + offline-decode + diff pipeline backend-agnostic.
  struct EdramOwnerDump {
    void* texture;  // id<MTLTexture>, borrowed.
    uint32_t base_tiles;
    uint32_t pitch_tiles;
    uint32_t msaa_samples;
    uint32_t is_depth;
    uint32_t is_float24_depth;  // kD24FS8 (vs kD24S8) when is_depth.
    uint64_t pixel_format;      // MTLPixelFormat.
    uint32_t is_64bpp;
    uint32_t row_first;  // In full-EDRAM 16-tile rows.
    uint32_t rows;
  };
  void GetEdramOwnersForDump(std::vector<EdramOwnerDump>& out);

  // Restores the trace's EDRAM snapshot: uploads the tile-major 10MB contents
  // into a full-EDRAM 1280-pitch render target and gives it ownership of all
  // tiles (base-class PrepareFullEdram1280xRenderTargetForSnapshotRestoration).
  void RestoreEdramSnapshot(const void* snapshot);

  // Canonical sample-accurate diagnostics. The restore is a direct raw copy to
  // the private 10 MiB physical-layout buffer; dump reads that exact buffer via
  // shared staging and is used by capture/hashing while the gate is enabled.
  // `command_queue` is id<MTLCommandQueue> passed opaquely.
  bool sample_edram_enabled() const { return sample_edram_enabled_; }
  bool sample_edram_raster_enabled() const {
    return sample_edram_raster_enabled_;
  }
  bool DumpCanonicalEdram(void* command_queue,
                          std::vector<uint8_t>& edram_out);
  // Draw resolution scaling: a 1x tile-major EDRAM snapshot replicated into the
  // scaled canonical layout (each word into its sx x sy block), and the
  // inverse, taking each block's representative word. Raw words, so restoring
  // and dumping round-trips.
  void ExpandEdramSnapshotToScale(const uint32_t* snapshot,
                                  uint32_t* scaled) const;
  void CompactScaledEdramToSnapshot(const uint32_t* scaled,
                                    uint32_t* snapshot) const;

 protected:
  // The guest maximum at the draw resolution scale, within the Metal 2D
  // texture limit (8192 at 1x, as before scaling).
  uint32_t GetMaxRenderTargetWidth() const override {
    return std::min(uint32_t(8192) * draw_resolution_scale_x(),
                    uint32_t(16384));
  }
  uint32_t GetMaxRenderTargetHeight() const override {
    return std::min(uint32_t(8192) * draw_resolution_scale_y(),
                    uint32_t(16384));
  }

  // XE_GPU_TILE_TRACE correlation: ownership-claim events log the trace draw
  // index they happened at.
  uint32_t GetTraceDrawIndexForOwnershipTrace() const override;

  RenderTarget* CreateRenderTarget(RenderTargetKey key) override;

  // Host depth is D32F vs guest unorm24/float24, but tracking the separate
  // Stage B (implement-metal-depth-semantics): format-accurate host-depth
  // ownership behind XE_METAL_HOST_DEPTH (default off = the historic
  // accept-precision-loss behavior). The decision matrix is the pure
  // MetalHostDepthEncodingDifferent (canary semantics: kD24FS8 only, and
  // never while the Stage A float24 PS conversion is engaged), pinned by
  // metal_depth_semantics_matrix_test.cc.
  bool IsHostDepthEncodingDifferent(
      xenos::DepthRenderTargetFormat format) const override {
    return MetalHostDepthEncodingDifferent(host_depth_gate_enabled_, format,
                                           f24_ps_engaged_);
  }

  bool IsGammaFormatHostStorageSeparate() const override {
    return MetalGammaRenderTargetLinearEnabled();
  }

 private:
  // Stage B gate state, parsed once at InitializeCommon time. f24_ps_engaged_
  // mirrors the Stage A env so the predicate can fail closed when both gates
  // are set (the misconfigured-arm guard reviewers required).
  bool host_depth_gate_enabled_ = false;
  bool host_depth_d2d_enabled_ = true;
  bool f24_ps_engaged_ = false;
  // Host-precision depth lane parallel to the canonical words (10 MiB of
  // float, private) — allocated lazily only when the gate is on. The dummy
  // (16 B) satisfies the changed kernel signatures when the gate is off;
  // mode bits 0 guard every access. HostLaneMode: bit0 pack-write, bit1
  // materialize-reconcile, bit2 round-to-nearest-even.
  void* host_depth_lane_ = nullptr;   // id<MTLBuffer>, retained
  void* host_lane_dummy_ = nullptr;   // id<MTLBuffer>, retained
  uint32_t HostLaneMode(bool materialize) const;
  // Host pixel rows of an EDRAM tile of the target.
  uint32_t HostRowsPerTile(const RenderTargetKey& key) const {
    return (xenos::kEdramTileHeightSamples >>
            uint32_t(key.msaa_samples >= xenos::MsaaSamples::k2X)) *
           draw_resolution_scale_y();
  }
  // The tiles [first, second) of the tile rows that host rows [y0, y1) touch;
  // `end_tiles` where y1 is UINT32_MAX (unknown).
  std::pair<uint32_t, uint32_t> HostRowTiles(const RenderTargetKey& key,
                                             uint32_t y0, uint32_t y1,
                                             uint32_t end_tiles) const {
    const uint32_t rows = HostRowsPerTile(key);
    const uint32_t pitch = key.GetPitchTiles();
    return {key.base_tiles + (y0 / rows) * pitch,
            y1 == UINT32_MAX
                ? end_tiles
                : key.base_tiles + ((y1 + rows - 1) / rows) * pitch};
  }
  void* EnsureHostLaneBuffer(void* device);
  // Two-source records of the CURRENT transfer batch — the provenance-
  // complete join {destination key, selected host source, exact range}.
  // Cleared at PerformTransfers entry; populated by RecordTransition;
  // consumed by the canonical depth materialize encoders via
  // MetalSelectTwoSourceIntersections (dest-keyed, intersection-clipped).
  std::vector<MetalTwoSourceRecord> two_source_records_;
  // Encodes a lane refresh from the SELECTED host source over the exact
  // intersection, so reconciliation reads the plan's provenance rather than
  // whatever pack last touched the lane. Returns false on setup failure
  // (the caller then materializes WITHOUT reconcile — fail closed).
  bool EncodeLaneRefresh(const void* command_buffer,
                         const MetalTwoSourceRecord& record);
  // Which render target last wrote the host lane over each EDRAM tile (a
  // depth pack with lane mode 1, or a lane refresh). A materialize skips the
  // refresh for a record whose source still owns its whole range: the lane
  // already holds that source's floats (GTA IV: 7.6 refreshes/frame, 1.5 ms
  // on the M4, mostly right after the source's own pack). Ownership is only a
  // shortcut; reconciliation stays pointwise, so a stale entry costs
  // precision, never correctness.
  std::vector<const void*> lane_owner_;
  void NoteLaneOwner(const void* owner, uint32_t start_tiles,
                     uint32_t end_tiles);
  bool LaneOwnedBy(const void* owner, uint32_t start_tiles,
                   uint32_t end_tiles) const;
  class MetalRenderTarget final : public RenderTarget {
   public:
    MetalRenderTarget(RenderTargetKey key, MetalRenderTargetCache& cache,
                      void* texture, uint64_t pixel_format,
                      uint32_t texture_height)
        : RenderTarget(key),
          cache_(cache),
          texture_(texture),
          pixel_format_(pixel_format),
          texture_height_(texture_height) {}
    // Destruction retires the texture to the cache's deferred-release list:
    // the base class can destroy render targets mid-frame while the open
    // frame command buffer still references the texture (attachment of an
    // earlier encoder, transfer/snapshot-resolve source) — an immediate
    // release GPU-page-faults those encoders when they execute (the
    // attributed 'rtcache:resolve-color-snapshot' fault).
    ~MetalRenderTarget();
    void* texture() const { return texture_; }  // id<MTLTexture>, retained.
    uint64_t pixel_format() const { return pixel_format_; }
    // Host rows of texture_. Below the full height of the key while the
    // target grows on demand (EnsureCurrentRenderTargetHeights).
    uint32_t texture_height() const { return texture_height_; }
    void* ReplaceTexture(void* texture, uint32_t height) {
      void* old_texture = texture_;
      texture_ = texture;
      texture_height_ = height;
      RetireStencilView(stencil_view_);
      RetireStencilView(array_view_);
      active_vrs_map_ = nullptr;
      active_vrs_params_ = nullptr;
      return old_texture;
    }
    void* active_vrs_map() const { return active_vrs_map_; }
    void* active_vrs_params() const { return active_vrs_params_; }
    uint32_t vrs_logical_width() const { return vrs_logical_width_; }
    uint32_t vrs_logical_height() const { return vrs_logical_height_; }
    void set_active_vrs(void* map, void* params, uint32_t logical_w,
                        uint32_t logical_h) {
      active_vrs_map_ = map;
      active_vrs_params_ = params;
      vrs_logical_width_ = logical_w;
      vrs_logical_height_ = logical_h;
    }
    void clear_active_vrs() {
      active_vrs_map_ = nullptr;
      active_vrs_params_ = nullptr;
      vrs_logical_width_ = 0;
      vrs_logical_height_ = 0;
    }
    void* array_view() const { return array_view_; }
    void set_array_view(void* view) { array_view_ = view; }
    void SwapTexturePair(void*& peer_tex_2d, void*& peer_tex_array) {
      std::swap(texture_, peer_tex_2d);
      std::swap(array_view_, peer_tex_array);
    }
    // Optional real MSAA attachment (sample-accurate path, gated). When set,
    // draws render per-sample into this and resolve to texture_ (the 1x
    // companion) so the collapsed consumers stay unchanged; the samples feed
    // the canonical EDRAM. Metal requires both attachments to have identical
    // dimensions. nullptr / sample_count 1 on the default path.
    void* msaa_texture() const { return msaa_texture_; }
    uint32_t sample_count() const { return sample_count_; }
    uint32_t msaa_texture_height() const { return msaa_texture_height_; }
    void* ReplaceMsaaTexture(void* texture, uint32_t sample_count,
                             uint32_t height) {
      void* old_texture = msaa_texture_;
      msaa_texture_ = texture;
      sample_count_ = sample_count;
      msaa_texture_height_ = height;
      RetireStencilView(msaa_stencil_view_);
      return old_texture;
    }
    // Cached MTLPixelFormatX32_Stencil8 view of texture_ (msaa=false) or
    // msaa_texture_ (msaa=true). Non-owning pointer; retired on grow/destroy.
    void* EnsureStencilView(bool msaa);
    // Bit 0: origin column [0, scale.x >> 1) was written with D3D9 half-pixel
    // offset (kD3DZero) and needs subpixel fill when packed or directly
    // resolved. Bit 1: same for origin row [0, scale.y >> 1). Bit 2: every
    // 40-guest-pixel half-tile X boundary [40*scale.x*k, +scale.x>>1) needs
    // fill (color-aliased depth+stencil strip restores).
    uint8_t half_pixel_offset_fill_axes() const {
      return half_pixel_offset_fill_axes_;
    }
    void set_half_pixel_offset_fill_axes(uint8_t axes) {
      half_pixel_offset_fill_axes_ = axes & 7u;
    }
    void UpdateHalfPixelOffsetFillAxes(bool covers_x0, bool covers_y0,
                                       bool d3d_zero_hpo, bool clears_origin,
                                       bool half_tile_x_fill = false) {
      if (covers_x0) {
        if (d3d_zero_hpo) {
          half_pixel_offset_fill_axes_ |= 1u;
        } else if (clears_origin) {
          half_pixel_offset_fill_axes_ &= uint8_t(~(1u | 4u));
        }
      }
      if (covers_y0) {
        if (d3d_zero_hpo) {
          half_pixel_offset_fill_axes_ |= 2u;
        } else if (clears_origin) {
          half_pixel_offset_fill_axes_ &= uint8_t(~2u);
        }
      }
      if (d3d_zero_hpo && half_tile_x_fill) {
        half_pixel_offset_fill_axes_ |= 4u;
      }
    }

   private:
    void RetireStencilView(void*& view);
    MetalRenderTargetCache& cache_;
    void* texture_;
    uint64_t pixel_format_;
    uint32_t texture_height_;
    void* msaa_texture_ = nullptr;  // id<MTLTexture>, retained when set.
    uint32_t sample_count_ = 1;
    uint32_t msaa_texture_height_ = 0;
    void* stencil_view_ = nullptr;       // id<MTLTexture>, retained.
    void* msaa_stencil_view_ = nullptr;  // id<MTLTexture>, retained.
    uint8_t half_pixel_offset_fill_axes_ = 0;
    void* array_view_ = nullptr;         // id<MTLTexture> 2DArray view of texture_.
    // Non-owning pointers into cache_.vrs_map_cache_ while this RT holds
    // hardware VRS physical-space content.
    void* active_vrs_map_ = nullptr;
    void* active_vrs_params_ = nullptr;
    uint32_t vrs_logical_width_ = 0;
    uint32_t vrs_logical_height_ = 0;
  };

  // Clears a freshly created texture to zero (color) / the far value (depth)
  // so uninitialized private memory (magenta/noise garbage) never reaches a
  // transfer, resolve, or the present. Deterministic-black beats garbage for
  // debugging.
  void ClearTextureAtCreation(void* texture, bool is_depth);

  // Render target height growth. A key's full height is every row its pitch can
  // address in one EDRAM period -- 8192 rows for an 80-wide target -- and a
  // private texture is resident in full once it is used at all, while draws
  // reach a small part of it (RDR: 971 MB of render targets, 119 MB in rows a
  // draw had reached). A target is created one tile row tall and grown to the
  // rows of the ranges it is used with; growth copies the old rows, so the tile
  // authority state is unaffected. Every attachment of a pass is at least as
  // tall as the rows the pass uses (the render extent is their minimum), and a
  // multisample companion is as tall as its target. A destroyed target's height
  // is kept for its key, so a cache clear does not repeat the growth.
  bool render_target_growth_enabled_ = false;
  std::unordered_map<uint32_t, uint32_t> render_target_grown_heights_;
  uint32_t GetFullRenderTargetTextureHeight(RenderTargetKey key) const;
  // id<MTLTexture>, retained for the caller; nullptr on failure.
  void* NewRenderTargetTexture(RenderTargetKey key, uint64_t pixel_format,
                               uint32_t height);
  void* NewMsaaCompanionTexture(RenderTargetKey key, uint64_t pixel_format,
                                uint32_t sample_count, uint32_t height);
  bool GrowRenderTarget(MetalRenderTarget* target, uint32_t height);
  bool EnsureCurrentRenderTargetHeights();

  // Allocates real-MSAA working views at the single-sample companion's
  // dimensions, as Metal resolve attachments require. Replacement first makes
  // canonical EDRAM authoritative, then retires old views by submission.
  bool EnsureCurrentMsaaCompanions(bool depth_always_writes,
                                   uint32_t normalized_color_mask);
  // Last binding EnsureCurrentMsaaCompanions found already satisfied. Only that
  // function changes companion heights, and render_target_epoch_ (bumped per
  // CreateRenderTarget) rules out a recycled target address.
  struct MsaaCompanionMemo {
    bool valid = false;
    uint64_t epoch = 0;
    uint64_t authority_version = 0;
    RenderTarget* used[xenos::kMaxColorRenderTargets + 1] = {};
    RenderTarget* accumulated[xenos::kMaxColorRenderTargets + 1] = {};
    uint32_t lengths[xenos::kMaxColorRenderTargets + 1] = {};
  };
  MsaaCompanionMemo msaa_companion_memo_;
  uint64_t render_target_epoch_ = 0;

  // Executes the base class's requested ownership transfers for the current
  // accumulated render targets: same-host-format spans as per-tile blits,
  // color->depth reinterprets via the depth-writing pass; the rest is logged
  // and skipped for now.
  void PerformTransfers(RenderTarget* const* render_targets,
                        const std::vector<Transfer>* transfer_lists);
  // Same host format but different MSAA sample density (the scene depth /
  // color tiles ping-pong between 1x and 2x/4x keys): a blit can't remap the
  // differing per-tile pixel block sizes, so this samples the source through
  // the same tile arithmetic as the reinterpret transfers (host->host: no
  // raw-word 40-column swap). 64bpp keys not supported (still log-skipped).
  void PerformCrossMsaaTransfer(const void* command_buffer,
                                RenderTarget* source_rt, RenderTarget* dest_rt,
                                const Transfer& transfer);
  // Raw-EDRAM-bits color (BGRA8, e.g. the restored snapshot) -> D32F depth:
  // in-shader tile remap + guest 24-bit depth decode (unorm24 or 20e4 float).
  void PerformColorToDepthTransfer(const void* command_buffer,
                                   RenderTarget* source_rt,
                                   RenderTarget* dest_rt,
                                   const Transfer& transfer);
  // The mirror: D32F depth encoded back to guest 24-bit raw bits as BGRA8.
  // real_bits: encode the actual depth bits (same-frame c2d->d2c ping-pong
  // bit transport — Sonic's packed vector map). Without it the shader
  // writes ZERO words (the JC2 key-local-persistence default).
  void PerformDepthToColorTransfer(const void* command_buffer,
                                   RenderTarget* source_rt,
                                   RenderTarget* dest_rt,
                                   const Transfer& transfer, bool real_bits);
  // Color<->color 32bpp reinterpret (BGRA8 raw bytes <-> f32 bits of the same
  // EDRAM word): k_8_8_8_8-keyed and k_32_FLOAT-keyed RTs aliasing the same
  // tiles (JC2's auto-exposure luminance pyramid).
  void PerformColorReinterpretTransfer(const void* command_buffer,
                                       RenderTarget* source_rt,
                                       RenderTarget* dest_rt,
                                       const Transfer& transfer);

  // --- Ownership-transition manifest (L3b conformance rung) ---------------
  // A compact, ordered record of every EDRAM ownership transition performed in
  // the frame — the observable "transition stream" that makes the murkiest
  // frame-assembly stage (PerformTransfers) auditable against the L2 model.
  // Metadata only (no GPU sync): the classified kind comes from the shared
  // ClassifyTransfer() so a manifest entry is, by construction, the branch the
  // cascade took. GPU before/after hashes are a later rung and deliberately
  // omitted here (they need a command-stream reduction, not a commit+wait).
  struct TransitionRecord {
    uint32_t transition_id;  // Monotonic within the process (never reset).
    uint32_t draw_index;     // trace_draw_index() at the transition.
    uint64_t src_key;        // RenderTargetKey.key (source owner).
    uint64_t dst_key;        // RenderTargetKey.key (reclaiming owner).
    TransferKind kind;
    uint32_t start_tiles;
    uint32_t end_tiles;
  };
  // Records one classified transition. Pure
  // instrumentation — does not touch the GPU or alter transfer behavior.
  void RecordTransition(TransferKind kind, const RenderTargetKey& src_key,
                        const RenderTargetKey& dst_key,
                        const Transfer& transfer);

  // --- Stage 2 of the canonical cross-MSAA slice: additive SHADOW ----------
  // For a depth cross-MSAA transition, pack the source depth attachment into a
  // canonical buffer via the SHARED substrate (metal_edram_msl.h),
  // materialize a scratch depth attachment from it, pack that back, and compare
  // the two canonicals. A match proves the shared pack/materialize round-trips
  // Per-sample-count canonical depth pipelines, built lazily from kEdramMsl.
  struct ShadowDepthPipelines {
    void* pack_range = nullptr;      // canonical authority: pack, tile-range guard
    void* mat_depth_range = nullptr; // canonical authority: materialize depth, ranged
    void* mat_sten_range = nullptr;  // canonical authority: materialize stencil, ranged
    void* pack_ms_range_px = nullptr;  // real-MSAA canonical authority, per-pixel
    void* mat_depth_ms_range = nullptr;
    // Stage B: host-lane provenance refresh from a SELECTED source
    // (lane_store_range for 1x sources, lane_store_ms_range for 2x/4x).
    void* lane_store = nullptr;
    void* mat_sten_ms_range = nullptr;
    // Single-pass depth + exported-stencil materialize, ranged (the 1x or
    // 2x/4x variant matching sample_count); null falls back to the bit planes.
    void* mat_depth_sten_range = nullptr;
    void* depth_state = nullptr;    // depth write + stencil REPLACE-to-0
    void* bit_states[8] = {};       // one stencil bit-plane REPLACE state each
    // 2x/4x depth pack without the X32_Stencil8 view (MsaaStencilExtract):
    // one extract_sten draw per stencil bit (extract_states[b]: EQUAL on
    // that bit, no writes) rebuilds a target's per-pixel stencil cache, and
    // the _cached pack reads stencil from it.
    void* extract_sten = nullptr;  // id<MTLRenderPipelineState>
    void* extract_states[8] = {};
    void* pack_ms_range_px_cached = nullptr;
    uint32_t sample_count = 0;
  };
  const ShadowDepthPipelines* EnsureShadowDepthPipelines(uint32_t sample_count);
  // Full-view per-sample depth/stencil conversions for real 2x/4x working
  // attachments. Task 3.5 decides when their view or canonical words are
  // authoritative; task 3.4 owns the lossless encoder contract.
  bool EncodeCanonicalDepthMsaaMaterialize(const void* command_buffer,
                                           RenderTarget* render_target,
                                           uint32_t start_tiles,
                                           uint32_t end_tiles);
  // The conversion pipelines of a 2x/4x depth target; null if it is not one, or
  // nothing can be encoded.
  const ShadowDepthPipelines* MsaaDepthPipelines(const void* command_buffer,
                                                 RenderTarget* render_target);
  bool EncodeCanonicalDepthMsaaPack(const void* command_buffer,
                                    RenderTarget* render_target,
                                    uint32_t start_tiles,
                                    uint32_t end_tiles);
  bool EncodeCanonicalDepthMaterializeRange(
      const void* command_buffer, RenderTarget* render_target,
      void* target_texture, const ShadowDepthPipelines* pipelines, bool msaa,
      uint32_t start_tiles, uint32_t end_tiles);
  bool EncodeCanonicalDepthMaterialize(const void* command_buffer,
                                       RenderTarget* render_target,
                                       uint32_t start_tiles,
                                       uint32_t end_tiles);
  bool EncodeCanonicalDepthPack(const void* command_buffer,
                                RenderTarget* render_target,
                                uint32_t start_tiles, uint32_t end_tiles);
  void* shadow_depth_library_ = nullptr;  // id<MTLLibrary> from kEdramMsl.
  std::unordered_map<uint32_t, ShadowDepthPipelines> shadow_pipelines_;
  // Per 2x/4x depth texture (id<MTLTexture>, unretained key): its stencil, a
  // uint32 per pixel with byte n = sample n (buffer, retained), valid until
  // the target is drawn to or materialized; fence = updated by the packs
  // that read it, waited on before it is rewritten.
  struct MsaaStencilCache {
    void* buffer = nullptr;
    void* fence = nullptr;
    uint64_t bytes = 0;
    // Valid texture rows [valid_start, valid_end).
    uint32_t valid_start = 0, valid_end = 0;
    bool valid = false;
    // A pack since the last invalidation already grew the valid range.
    bool extended = false;
    // MsaaStencilInvalidation: what last invalidated it (rebuild census).
    uint8_t why = 0;
  };
  std::unordered_map<void*, MsaaStencilCache> msaa_stencil_caches_;
  // Rebuild census reasons (the MetalMsaaStencilCache log line).
  enum MsaaStencilInvalidation : uint8_t {
    kMsaaStencilNew,
    kMsaaStencilDraw,
    kMsaaStencilRows,
    kMsaaStencilMaterialize,
    kMsaaStencilReplace,
    kMsaaStencilClearLoad,
    kMsaaStencilShadowCross,
    kMsaaStencilDepthTransfer,
    kMsaaStencilCrossMsaa,
    kMsaaStencilColorToDepth,
    kMsaaStencilResolveClear,
    kMsaaStencilOff,
    kMsaaStencilInvalidationCount,
  };
  uint64_t msaa_stencil_rebuild_why_[kMsaaStencilInvalidationCount] = {};
  void InvalidateMsaaStencilCaches(MsaaStencilInvalidation why);
  void InvalidateMsaaStencilCache(void* msaa_texture,
                                  MsaaStencilInvalidation why);
  uint64_t msaa_stencil_cache_packs_ = 0;
  uint64_t msaa_stencil_cache_rebuilds_ = 0;
  uint64_t msaa_stencil_cache_hits_ = 0;

  MetalCommandProcessor& command_processor_;
  void* device_;  // id<MTLDevice>, not owned.

  // --- Canonical per-sample EDRAM (openspec implement-sample-accurate-metal-edram).
  // A raw 10 MB private buffer in Xenos physical sample order is the intended
  // source of truth for every color/depth/stencil sample across 1x/2x/4x, so
  // ownership transfers/resolves can reconstruct samples the collapsed host
  // targets discard. This is the promoted default; exact
  // XE_METAL_SAMPLE_EDRAM=0 retains the collapsed rollback through the next
  // milestone.
  static constexpr uint32_t kCanonicalEdramSize = 10u * 1024 * 1024;
  // The canonical EDRAM at the draw resolution scale: each guest sample is an
  // sx x sy block of host samples (implement-metal-draw-resolution-scaling).
  uint32_t canonical_edram_size() const {
    return kCanonicalEdramSize * draw_resolution_scale_x() *
           draw_resolution_scale_y();
  }
  // A render target's canonical EDRAM parameters for the kernels.
  EdramSurfaceParams SurfaceParams(const RenderTargetKey& key) const;
  // The texture rows a tile range of a render target can touch; none if end is
  // 0. Full cover: every texel of rows [0, end) is in the range.
  struct CanonicalRows {
    uint32_t start = 0;
    uint32_t end = 0;
    bool full_cover = false;
    uint32_t column_start = 0;
    uint32_t column_end = UINT32_MAX;
    // As xe_range_first_pixel takes it.
    uint32_t first_pixel() const { return (column_start << 16) | start; }
    uint32_t width(size_t texture_width) const {
      return uint32_t(std::min<size_t>(column_end, texture_width)) -
             uint32_t(std::min<size_t>(column_start, texture_width));
    }
  };
  CanonicalRows RangeRows(const RenderTargetKey& key, uint32_t start_tiles,
                          uint32_t end_tiles, size_t texture_height) const;
  uint32_t ScaledFillAxes(const MetalRenderTarget& target) const;
  // Host samples per 32bpp EDRAM tile at the draw resolution scale.
  uint32_t edram_tile_width_samples() const {
    return xenos::kEdramTileWidthSamples * draw_resolution_scale_x();
  }
  uint32_t edram_tile_height_samples() const {
    return xenos::kEdramTileHeightSamples * draw_resolution_scale_y();
  }
  bool sample_edram_enabled_ = false;
  bool sample_edram_raster_enabled_ = false;
  void* canonical_edram_ = nullptr;  // id<MTLBuffer>, private, retained.
  // Tile-granular submission-order scheduler. Task 3.5 establishes the state
  // machine; tasks 4.1+ consume its operations while migrating ownership,
  // resolve, clear, and writeback paths to canonical EDRAM.
  MetalEdramAuthorityTracker canonical_authority_;
  uint64_t canonical_authority_order_ = 0;
  // Per raster slot: the attachment/tile range last synchronized and the
  // tracker version right after it. An unchanged version proves the repeat
  // SynchronizeAttachment a no-op (see MetalEdramAuthorityTracker::version),
  // so PrepareCurrentRasterViews skips it. XE_METAL_RASTER_SYNC_SKIP=0 off.
  // Tiles, in rows and columns from the base of the render target, that the
  // draw being prepared writes, if it's a rectangle on tile boundaries that
  // replaces everything in them. Direct3D 9 on the console splits a clear into
  // a strip and the rest at a multiple of 80 samples, so neither half covers
  // the whole surface. The target takes over exactly these tiles, and what
  // other targets hold in all tiles stays where it is.
  struct ClaimedTiles {
    bool valid = false;
    uint32_t row_start = 0;
    uint32_t row_end = 0;
    // The last row may be written partially, it's synchronized normally.
    uint32_t row_end_replaced = 0;
    uint32_t column_start = 0;
    uint32_t column_end = 0;
    // Other targets hold tiles in the same rows.
    bool is_strip = false;
    // The last column is only partially replaced, and its tiles are split.
    bool has_partial_column = false;
  };
  std::array<ClaimedTiles, xenos::kMaxColorRenderTargets + 1> claimed_tiles_{};
  // The targets whose last claim was a strip, and how often in a row the draw
  // after one didn't replace the rest.
  std::array<uint64_t, xenos::kMaxColorRenderTargets + 1> strip_attachments_{};
  static constexpr uint32_t kMaxLoneStrips = 4;
  // Host pixels a clear must replace for splitting tiles to be worth the packs.
  static constexpr uint32_t kMinSplitClearPixels = 1 << 20;
  std::unordered_map<uint64_t, uint32_t> lone_strips_;
  // Returns whether tiles have been claimed. start_tiles is moved to the part
  // of the span that still needs to be synchronized.
  bool ClaimReplacedTiles(uint32_t slot, RenderTarget* render_target,
                          uint32_t& start_tiles, uint32_t end_tiles);
  struct CanonicalMatSpan {
    uint32_t start_tiles = 0;
    uint32_t end_tiles = 0;
    uint32_t row_start = 0;
    uint32_t work_height = 0;
    uint32_t column_start = 0;
    uint32_t column_end = UINT32_MAX;
    uint32_t host_lane_mode = 0;
  };
  // Splits the tiles that the draw replaces only to the left of column `right`.
  // Returns whether the target holds anything else in them, or no value if
  // that couldn't be encoded.
  std::optional<bool> SplitTiles(RenderTarget* render_target,
                                 const ClaimedTiles& claimed, uint32_t right);
  // For a pack whose source is instead drawn into the target: what canonical
  // has of its split tiles. False if that can't be drawn in the same pass.
  bool AddSplitTileRests(const MetalEdramAuthorityTracker::SyncOperation& pack,
                         uint32_t slot, RenderTarget* render_target,
                         std::vector<CanonicalMatSpan>& spans);
  void MarkClaimedTilesWritten(uint32_t slot, const RenderTargetKey& key,
                               bool uniform_clear, bool stencil_cleared_to_zero,
                               bool stencil_written);
  struct RasterSyncMemo {
    uint64_t attachment = 0;
    uint32_t start_tiles = 0;
    uint32_t end_tiles = 0;
    uint64_t version = 0;
    bool valid = false;
    bool stencil_marked = false;
    // Only synchronized to the left of this column.
    uint32_t right = UINT32_MAX;
  };
  std::array<RasterSyncMemo, xenos::kMaxColorRenderTargets + 1>
      raster_sync_memo_{};
  // The same memo for MarkCurrentRasterTargetsWritten: when an attachment
  // re-marks the range it marked last with the tracker version unchanged, the
  // mark would only re-stamp tiles it already holds as authority and clean
  // cache, which no tracker decision can observe (every order is drawn from
  // one strictly increasing counter). XE_METAL_RASTER_MARK_SKIP=0 off.
  std::array<RasterSyncMemo, xenos::kMaxColorRenderTargets + 1>
      raster_mark_memo_{};
  // Draw-level fast-path memo for MetalRenderTargetCache::Update: consecutive
  // draws inside a render pass keep the same clipped viewport/scissor/RT
  // registers and produce zero ownership transfers, skipping
  // RenderTargetCache::Update completely.
  struct UpdateMemo {
    bool valid = false;
    uint64_t state_generation = 0;
    bool is_rasterization_done = false;
    uint32_t normalized_depth_control = 0;
    uint32_t normalized_color_mask = 0;
    int32_t window_offset_tiles = 0;
    uint32_t draw_extent_y_scale = 1;
    uint32_t rb_surface_info = 0;
    uint32_t rb_depth_info = 0;
    uint32_t rb_color_info[xenos::kMaxColorRenderTargets] = {};
    uint32_t pa_sc_window_offset = 0;
    uint32_t pa_sc_window_scissor_tl = 0;
    uint32_t pa_sc_window_scissor_br = 0;
    uint32_t pa_sc_screen_scissor_tl = 0;
    uint32_t pa_sc_screen_scissor_br = 0;
    uint32_t pa_cl_clip_cntl = 0;
    uint32_t pa_cl_vte_cntl = 0;
    uint32_t pa_su_sc_mode_cntl = 0;
    uint32_t pa_su_vtx_cntl = 0;
    uint32_t pa_cl_vport_yoffset = 0;
    uint32_t pa_cl_vport_yscale = 0;
  } update_memo_;
  uint64_t rt_update_generation_ = 1;
  // Draw-level fast-path memo for MarkCurrentRasterTargetsWritten: avoids
  // per-slot division & GetCanonicalAttachmentId when consecutive draws write
  // the same targets/scissor with unchanged canonical_authority_.version().
  struct MarkFastMemo {
    bool valid = false;
    uint64_t authority_version = 0;
    uint64_t rt_update_generation = 0;
    uint32_t color_write_mask = 0;
    bool depth_or_stencil_written = false;
    bool stencil_written = false;
    uint32_t host_y0 = 0;
    uint32_t host_y1 = 0;
    uint32_t host_x0 = 0;
    uint8_t hpo_flags = 0;
  } mark_fast_memo_;
  mutable std::vector<ResolveCopyDumpRectangle> resolve_touch_rectangles_scratch_;
  static MetalEdramAuthorityTracker::AttachmentId GetCanonicalAttachmentId(
      const RenderTarget* render_target);
  RenderTarget* FindCanonicalAttachment(
      MetalEdramAuthorityTracker::AttachmentId attachment) const;
  // While a PackBatch exists, packs are encoded into one concurrent encoder:
  // those for one synchronization are of different tiles.
  class PackBatch {
   public:
    explicit PackBatch(MetalRenderTargetCache& cache) : cache_(cache) {
      cache_.pack_batch_open_ = true;
    }
    PackBatch(const PackBatch&) = delete;
    PackBatch& operator=(const PackBatch&) = delete;
    ~PackBatch() {
      cache_.EndPackBatchEncoder();
      cache_.pack_batch_open_ = false;
    }

   private:
    MetalRenderTargetCache& cache_;
  };
  void* BeginPackEncoder(const void* command_buffer);
  void EndPackEncoder(void* encoder);
  void EndPackBatchEncoder();
  bool pack_batch_open_ = false;
  void* pack_batch_encoder_ = nullptr;
  bool EncodeCanonicalAuthorityOperation(
      const void* command_buffer,
      const MetalEdramAuthorityTracker::SyncOperation& operation);
  // Pack census state. Dirty tile rows per attachment id are set by
  // MarkCurrentRasterTargetsWritten from the draw's host scissor rows and
  // cleared by a pack of those tiles; a packed tile that is not dirty was
  // packed before and untouched since (a redundant pack).
  enum class CanonicalSyncRequester : uint32_t {
    kRasterViews,  // PrepareCurrentRasterViews (alias / materialize)
    kReadback,     // PrepareCanonicalEdramForReadback
    kResolve,      // PrepareCanonicalEdramForResolve
    kOther,
    kCount,
  };
  CanonicalSyncRequester sync_requester_ = CanonicalSyncRequester::kOther;
  uint32_t draw_overwrite_slots_ = 0;
  float draw_overwrite_rect_[4] = {};
  uint32_t draw_right_ = UINT32_MAX;
  // The column the pack being encoded ends at, 0 for all.
  uint32_t pack_split_x_ = 0;
  uint32_t draw_filled_edges_ = 0;
  bool draw_stencil_clear_zero_ = false;
  float draw_stencil_clear_rect_[4] = {};
  uint32_t draw_uniform_clear_slots_ = 0;
  float draw_uniform_clear_rect_[4] = {};
  std::unordered_map<uint64_t, std::vector<uint8_t>> pack_dirty_tiles_;
  struct PackCensus {
    uint64_t pack_ops[4] = {}, pack_tiles[4] = {}, pack_tiles_redundant[4] = {};
    uint64_t pack_ops_all_redundant[4] = {};
    uint64_t materialize_ops[4] = {}, materialize_tiles[4] = {};
    // reduce-edram-pass-traffic Lever 2 census: canonical resolve clears, the
    // tiles they cover, how many cover whole tiles (the pre-clear pack was
    // redundant), and materialized tiles whose canonical content is still an
    // untouched clear (a load-action clear could replace them).
    uint64_t clears = 0, clear_tiles = 0, clears_whole_tiles = 0;
    uint64_t materialize_tiles_from_clear = 0;
    // Resolve clears drawn into the attachment instead (Lever 2).
    uint64_t attachment_clears = 0;
    // MarkCurrentRasterTargetsWritten: calls (one per draw), slots whose
    // memo matched, and tiles re-marked in the authority tracker (always
    // counted; the function was 3-10% of the command-processor thread in
    // the 2026-10-16 samples of every title).
    uint64_t mark_calls = 0, mark_memo_hits = 0, mark_slots = 0,
             mark_tiles = 0;
    // Clear load actions taken / materialize tiles they replaced / deferred
    // loads flushed back to a materialize (unbound attachment).
    uint64_t clear_loads = 0, clear_load_tiles = 0, clear_load_flushes = 0;
    uint64_t overwrite_skips = 0, overwrite_skip_tiles = 0;
    uint64_t overwrite_packs_skipped = 0;
    uint64_t lazy_clears_deferred = 0, lazy_clears_flushed = 0;
    uint64_t attachment_clears_deferred = 0;
    uint64_t direct_transfers_inpass = 0, direct_transfers_outpass = 0;
    uint64_t canonical_mat_inpass = 0, inpass_mat_flushed = 0;
    // Materialize fate: raster-view tiles materialized from canonical, by
    // what the first draw touching them did. read = it could see the old
    // content (depth/stencil test, blending, partial write mask, pixel
    // kill/alpha test, partial width); overwritten = it replaced it whole;
    // untouched = the slot moved on before any draw touched them.
    // overwritten_rect: by a rectangle-list or <= 6-vertex draw, which
    // likely covers its scissor; the rest is an upper bound (geometry may
    // not cover the scissor rows).
    uint64_t fate_tiles = 0, fate_read = 0, fate_overwritten = 0,
             fate_overwritten_rect = 0, fate_untouched = 0;
    uint64_t frames = 0;
  } pack_census_;
  struct MaterializeFate {
    uint64_t attachment = 0;
    std::vector<uint8_t> pending;  // per EDRAM tile
    uint32_t pending_count = 0;
  };
  MaterializeFate materialize_fate_[1 + xenos::kMaxColorRenderTargets];
  void NoteMaterializeFate(uint32_t slot, uint64_t attachment,
                           uint32_t start_tiles, uint32_t end_tiles);
  // Per EDRAM tile: the latest canonical producer is a resolve clear that no
  // draw has written since (census only).
  std::array<uint8_t, xenos::kEdramTileCount> census_clear_tiles_ = {};
  // Per EDRAM tile: canonical holds an untouched whole-tile resolve clear of
  // (lo, hi) (production state behind the clear load action). When
  // `canonical_dirty` is 1, the clear has not yet been written to
  // `canonical_edram_`: FlushLazyCanonicalClears materializes it into
  // canonical_edram_ before any canonical reader touches those tiles.
  struct TileClear {
    uint32_t lo = 0;
    uint32_t hi = 0;
    uint8_t uniform = 0;
    uint8_t canonical_dirty = 0;
  };
  std::array<TileClear, xenos::kEdramTileCount> tile_clear_{};
  // Conservative per-EDRAM-tile stencil flag (1 = stencil may be non-zero).
  // Cleared to 0 only by a whole-tile depth clear with clear_stencil == 0;
  // set to 1 by stencil-enabled depth draws, non-zero stencil clears, any color
  // write/clear (which aliases stencil bits in EDRAM), or unknown resets.
  std::array<uint8_t, xenos::kEdramTileCount> tile_stencil_nonzero_{};
  // Per-EDRAM-tile flag: 1 when the latest writer to the tile was a
  // texture-free fullscreen uniform clear draw (all samples identical, so
  // aliasing at a higher MSAA count cannot merge distinct lower-MSAA samples).
  std::array<uint8_t, xenos::kEdramTileCount> tile_uniform_clear_{};
  void SetTileUniformClear(uint32_t start_tiles, uint32_t end_tiles,
                           bool uniform_clear) {
    if (end_tiles <= start_tiles) {
      return;
    }
    const uint32_t length =
        std::min(end_tiles - start_tiles, uint32_t(xenos::kEdramTileCount));
    const uint8_t value = uniform_clear ? 1u : 0u;
    for (uint32_t i = 0; i < length; ++i) {
      tile_uniform_clear_[(start_tiles + i) & (xenos::kEdramTileCount - 1u)] =
          value;
    }
  }
  void SetTileClear(uint32_t start_tiles, uint32_t end_tiles, bool uniform,
                    uint32_t lo, uint32_t hi, bool canonical_dirty = false);
  void SetTileStencilNonZero(uint32_t start_tiles, uint32_t end_tiles,
                             bool may_be_nonzero);
  void ResetTileClears() {
    tile_clear_.fill(TileClear{});
    tile_stencil_nonzero_.fill(1u);
    tile_uniform_clear_.fill(0u);
  }
  bool HasLazyCanonicalClears(uint32_t start_tiles, uint32_t end_tiles) const;
  bool FlushLazyCanonicalClears(const void* command_buffer,
                                uint32_t start_tiles, uint32_t end_tiles);
  bool AttachmentHasTilesOutside(
      MetalEdramAuthorityTracker::AttachmentId attachment,
      uint32_t rt_base_tiles, uint32_t rt_tex_end_tiles, uint32_t start_tiles,
      uint32_t end_tiles) const;
  struct PendingClearLoad {
    bool valid = false;
    bool is_overwrite = false;
    bool clear_stencil_zero = false;
    bool preserve_outside = false;
    uint64_t attachment = 0;
    uint32_t start_tiles = 0;
    uint32_t end_tiles = 0;
    double color[4] = {0, 0, 0, 0};
    double depth = 0;
    uint32_t stencil = 0;
    std::vector<MetalEdramAuthorityTracker::SyncOperation> operations;
  };
  // The host clear value the materialize of (lo, hi) would produce for this
  // target, or false when the format is not handled or the value is not
  // reproducible bit-exactly by a clear (the decode's result must agree
  // under both the exact and the reciprocal-multiply evaluation the GPU may
  // use).
  static bool ComputeClearLoadValue(const RenderTargetKey& key, uint32_t lo,
                                    uint32_t hi, PendingClearLoad* out);
  std::array<PendingClearLoad, xenos::kMaxColorRenderTargets + 1>
      pending_clear_load_{};
  bool FlushPendingClearLoad(uint32_t slot, const void* command_buffer);
  // If one untouched clear value is at least half of what is to be
  // materialized, lets the pass open with it, and leaves only the rest in
  // `operations`.
  bool DeferLargerClear(
      uint32_t slot, RenderTarget* render_target,
      std::vector<MetalEdramAuthorityTracker::SyncOperation>& operations,
      uint32_t start_tiles, uint32_t end_tiles);

  // Wave 2: Pending in-pass fragment materializes (both W2.1 direct host-to-host
  // transfers — single or multi-source, same or cross-domain/format — and W2.2
  // canonical fragment materializes).
  struct DirectSourceSpan {
    uint64_t src_attachment = 0;
    uint32_t start_tiles = 0;
    uint32_t end_tiles = 0;
    uint32_t row_start = 0;
    uint32_t work_height = 0;
  };
  struct PendingInPassMaterialize {
    bool valid = false;
    bool is_direct = false;
    bool has_hybrid_canonical = false;
    bool is_depth = false;
    bool full_cover = false;
    uint64_t dst_attachment = 0;
    uint32_t start_tiles = 0;
    uint32_t end_tiles = 0;
    uint32_t row_start = 0;
    uint32_t work_height = 0;
    uint32_t tex_width = 0;
    uint32_t tex_height = 0;
    uint32_t hl_mode = 0;
    // The depth target to read the precise depth from instead of the host lane.
    uint64_t precise_depth_attachment = 0;
    std::vector<DirectSourceSpan> direct_sources;
    std::vector<CanonicalMatSpan> canonical_spans;
    std::vector<MetalEdramAuthorityTracker::SyncOperation> fallback_operations;
  };
  std::array<PendingInPassMaterialize, xenos::kMaxColorRenderTargets + 1>
      pending_in_pass_mat_{};
  bool DirectTransferCompatible(const RenderTarget* src,
                                const RenderTarget* dst) const;
  bool EncodeDirectHostTransfer(const void* command_buffer,
                                RenderTarget* src_rt, RenderTarget* dst_rt,
                                uint32_t start_tiles, uint32_t end_tiles,
                                uint32_t lane_mode,
                                RenderTarget* precise_depth);
  static void* HostTexture(const RenderTarget* target);
  // kPreciseDepthSource in the shaders.
  static uint32_t PreciseDepthSource(const RenderTarget* target);
  // Whether none of the pending transfer's sources is an attachment of the
  // pass.
  bool CanReadSourcesInPass(const PendingInPassMaterialize& pm,
                            const void* const bound_textures[5]) const;
  // Whether transfers to `dst` in a pass with the current render targets may
  // read the precise depth of the whole record from the target that made it,
  // which saves copying it to the host lane.
  bool CanReadPreciseDepth(const MetalTwoSourceRecord& record, uint32_t slot,
                           const RenderTarget* dst) const;
  bool FlushPendingInPassMaterialize(uint32_t slot, const void* command_buffer);
  // Draws a pending materialize in a render pass of its own.
  bool EncodeInPassMaterializeAlone(uint32_t slot, const void* command_buffer);
  bool FlushAllPendingPassLoads(const void* command_buffer);
  static constexpr uint8_t kInPassNoFragmentFunction = 28;
  struct InPassMatPsoKey {
    uint8_t fn_id = 0;
    uint8_t target_slot = 0;
    uint8_t sample_count = 1;
    // Bit 0 = has_depth, bit 1 = has_stencil, bits 2-3 = kPreciseDepthSource.
    uint8_t flags = 0;
    uint32_t color_fmts[4] = {};
    bool operator==(const InPassMatPsoKey& o) const {
      return fn_id == o.fn_id && target_slot == o.target_slot &&
             sample_count == o.sample_count && flags == o.flags &&
             color_fmts[0] == o.color_fmts[0] &&
             color_fmts[1] == o.color_fmts[1] &&
             color_fmts[2] == o.color_fmts[2] &&
             color_fmts[3] == o.color_fmts[3];
    }
  };
  struct InPassMatPsoKeyHash {
    size_t operator()(const InPassMatPsoKey& k) const {
      size_t h = size_t(k.fn_id) | (size_t(k.target_slot) << 8) |
                 (size_t(k.sample_count) << 16) | (size_t(k.flags) << 24);
      for (uint32_t i = 0; i < 4; ++i) {
        h = h * 1000003u ^ size_t(k.color_fmts[i]);
      }
      return h;
    }
  };
  std::unordered_map<InPassMatPsoKey, void*, InPassMatPsoKeyHash>
      inpass_mat_pipelines_;
  std::unordered_map<uint64_t, void*> direct_raw_color_pipelines_;
  void* inpass_color_no_depth_state_ = nullptr;
  void* inpass_depth_write_state_ = nullptr;
  void* inpass_stencil_clear_state_ = nullptr;
  void* EnsureInPassMatPipeline(const InPassMatPsoKey& key);
  bool EnsureInPassDepthStencilStates();

 public:
  // Clears the stencil of the open pass to 0. Changes the pipeline and the
  // fixed-function state of the encoder.
  bool EncodeStencilClearInPass(MetalEncodeStream& stream,
                                const metal::MetalPassLayout& layout);
  // Whether the draw being prepared, whose overwrite has been set, does nothing
  // but clear the stencil of all the depth buffer holds. The depth buffer is
  // up to date then, and only the stencil of the returned texture has to be
  // cleared.
  void* PrepareStencilClear(const float rect[4]);
  void NotePackCensusSwap() { ++pack_census_.frames; }
  // Raster-view traffic by render-target pair (pass census only): packs of
  // another attachment's tiles forced by binding `dest`, and materializes
  // into `dest` keyed by the attachment that last packed those tiles
  // (0 = canonical written by a resolve, a clear or unknown).
  struct RasterPairKey {
    uint64_t dest = 0;
    uint64_t source = 0;
    bool materialize = false;
    bool operator==(const RasterPairKey& o) const {
      return dest == o.dest && source == o.source &&
             materialize == o.materialize;
    }
  };
  struct RasterPairKeyHash {
    size_t operator()(const RasterPairKey& k) const {
      return size_t(k.dest * 1000003u ^ k.source * 31u ^ uint64_t(k.materialize));
    }
  };
  struct RasterPairCount {
    uint64_t ops = 0, tiles = 0;
  };
  std::unordered_map<RasterPairKey, RasterPairCount, RasterPairKeyHash>
      raster_pair_census_;
  // Per EDRAM tile: the attachment whose pack last wrote canonical there.
  std::vector<uint64_t> census_last_packer_;
  void NoteRasterPairs(
      uint64_t dest,
      const std::vector<MetalEdramAuthorityTracker::SyncOperation>& operations);
  std::string FormatRasterPairCensus(bool reset);
 private:

  // Materialize pipeline (canonical words -> host RGBA8Unorm attachment). Built
  // lazily; retained. See metal_kernel_conformance_test.mm for the proven kernel.
  void* canonical_materialize_library_ = nullptr;   // id<MTLLibrary>.
  // Compute pipelines (id<MTLComputePipelineState>) of kernels that are
  // compiled for each kind of work they do: what a kernel would otherwise test
  // for every pixel is a function constant. By name, constant index and value.
  std::map<std::tuple<std::string_view, uint32_t, uint32_t>, void*>
      shaped_kernels_;
  // `name` must be a literal. Null if it fails.
  void* ShapedKernel(std::string_view name, uint32_t constant_index,
                     uint32_t shape);
  // kSurfaceShape in metal_edram_msl.cc.
  uint32_t SurfaceShape(RenderTargetKey key, uint32_t fill_axes) const;
  // Real 2x/4x color conversion pipelines. Materialize PSOs are keyed by host
  // pixel format and sample count; the texture2d_ms pack kernel is generic.
  std::unordered_map<uint64_t, void*>
      canonical_color_msaa_materialize_pipelines_;
  std::unordered_map<uint64_t, void*> canonical_resolve_pipelines_;
  // Lever 2 attachment clear PSOs keyed by host pixel format and samples.
  std::unordered_map<uint64_t, void*> attachment_clear_pipelines_;
  std::unordered_map<uint32_t, void*> attachment_depth_clear_pipelines_;
  void* attachment_depth_clear_dss_ = nullptr;
  // Hardware VRS (MTLRasterizationRateMap) resources (XE_METAL_VRS).
  struct VrsMapEntry {
    void* rate_map = nullptr;     // id<MTLRasterizationRateMap>, retained.
    void* param_buffer = nullptr; // id<MTLBuffer>, retained.
    uint32_t phys_w = 0;
    uint32_t phys_h = 0;
  };
  std::unordered_map<uint64_t, VrsMapEntry> vrs_map_cache_;
  std::unordered_map<uint64_t, void*> vrs_expand_scratch_textures_;
  void* vrs_library_ = nullptr;
  void* vrs_resolve_color_cs_pipeline_ = nullptr;
  std::unordered_map<uint64_t, void*> vrs_resolve_color_fs_pipelines_;
  std::unordered_map<uint64_t, void*> vrs_resolve_depth_fs_pipelines_;
  void* vrs_expand_color_cs_pipeline_ = nullptr;
  void* vrs_expand_depth_fs_pipeline_ = nullptr;
  void* vrs_expand_stencil_fs_pipeline_ = nullptr;
  void* vrs_expand_depth_dss_ = nullptr;
  bool EnsureVrsPipelines();
  void* GetOrCreateVrsResolveColorFsPipeline(uint64_t pixel_format);
  void* GetOrCreateVrsResolveDepthFsPipeline(uint64_t pixel_format);
  const VrsMapEntry* GetOrCreateVrsMap(uint32_t logical_w, uint32_t logical_h,
                                       uint32_t mode);
  // Its compute form for single-sample attachments (one generic kernel).
  void* attachment_clear_cs_pipeline_ = nullptr;
  void* canonical_depth_raw_resolve_pipeline_ = nullptr;
  // Compute twins of the snapshot resolve passes.
  void* canonical_color_snapshot_cs_pipeline_ = nullptr;
  void* canonical_depth_snapshot_cs_pipeline_ = nullptr;
  void* canonical_depth_raw_rgba8_cs_pipeline_ = nullptr;
  // Direct colour resolve: the source attachment and texture while a scope
  // is open, and the 8 variant kernels (index = (raw<<2) | (is64<<1) | ms).
  struct DirectColorSourceInfo {
    uint32_t rt_format = 0;
    uint32_t src_base = 0;
    uint32_t src_pitch = 0;
    uint32_t src_msaa = 0;
  };
  void* direct_color_source_ = nullptr;   // MetalRenderTarget*
  void* direct_color_texture_ = nullptr;  // id<MTLTexture>, retained if owned
  bool direct_color_texture_owned_ = false;
  bool direct_color_ms_ = false;
  bool direct_color_same_layout_ = false;
  uint32_t direct_color_variant_ = 0;  // 0..7
  DirectColorSourceInfo direct_color_source_info_{};
  void* direct_color_cs_pipelines_[8] = {};
  std::unordered_map<uint64_t, void*> direct_color_fs_pipelines_;
  std::unordered_map<uint64_t, void*> direct_depth_fs_pipelines_;
  void* direct_color_packed_pipelines_[8] = {};
  void* canonical_color_packed_resolve_pipeline_ = nullptr;
  // Resolve forwarding variants of the scatter kernels.
  void* direct_color_packed_fwd_pipelines_[8] = {};
  void* canonical_color_packed_fwd_pipeline_ = nullptr;
  void* canonical_depth_raw_fwd_pipeline_ = nullptr;
  // Fused snapshot + scatter (+ forward) resolve pipelines.
  void* direct_color_fused_pipelines_[8] = {};
  void* direct_color_fused_fwd_pipelines_[8] = {};
  void* canonical_color_fused_pipeline_ = nullptr;
  void* canonical_dxt3a_1111_pipeline_ = nullptr;
  void* canonical_color_fused_fwd_pipeline_ = nullptr;
  void* canonical_depth_fused_pipeline_ = nullptr;
  void* canonical_depth_fused_fwd_pipeline_ = nullptr;
  // Direct depth resolve: authoritative depth attachment + lazy stencil view.
  void* direct_depth_source_ = nullptr;   // MetalRenderTarget*
  void* direct_depth_texture_ = nullptr;  // id<MTLTexture>, unretained
  void* direct_depth_stencil_ = nullptr;  // id<MTLTexture>, retained
  bool direct_depth_ms_ = false;
  void* direct_depth_cs_pipelines_[2] = {};
  void* direct_depth_raw_rgba8_cs_pipelines_[2] = {};
  void* direct_depth_raw_pipelines_[2] = {};
  void* direct_depth_raw_fwd_pipelines_[2] = {};
  void* direct_depth_fused_pipelines_[2] = {};
  void* direct_depth_fused_fwd_pipelines_[2] = {};
  void* EnsureDirectDepthStencilView();
  void* canonical_resolve_clear_pipeline_ = nullptr;
  void* canonical_clear_tiles_pipeline_ = nullptr;
  bool EnsureCanonicalMaterializePipeline();
  // The canonical library's kernel `name` into `slot`, once.
  bool EnsureComputePipeline(void*& slot, const char* name);
  // The newest-value attachment of the span's first tile, if it holds every
  // tile of the span to the left of its column `right`; 0 otherwise.
  MetalEdramAuthorityTracker::AttachmentId SpanNewestAttachment(
      uint32_t span_base, uint32_t row_length, uint32_t rows,
      uint32_t span_pitch, uint32_t right) const;
  // The attachment a resolve clear of the span may clear in place: it holds the
  // newest value of the whole span, has the clear's surface layout, and
  // contains the host rectangle. False if there is none.
  struct ClearAttachment {
    MetalEdramAuthorityTracker::AttachmentId id;
    MetalRenderTarget* target;
    void* texture;  // The one draws go to: 2x/4x where the target has it.
    bool ms;
    uint32_t x, y, width, height;  // Host pixels.
  };
  bool FindClearAttachment(const void* command_buffer, bool is_depth,
                           uint32_t span_base, uint32_t row_length_used,
                           uint32_t rows, uint32_t span_pitch,
                           uint32_t base_tiles, uint32_t surface_pitch_tiles,
                           uint32_t msaa_samples, uint32_t source_x,
                           uint32_t source_y, uint32_t width, uint32_t height,
                           ClearAttachment* out);
  // Resolve forwarding: the *_fwd kernels' texture and parameter bindings on a
  // compute encoder.
  void BindResolveForward(void* encoder, ResolveForward& forward);
  void* EnsureCanonicalColorMsaaMaterializePipeline(
      MetalRenderTarget* render_target);
  // Moves tiles between a single-sample color target and canonical EDRAM: into
  // EDRAM (pack), or back into the target (materialize).
  bool EncodeCanonicalColorRange(const void* command_buffer,
                                 RenderTarget* render_target,
                                 uint32_t start_tiles, uint32_t end_tiles,
                                 bool pack);
  // The same materialize as a fragment pass, for a single-sample target
  // created without ShaderWrite so Apple GPUs can keep it losslessly
  // compressed (metal_rt_compressible, default on).
  bool EncodeCanonicalColorFragmentMaterialize(const void* command_buffer,
                                               RenderTarget* render_target,
                                               uint32_t start_tiles,
                                               uint32_t end_tiles);
  bool EncodeCanonicalColorMsaaMaterialize(const void* command_buffer,
                                           RenderTarget* render_target,
                                           uint32_t start_tiles,
                                           uint32_t end_tiles);
  bool EncodeCanonicalColorMsaaPack(const void* command_buffer,
                                    RenderTarget* render_target,
                                    uint32_t start_tiles,
                                    uint32_t end_tiles);
  // Copies the already-physical-order snapshot to the private canonical buffer.
  bool RestoreCanonicalEdram(const void* snapshot);

  void* presentable_color_target_ = nullptr;  // borrowed from a render target.
  // The render target presentable_color_target_ belongs to.
  MetalRenderTarget* presentable_color_rt_ = nullptr;

  // Reinterpret transfer pipelines (lazily built; retained).
  void* transfer_c2d_pipeline_ = nullptr;     // id<MTLRenderPipelineState>.
  void* transfer_c2d_depth_state_ = nullptr;  // id<MTLDepthStencilState>.
  // Stencil bit-plane rebuild (one masked REPLACE pass per bit; Metal has no
  // shader stencil export). States shared by the c2d and x2x paths.
  void EnsureStencilBitStates();
  void* transfer_c2d_sten_pipeline_ = nullptr;  // id<MTLRenderPipelineState>.
  void* transfer_x2x_sten_pipeline_ = nullptr;  // id<MTLRenderPipelineState>.
  void* stencil_bit_states_[8] = {};            // id<MTLDepthStencilState>.
  // General color->color transfer: encode source texel to the raw EDRAM word
  // (per source host format), decode to the dest format, with the x2x tile
  // remap — covers format reinterprets the specific handlers don't (7e3).
  void PerformColorConvertTransfer(const void* command_buffer,
                                   RenderTarget* source_rt,
                                   RenderTarget* dest_rt,
                                   const Transfer& transfer);
  void* transfer_conv_library_ = nullptr;  // id<MTLLibrary>.
  std::unordered_map<uint64_t, void*> transfer_conv_pipelines_;
  // Cross-MSAA same-format transfer pipelines: depth (one) and color (keyed
  // by dest MTLPixelFormat).
  void* transfer_x2x_library_ = nullptr;        // id<MTLLibrary>.
  void* transfer_x2x_depth_pipeline_ = nullptr; // id<MTLRenderPipelineState>.
  void* transfer_x2x_depth_state_ = nullptr;    // id<MTLDepthStencilState>.
  std::unordered_map<uint64_t, void*> transfer_x2x_color_pipelines_;
  void* transfer_d2c_pipeline_ = nullptr;     // id<MTLRenderPipelineState>.
  // Pending aliased depth merge (AreAliasedDepthWritesSupported): the color
  // owner, the writable depth target at its base and the tiles drawn.
  struct AliasedDepthMerge {
    bool pending = false;
    RenderTargetKey color;
    RenderTargetKey depth;
    uint32_t start_tiles = 0;
    uint32_t end_tiles = 0;
  };
  AliasedDepthMerge aliased_depth_merge_;
  // The aliased depth target's range to synchronize with the canonical EDRAM
  // in the next PrepareCurrentRasterViews (the first draw of a merge).
  struct {
    bool valid = false;
    uint32_t start_tiles = 0;
    uint32_t end_tiles = 0;
  } aliased_depth_sync_;
  void* aliased_depth_merge_pipeline_ = nullptr;  // id<MTLRenderPipelineState>.
  uint64_t aliased_depth_merges_ = 0;
  // Color reinterpret transfers (BGRA8 <-> R32Float containers of one word).
  void* transfer_reint_c2f_pipeline_ = nullptr;  // id<MTLRenderPipelineState>.
  void* transfer_reint_f2c_pipeline_ = nullptr;  // id<MTLRenderPipelineState>.
  void* resolve_c2f_pipeline_ = nullptr;      // id<MTLRenderPipelineState>.
  void* resolve_d2f_pipeline_ = nullptr;      // id<MTLRenderPipelineState>.
  void* clear_color_pipeline_ = nullptr;      // id<MTLRenderPipelineState>.
  void* clear_gamma_color_pipeline_ = nullptr;  // id<MTLRenderPipelineState>.
  void* clear_depth_pipeline_ = nullptr;      // id<MTLRenderPipelineState>.
  void* clear_depth_state_ = nullptr;         // id<MTLDepthStencilState>.

  // Resolve-copy sampling pass (replaces per-tile blits: hundreds of
  // copyFromTexture calls created a driver texture view EACH — the #2 cost
  // center in gameplay profiles). Pipelines cached per dest pixel format.
  void* resolve_copy_library_ = nullptr;  // id<MTLLibrary>.
  std::unordered_map<uint64_t, void*> resolve_copy_pipelines_;

  struct SnapshotVariant {
    void* texture = nullptr;    // id<MTLTexture> (2DArray), retained.
    void* view_2d = nullptr;    // optional id<MTLTexture> (2D view), retained.
    void* bgra_view = nullptr;  // optional id<MTLTexture> (BGRA swizzle view).
    uint32_t width = 0;
    uint32_t height = 0;
    uint64_t pixel_format = 0;
    uint64_t last_use_seq = 0;
  };
  struct Snapshot {
    void* texture = nullptr;    // id<MTLTexture> (2DArray), retained.
    void* view_2d = nullptr;    // optional id<MTLTexture> (2D view), retained.
    void* bgra_view = nullptr;  // optional id<MTLTexture> (BGRA swizzle view).
    bool active_bgra_swizzle = false;
    uint32_t width = 0;
    uint32_t height = 0;
    uint64_t pixel_format = 0;
    uint32_t guest_bytes_per_texel = 0;
    // Bounded spare textures at different (width, height, format) for this
    // guest base so transient EDRAM resolve pools that alternate sizes do not
    // allocate/clear/retire textures every frame.
    std::vector<SnapshotVariant> spares;
  };
  // Keyed by (dest_base << 1) | is_r32f — color and depth snapshots at the
  // same guest base coexist (JC2 resolves both to one base). Assembly
  // snapshots (draw resolution scaling) also carry kAssemblySnapshotKeyFlag.
  std::unordered_map<uint64_t, Snapshot> resolve_snapshots_;
  // Reverse lookup from active Snapshot::texture (backing) -> snap_key for O(1)
  // swizzle-state updates inside ResolveCanonicalToSnapshot.
  std::unordered_map<void*, uint64_t> snapshot_key_by_texture_;
  void* EnsureSnapshotBgraView(Snapshot& slot);
  // NoteSnapshotStripContinuation: confirmed snapshot key -> {width, full height}.
  std::unordered_map<uint64_t, std::pair<uint32_t, uint32_t>>
      snapshot_strip_heights_;
  // Unconfirmed strip-continuation candidates observed before the parent base
  // has been fetched; promoted in EnsureResolveSnapshot only once fetch
  // evidence proves the parent is sampled taller than its own resolve height
  // and the strip base is not sampled independently.
  struct SnapshotStripCandidate {
    uint32_t width = 0;
    uint32_t full_height = 0;
    uint32_t strip_base = 0;
  };
  std::unordered_map<uint64_t, SnapshotStripCandidate>
      snapshot_strip_candidates_;
  static constexpr uint64_t kAssemblySnapshotKeyFlag = uint64_t(1) << 40;
  static constexpr uint64_t kRawDepthSnapshotKeyFlag = uint64_t(1) << 41;
  // The snapshot texture at `snap_key`, created or replaced (exact-size reuse,
  // in-flight-safe retirement) at the draw resolution scale.
  bool CompressSnapshotsEnabled() const;
  uint64_t SnapshotSpareBudgetBytes() const;
  void ReleaseSnapshotVariant(const SnapshotVariant& variant);
  uint64_t TrimColdSnapshotSparesToBudget(uint64_t protected_key,
                                          uint64_t budget);
  void TrimColdSnapshotSpares(uint64_t protected_key);
  uint64_t snapshot_spare_use_seq_ = 0;
  void* EnsureSnapshotTexture(uint64_t snap_key, uint32_t width,
                              uint32_t height, uint64_t pixel_format,
                              bool skip_initial_clear = false,
                              uint32_t guest_bytes_per_texel = 0);

  // Same-frame c2d->d2c ping-pong detection (Sonic's DoF bit-transport: a
  // color key lends tiles to a depth key, one depth pass writes a packed
  // vector map, the SAME color key takes the tiles back and the shader
  // decodes the raw bits). Keyed by the depth RenderTarget; records who lent
  // the tiles and when. The d2c transfer runs the REAL bit transport only
  // for this pattern — everywhere else it keeps the key-local-persistence
  // SKIP (JC2 casino dst-blend, SF4: real bits regress both).
  // Stage C: key-identity d2c lineage (replaces the pointer-keyed
  // C2dPingPong tracker — RT addresses recycle; keys do not). Maintained
  // centrally in RecordTransition (c2d records; other kinds supersede their
  // overlap; the d2c branch itself consumes-then-supersedes so its own
  // manifest record cannot self-destroy the lineage it classifies against).
  MetalD2cLineage d2c_lineage_;

  // Transitions are classified (RecordTransition); nothing retains them. A retained manifest
  // vector grew ~1.5 KB per frame for the life of the process (2026-09-26).
  uint32_t transition_counter_ = 0;

  // Snapshot textures retired mid-frame (grown), held retained until the frame
  // GPU work finishes so in-flight draws don't dereference freed memory. Drained
  // by DrainDeferredReleases() once the submissions encoded against them
  // complete (tagged with the last submission that may reference them).
  std::vector<std::pair<uint64_t, void*>> deferred_texture_releases_;
  std::function<bool(void*)> deferred_release_guard_;
  std::function<void*(void*)> snapshot_texture_allocator_;
  std::function<void(void*)> snapshot_retire_callback_;

  // Scratch for GetResolveCopyRectanglesToDump.
  std::vector<ResolveCopyDumpRectangle> resolve_dump_rectangles_;
};

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_RENDER_TARGET_CACHE_H_
