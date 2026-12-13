/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_RT_INTERNAL_H_
#define XENIA_GPU_METAL_METAL_RT_INTERNAL_H_

// Internal helpers shared across the MetalRenderTargetCache translation units
// (metal_render_target_cache.mm, metal_rt_resolve.mm, metal_rt_vrs.mm).
// Objective-C++ only.

#import <Metal/Metal.h>

#include <cstdlib>
#include <cstring>

#include "xenia/base/logging.h"
#include "xenia/gpu/edram_layout.h"
#include "xenia/gpu/metal/metal_env_flags.h"
#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace metal {

// Sample-space -> pixel shifts for a key (Xenos MSAA: 2x doubles vertical
// samples, 4x doubles both).
inline void GetMsaaShifts(uint32_t msaa_samples, uint32_t& x_shift,
                          uint32_t& y_shift) {
  EdramMsaaShifts shifts = GetEdramMsaaShifts(msaa_samples);
  x_shift = shifts.x;
  y_shift = shifts.y;
}

inline bool IsCanonicalColorFormatSupported(
    xenos::ColorRenderTargetFormat format) {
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

inline bool IsCanonicalColorRawViewFormat(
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

inline MTLPixelFormat CanonicalColorSyncPixelFormat(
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

inline id<MTLTexture> GetCanonicalColorSyncTexture(
    id<MTLTexture> storage_texture, xenos::ColorRenderTargetFormat format) {
  if (!storage_texture || !IsCanonicalColorRawViewFormat(format)) {
    return storage_texture;
  }
  return [storage_texture
      newTextureViewWithPixelFormat:CanonicalColorSyncPixelFormat(
                                        format, storage_texture.pixelFormat)];
}

inline uint32_t ParseMetalVrsMode() {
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

inline bool IsVrsSupportedColorFormat(MTLPixelFormat fmt,
                                      bool allow_float32_filter) {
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

inline bool PackFillHpoEnabled() {
  static const bool s_enabled =
      ParseMetalEnvironmentFlag(std::getenv("XE_METAL_PACK_FILL_HPO"), true);
  return s_enabled;
}

inline bool ResolveFillHpoEnabled() {
  static const bool s_enabled =
      ParseMetalEnvironmentFlag(std::getenv("XE_METAL_RESOLVE_FILL_HPO"), true);
  return s_enabled;
}

// Defined in metal_render_target_cache.mm.
bool MsaaStencilExtract(id<MTLDevice> device);

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_RT_INTERNAL_H_
