/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_SCALED_COVER_PREDICATE_H_
#define XENIA_GPU_METAL_METAL_SCALED_COVER_PREDICATE_H_

#include <cstdint>

#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace metal {

// EXPAND uses the same half-float texels and signed view as FLOAT. Keep this
// alias decision shared by snapshot matching and signed-float eligibility.
inline bool ScaledCoverRGBA16FloatFormat(xenos::TextureFormat format,
                                       bool expand_enabled) {
  return format == xenos::TextureFormat::k_16_16_16_16_FLOAT ||
         (expand_enabled &&
          format == xenos::TextureFormat::k_16_16_16_16_EXPAND);
}

// Packed 2:10:10:10 formats backed by an RGB10A2Unorm snapshot. Metal has no
// RGB10A2Snorm format, so both signed and unsigned RAM uploads share the same
// RGB10A2Unorm view.
inline bool ScaledCoverPackedColorFormat(xenos::TextureFormat format,
                                         bool packed_color_enabled) {
  return packed_color_enabled &&
         (format == xenos::TextureFormat::k_2_10_10_10 ||
          format == xenos::TextureFormat::k_2_10_10_10_AS_16_16_16_16);
}

// Formats whose RAM upload uses a single Metal texture view for both unsigned
// and signed fetches (no SNORM view exists in Metal).
inline bool ScaledCoverFetchHasNoSnormView(xenos::TextureFormat format,
                                           bool expand_enabled,
                                           bool packed_color_enabled) {
  return ScaledCoverRGBA16FloatFormat(format, expand_enabled) ||
         format == xenos::TextureFormat::k_32_FLOAT ||
         ScaledCoverPackedColorFormat(format, packed_color_enabled);
}

// Scaled-cover serving (implement-metal-draw-resolution-scaling): at a draw
// resolution scale, a RAM-backed color resolve's guest RAM holds the
// representative pixels of its snapshot, so while the registration is live
// (no later writer has overlapped its watched guest range, which retires it)
// the snapshot is the same content at higher resolution. This predicate decides
// when a fetch that would read that RAM may read the snapshot instead: the
// fetch must sample exactly the snapshot's surface (shape, pitch, no mips,
// format representation, endian), and every row it reads must have been
// written by resolves since the snapshot texture was created. Device-free so
// the decision is unit-testable; evaluated only inside ClassifyResolvedFetch.
struct ScaledCoverInputs {
  bool scaled_session = false;
  bool rt_is_depth = false;
  bool ram_backed = false;
  bool is_signed = false;
  // The snapshot's pixel format holds the fetch format's texel values (same
  // representation the RAM upload decodes to).
  bool snapshot_format_matches_fetch = false;
  bool fetch_tiled = false;
  xenos::DataDimension fetch_dimension = xenos::DataDimension::k1D;
  bool fetch_stacked = false;
  uint32_t fetch_mip_min_level = 0;
  uint32_t fetch_mip_max_level = 0;
  uint32_t fetch_width = 0;
  uint32_t fetch_height = 0;
  uint32_t fetch_pitch_texels = 0;
  // The snapshot texture's extent in guest pixels.
  uint32_t snapshot_width = 0;
  uint32_t snapshot_height = 0;
  // Guest rows from the top of the snapshot written by resolves (the base
  // resolve and joined strips) since the texture was created.
  uint32_t rows_written = 0;
  uint32_t fetch_endianness = 0;
  uint32_t wb_endian = 0;
  // Not a condition: which snapshot the inputs describe, the base's own
  // registration or the column assembly at the base (serve routing only).
  bool from_assembly = false;
  // Scaled raw packed D24S8/D24FS8 RGBA8Unorm companion of a depth resolve
  // (e.g. Far Cry 3 / GTA IV restoring depth+stencil as k_8_8_8_8 color).
  bool from_raw_depth = false;
  // The fetch may read only the top rows of a taller snapshot (served through
  // a fetch-sized fitted copy). Resolve rectangles are 8-pixel aligned, so a
  // 320x180 texture is resolved as 320x184: its RAM rows are the snapshot's
  // top 180 rows at the same pitch. Set by the caller only when a fitted view
  // can be served (not for column assemblies).
  bool allow_taller_snapshot = false;
  // The snapshot holds the fetch's bits, not its texel values, and is served
  // as a copy that reads them in the format of the fetch.
  bool reinterpret_bits = false;
  // Guest writeback pitch in texels when offset_x == 0 && offset_y == 0
  // (32-texel aligned on Xenos, e.g. 416 for a 400-wide resolve). Zero falls
  // back to snapshot_width.
  uint32_t wb_pitch_texels = 0;
};

// The fetch reads a strict top-left part of the snapshot, or its bits in
// another format, and must be served from a fitted view rather than the raw
// snapshot.
inline bool ScaledCoverNeedsFit(const ScaledCoverInputs& in) {
  return in.reinterpret_bits || in.fetch_width != in.snapshot_width ||
         in.fetch_height != in.snapshot_height;
}

inline bool ScaledCoverSnapshotEligible(const ScaledCoverInputs& in) {
  const uint32_t expected_pitch =
      in.wb_pitch_texels ? in.wb_pitch_texels : in.snapshot_width;
  return in.scaled_session &&
         (in.from_raw_depth ? in.rt_is_depth
                            : (!in.rt_is_depth && in.ram_backed)) &&
         !in.is_signed && in.snapshot_format_matches_fetch && in.fetch_tiled &&
         in.fetch_dimension == xenos::DataDimension::k2DOrStacked &&
         !in.fetch_stacked && in.fetch_mip_min_level == 0 &&
         in.fetch_mip_max_level == 0 &&
         (in.fetch_width == in.snapshot_width ||
          (in.allow_taller_snapshot && in.fetch_width &&
           in.fetch_width < in.snapshot_width &&
           in.snapshot_width - in.fetch_width < 8u)) &&
         (in.fetch_height == in.snapshot_height ||
          (in.allow_taller_snapshot && in.fetch_height &&
           in.fetch_height < in.snapshot_height)) &&
         in.fetch_pitch_texels == expected_pitch &&
         in.rows_written >= in.fetch_height &&
         in.fetch_endianness == in.wb_endian;
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_SCALED_COVER_PREDICATE_H_
