/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/draw_util.h"

namespace xe::gpu {

TEST_CASE("Only draws that can't write anything are taken as such",
          "[l0][draw_util]") {
  reg::RB_DEPTHCONTROL depth = {};
  // No depth, no stencil: up to the colour mask.
  CHECK_FALSE(draw_util::CanDrawChangeRenderTargets(depth, 0));
  CHECK(draw_util::CanDrawChangeRenderTargets(depth, 0x1000));
  // A depth test that writes nothing.
  depth.z_enable = 1;
  depth.zfunc = xenos::CompareFunction::kLessEqual;
  CHECK_FALSE(draw_util::CanDrawChangeRenderTargets(depth, 0));
  CHECK(draw_util::CanDrawChangeRenderTargets(depth, 0xF));
  depth.z_write_enable = 1;
  CHECK(draw_util::CanDrawChangeRenderTargets(depth, 0));
  // Nothing passes.
  depth.zfunc = xenos::CompareFunction::kNever;
  CHECK_FALSE(draw_util::CanDrawChangeRenderTargets(depth, 0xF));
  // The stencil can be written where the depth test fails.
  depth.stencil_enable = 1;
  CHECK(draw_util::CanDrawChangeRenderTargets(depth, 0));
}

}  // namespace xe::gpu
