/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_STRIP_PARENT_H_
#define XENIA_GPU_METAL_METAL_STRIP_PARENT_H_

#include <cstdint>

namespace xe {
namespace gpu {
namespace metal {

// Candidate parent snapshot evaluated by FindContainingSnapshot.
struct StripParentCandidate {
  uint32_t base = 0;
  uint32_t width = 0;
  uint32_t height = 0;
  uint64_t pixel_format = 0;
  uint32_t bytes_per_texel = 4;
};

// Evaluates whether `candidate` can hold a vertical strip starting at
// `dest_base` of `pixel_format` and `strip_width x strip_height`. On a match,
// writes the strip's start row (in guest pixels) to `*strip_y_out` and returns
// true.
inline bool StripParentMatches(const StripParentCandidate& candidate,
                               uint32_t dest_base, uint64_t pixel_format,
                               uint32_t strip_width, uint32_t strip_height,
                               bool match_format, bool match_geometry,
                               uint32_t* strip_y_out) {
  if (match_format && candidate.pixel_format != pixel_format) {
    return false;
  }
  if (match_geometry && strip_width && candidate.width != strip_width) {
    return false;
  }
  if (!candidate.width || !candidate.height || !candidate.bytes_per_texel ||
      dest_base <= candidate.base) {
    return false;
  }
  const uint64_t row_bytes =
      uint64_t(candidate.width) * candidate.bytes_per_texel;
  const uint64_t extent = row_bytes * candidate.height;
  const uint64_t offset = uint64_t(dest_base - candidate.base);
  if (offset >= extent || (offset % row_bytes) != 0) {
    return false;
  }
  const uint32_t strip_y = uint32_t(offset / row_bytes);
  if (match_geometry && strip_height &&
      strip_y + strip_height > candidate.height) {
    return false;
  }
  if (strip_y_out) {
    *strip_y_out = strip_y;
  }
  return true;
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_STRIP_PARENT_H_
