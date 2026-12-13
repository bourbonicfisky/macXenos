/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// MetalEdramAuthorityTracker with ranges continuing past the last EDRAM tile.
// EDRAM addressing is circular (xenos.h): 4D5307F1 draws a 1120x720 2x MSAA
// depth buffer at tile 1008, whose last 220 tiles are tiles [0, 220), and
// resolves all of it for screen-space effects. The tracker used to clamp such
// a range at the last tile, so the depth in [0, 220) was never packed for the
// resolve, which read whatever other surface was there instead.

#include <cstdint>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/metal/metal_edram_authority.h"
#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace test {

namespace {

using Tracker = metal::MetalEdramAuthorityTracker;
constexpr uint32_t kTiles = xenos::kEdramTileCount;

// 4D5307F1's depth buffer: 14 tiles a row, 90 rows, from tile 1008.
constexpr uint32_t kDepthBase = 1008;
constexpr uint32_t kDepthEnd = kDepthBase + 14 * 90;
constexpr uint32_t kWrappedTiles = kDepthEnd - kTiles;

bool HeldBy(const Tracker& tracker, uint32_t tile, uint64_t attachment) {
  const Tracker::TileState& state = tracker.tile(tile);
  return state.location == Tracker::Location::kAttachment &&
         state.authority_attachment == attachment;
}

}  // namespace

TEST_CASE("EDRAM authority: a range past the last tile continues at tile 0",
          "[metal][edram-authority][wrap]") {
  REQUIRE(kWrappedTiles == 220);
  Tracker tracker;
  uint64_t order = 0;
  tracker.MarkAttachment(1, kDepthBase, kDepthEnd, ++order);
  for (uint32_t tile = 0; tile < kTiles; ++tile) {
    const bool in_depth = tile >= kDepthBase || tile < kWrappedTiles;
    INFO("tile " << tile);
    CHECK(HeldBy(tracker, tile, 1) == in_depth);
  }
}

TEST_CASE(
    "EDRAM authority: the depth past the last tile is packed for a "
    "resolve",
    "[metal][edram-authority][wrap]") {
  Tracker tracker;
  uint64_t order = 0;
  // The previous frame's color bin in [0, 1008), then the depth pass.
  tracker.MarkAttachment(2, 0, kDepthBase, ++order);
  tracker.MarkAttachment(1, kDepthBase, kDepthEnd, ++order);
  // The resolve of [1008, 2268), split at the end of EDRAM as the resolve
  // path does.
  std::vector<Tracker::SyncOperation> operations =
      tracker.SynchronizeCanonical(kDepthBase, kTiles, ++order);
  std::vector<Tracker::SyncOperation> wrapped =
      tracker.SynchronizeCanonical(0, kWrappedTiles, ++order);
  operations.insert(operations.end(), wrapped.begin(), wrapped.end());
  REQUIRE(operations.size() == 2);
  for (const Tracker::SyncOperation& operation : operations) {
    CHECK(operation.kind == Tracker::SyncKind::kPackToCanonical);
    CHECK(operation.attachment == 1);
    CHECK(operation.end_tiles <= kTiles);
  }
  CHECK(operations[0].start_tiles == kDepthBase);
  CHECK(operations[0].end_tiles == kTiles);
  CHECK(operations[1].start_tiles == 0);
  CHECK(operations[1].end_tiles == kWrappedTiles);
  // The color bin's tiles past the wrapped depth are still its own.
  CHECK(HeldBy(tracker, kWrappedTiles, 2));
}

TEST_CASE(
    "EDRAM authority: binding a range past the last tile packs, then "
    "materializes, both parts",
    "[metal][edram-authority][wrap]") {
  Tracker tracker;
  uint64_t order = 0;
  tracker.MarkAttachment(2, 0, kDepthBase, ++order);
  tracker.MarkCanonical(kDepthBase, kTiles, ++order);
  const std::vector<Tracker::SyncOperation> operations =
      tracker.SynchronizeAttachment(1, kDepthBase, kDepthEnd, ++order);
  REQUIRE(operations.size() == 3);
  // The color bin's data in [0, 220) goes to canonical first.
  CHECK(operations[0].kind == Tracker::SyncKind::kPackToCanonical);
  CHECK(operations[0].attachment == 2);
  CHECK(operations[0].start_tiles == 0);
  CHECK(operations[0].end_tiles == kWrappedTiles);
  // Then the depth buffer gets both of its parts.
  CHECK(operations[1].kind == Tracker::SyncKind::kMaterializeFromCanonical);
  CHECK(operations[1].attachment == 1);
  CHECK(operations[1].start_tiles == kDepthBase);
  CHECK(operations[1].end_tiles == kTiles);
  CHECK(operations[2].kind == Tracker::SyncKind::kMaterializeFromCanonical);
  CHECK(operations[2].attachment == 1);
  CHECK(operations[2].start_tiles == 0);
  CHECK(operations[2].end_tiles == kWrappedTiles);
  // Up to date: binding it again does nothing.
  const uint64_t version = tracker.version();
  CHECK(
      tracker.SynchronizeAttachment(1, kDepthBase, kDepthEnd, ++order).empty());
  CHECK(tracker.version() == version);
}

TEST_CASE("EDRAM authority: ranges within the EDRAM are unchanged",
          "[metal][edram-authority][wrap]") {
  Tracker tracker;
  uint64_t order = 0;
  tracker.MarkAttachment(3, 100, 200, ++order);
  for (uint32_t tile = 0; tile < kTiles; ++tile) {
    INFO("tile " << tile);
    CHECK(HeldBy(tracker, tile, 3) == (tile >= 100 && tile < 200));
  }
  const std::vector<Tracker::SyncOperation> operations =
      tracker.SynchronizeCanonical(0, kTiles, ++order);
  REQUIRE(operations.size() == 1);
  CHECK(operations[0].start_tiles == 100);
  CHECK(operations[0].end_tiles == 200);
}

TEST_CASE(
    "EDRAM authority: a range starting past the last tile and one "
    "longer than the EDRAM",
    "[metal][edram-authority][wrap]") {
  Tracker tracker;
  uint64_t order = 0;
  // A start in the next period wraps as a whole.
  tracker.MarkAttachment(4, kTiles + 10, kTiles + 20, ++order);
  for (uint32_t tile = 0; tile < kTiles; ++tile) {
    INFO("tile " << tile);
    CHECK(HeldBy(tracker, tile, 4) == (tile >= 10 && tile < 20));
  }
  // At most one EDRAM: every tile once.
  tracker.MarkAttachment(5, 5, 5 + 3 * kTiles, ++order);
  for (uint32_t tile = 0; tile < kTiles; ++tile) {
    INFO("tile " << tile);
    CHECK(HeldBy(tracker, tile, 5));
  }
  CHECK(tracker.SynchronizeCanonical(7, 7 + kTiles, ++order).size() == 2);
}

}  // namespace test
}  // namespace gpu
}  // namespace xe
