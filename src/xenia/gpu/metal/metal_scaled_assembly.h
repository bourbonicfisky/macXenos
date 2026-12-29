/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_SCALED_ASSEMBLY_H_
#define XENIA_GPU_METAL_METAL_SCALED_ASSEMBLY_H_

#include <algorithm>
#include <cstdint>
#include <vector>

#include "xenia/gpu/texture_address.h"

namespace xe {
namespace gpu {
namespace metal {

// Draw resolution scaling: a scene too large for EDRAM is drawn in tiles, and
// each tile is resolved into its part of one destination. The scaled copy of
// the whole destination is its assembly.

// Whether a resolve at x = 0 is a part of a wider destination. A pitch is a
// multiple of 32 texels, so less than that beside the resolve is padding.
inline bool IsScaledAssemblyColumn(uint32_t dest_pitch, uint32_t width) {
  return dest_pitch >= width + 32;
}

// Finds the texel of the destination whose tiled address is `delta` bytes after
// its start: a tile beside the first one, or one in a later row of tiles, all of
// which are first_rows high except the last. False for the start itself.
inline bool FindScaledAssemblyPiece(uint32_t delta, uint32_t dest_pitch,
                                    uint32_t bpp_log2, uint32_t first_rows,
                                    uint32_t rows, uint32_t* x_out,
                                    uint32_t* y_out) {
  if (!delta) {
    return false;
  }
  for (uint32_t y = 0; !y || y < rows; y += first_rows) {
    for (uint32_t x = 0; x < dest_pitch; x += 32) {
      if (uint32_t(texture_address::Tiled2D(int32_t(x), int32_t(y), dest_pitch,
                                            bpp_log2)) == delta) {
        *x_out = x;
        *y_out = y;
        return true;
      }
    }
    if (!first_rows || (first_rows & 31)) {
      return false;
    }
  }
  return false;
}

// The rows of each 32-texel column of an assembly that resolves have written,
// counted from the top without a gap.
class ScaledAssemblyCoverage {
 public:
  void Reset(uint32_t width) { rows_.assign((width + 31) / 32, 0); }

  void AddPiece(uint32_t x, uint32_t y, uint32_t width, uint32_t height) {
    ForEachColumn(x, width, [&](uint32_t& rows) {
      if (y <= rows) {
        rows = std::max(rows, y + height);
      }
    });
  }

  // The piece holds something that guest memory doesn't.
  void RemovePiece(uint32_t x, uint32_t y, uint32_t width) {
    ForEachColumn(x, width, [&](uint32_t& rows) { rows = std::min(rows, y); });
  }

  uint32_t rows() const {
    return rows_.empty() ? 0 : *std::min_element(rows_.begin(), rows_.end());
  }

 private:
  template <typename Fn>
  void ForEachColumn(uint32_t x, uint32_t width, Fn&& fn) {
    const size_t end = std::min<size_t>((x + width + 31) / 32, rows_.size());
    for (size_t i = x / 32; i < end; ++i) {
      fn(rows_[i]);
    }
  }

  std::vector<uint32_t> rows_;
};

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_SCALED_ASSEMBLY_H_
