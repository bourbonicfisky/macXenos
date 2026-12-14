/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_BENCHMARKS_METAL_FUSED_PRESENT_H_
#define XENIA_GPU_BENCHMARKS_METAL_FUSED_PRESENT_H_

#include "xenia/gpu/metal/metal_gamma_ramp_shader.h"
#include "xenia/gpu/metal/metal_present_swizzle_shader.h"

namespace xe::gpu::metal {

// Candidate for RGBA8 array snapshots only. Keep the experimental entry point
// out of the renderer and share both operations with the production shaders.
inline NSString* FusedPresentSource() {
  return [[kMetalPresentSwizzleShader stringByAppendingString:kMetalGammaRampShader]
      stringByAppendingString:@R"METAL(
  fragment float4 xe_fused_present(XeGammaVOut in [[stage_in]],
                                   texture2d_array<float> src [[texture(0)]],
                                   const device uint* ramp [[buffer(0)]],
                                   constant uint& swz [[buffer(1)]]) {
    float4 c = src.read(uint2(in.pos.xy), 0, 0);
    return xe_gamma_apply(xe_swz_apply(c, swz), ramp);
  }
)METAL"];
}

}  // namespace xe::gpu::metal

#endif  // XENIA_GPU_BENCHMARKS_METAL_FUSED_PRESENT_H_
