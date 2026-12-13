/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_EDRAM_MSL_H_
#define XENIA_GPU_METAL_METAL_EDRAM_MSL_H_

namespace xe {
namespace gpu {
namespace metal {

// The canonical color/depth/stencil EDRAM materialize/pack MSL, extracted as a
// SHARED production source. It is compiled verbatim by BOTH the conformance harness
// (metal_kernel_conformance_test.mm, which appends its extra kernels after it)
// and the live render-target cache's cross-MSAA path, so the tested helpers and
// the live path are byte-identical and cannot drift -- the ladder's core
// guarantee. Every function here is proven by the [l1][metal][...][depth] cases:
// float24 over the full [0,2) via *0.5//*2, unorm24 exact incl. near-1.0, the
// complete (d24<<8)|stencil word via bit-plane stencil, per-sample 4x, and the
// mixed 4x->1x->4x cross-MSAA chain.
//
// Self-contained (has the metal_stdlib prelude, the shared addresser, and
// SurfaceParams) so it compiles as a standalone MTLLibrary for the live path.
//
// SurfaceParams.is_depth encodes BOTH depth-ness and the guest format for the
// depth kernels: 2 = float24 (kD24FS8, [0,2) via *0.5//*2), 1 = unorm24
// (kD24S8, [0,1]); any nonzero value triggers the 40-column depth swap in the
// addresser. Color kernels pass is_depth = 0.
extern const char kEdramMsl[];

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_EDRAM_MSL_H_
