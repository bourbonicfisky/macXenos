/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_DEPTH_SEMANTICS_FLAGS_H_
#define XENIA_GPU_METAL_METAL_DEPTH_SEMANTICS_FLAGS_H_

// The host-depth ownership predicate for implement-metal-depth-semantics, as a
// PURE function of its inputs so the L0 suite pins the full decision matrix
// without a device or environment.
//
// The two stages interlock: Stage A converts depth to guest-exact float24 IN
// the pixel shader, after which host depth carries no extra precision worth
// preserving; Stage B (XE_METAL_HOST_DEPTH) preserves host-precision depth
// across EDRAM aliasing, which is only meaningful when Stage A is NOT
// converting. The predicate therefore fails closed to false whenever the
// float24 PS mode is engaged — a misconfigured arm that sets both gates
// self-disables host-depth ownership rather than double-applying depth
// semantics (canary's exact rule: kD24FS8 && !convert_in_pixel_shader).

#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace metal {

// The canary-accurate host-depth ownership predicate (design decision 1):
// true exactly for 20e4 (kD24FS8) when float24 conversion is NOT performed in
// the pixel shader, and only while the Stage B gate is on. Never true for
// kD24S8 — unorm24 round-trips host float32 exactly within its precision, so
// there is no host precision to preserve (edge's unconditional-true is the
// over-trigger this deliberately avoids).
inline bool MetalHostDepthEncodingDifferent(
    bool host_depth_gate_enabled, xenos::DepthRenderTargetFormat format,
    bool f24_ps_engaged) {
  if (!host_depth_gate_enabled || f24_ps_engaged) {
    return false;
  }
  return format == xenos::DepthRenderTargetFormat::kD24FS8;
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_DEPTH_SEMANTICS_FLAGS_H_
