/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_scaled_assembly.h"

#include "third_party/catch/include/catch.hpp"

namespace xe {
namespace gpu {
namespace metal {
namespace {

TEST_CASE("A narrow destination's padding is not another column",
          "[metal][draw_resolution_scale]") {
  CHECK_FALSE(IsScaledAssemblyColumn(704, 680));  // MLB 2K7's shadow map
  CHECK_FALSE(IsScaledAssemblyColumn(1280, 1280));
  CHECK(IsScaledAssemblyColumn(1280, 640));
  CHECK(IsScaledAssemblyColumn(1280, 1248));
}

TEST_CASE("Tiles of a scaled assembly are placed by their address",
          "[metal][draw_resolution_scale]") {
  uint32_t x = 0, y = 0;
  auto find = [&](uint32_t delta, uint32_t first_rows, uint32_t rows,
                  uint32_t bpp_log2 = 2) {
    x = y = 0;
    return FindScaledAssemblyPiece(delta, 1280, bpp_log2, first_rows, rows, &x,
                                   &y);
  };
  // FIFA Street 3: 640x384 at 11793000 and 117A7000, 640x336 at 11973000 and
  // 11987000.
  REQUIRE(find(0x117A7000 - 0x11793000, 384, 720));
  CHECK((x == 640 && y == 0));
  REQUIRE(find(0x11973000 - 0x11793000, 384, 720));
  CHECK((x == 0 && y == 384));
  REQUIRE(find(0x11987000 - 0x11793000, 384, 720));
  CHECK((x == 640 && y == 384));
  // Without a fetch that reads further down, what follows the first row of
  // tiles is a destination of its own.
  CHECK_FALSE(find(0x11973000 - 0x11793000, 384, 384));
  // 64 bits per texel, and a third row of tiles.
  REQUIRE(find(0x28000, 256, 720, 3));
  CHECK((x == 640 && y == 0));
  REQUIRE(find(2 * 256 * 1280 * 8, 256, 720, 3));
  CHECK((x == 0 && y == 512));
  CHECK_FALSE(find(0, 384, 720));
  CHECK_FALSE(find(0x1234, 384, 720));
  // Rows of tiles start on a row of 32x32 texels.
  CHECK_FALSE(find(0x1C2000, 360, 720));
}

TEST_CASE("A scaled assembly is covered once all its tiles were written",
          "[metal][draw_resolution_scale]") {
  ScaledAssemblyCoverage coverage;
  CHECK(coverage.rows() == 0);
  coverage.Reset(1280);
  // The left column first, as FIFA Street 3 does.
  coverage.AddPiece(0, 0, 640, 384);
  coverage.AddPiece(0, 384, 640, 336);
  CHECK(coverage.rows() == 0);
  coverage.AddPiece(640, 0, 640, 384);
  CHECK(coverage.rows() == 384);
  coverage.AddPiece(640, 384, 640, 336);
  CHECK(coverage.rows() == 720);
  // A tile that guest memory doesn't hold.
  coverage.RemovePiece(640, 384, 640);
  CHECK(coverage.rows() == 384);
  // One below a gap doesn't count.
  coverage.Reset(1280);
  coverage.AddPiece(0, 0, 1280, 256);
  coverage.AddPiece(0, 512, 1280, 208);
  CHECK(coverage.rows() == 256);
}

}  // namespace
}  // namespace metal
}  // namespace gpu
}  // namespace xe
