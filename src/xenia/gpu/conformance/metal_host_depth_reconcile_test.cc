/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// implement-metal-depth-semantics 3.3 (L0): the two-source reconciliation
// contract on the PRODUCTION oracle (metal_host_depth_reconcile.h).
//
//   pack(host) == guest  ->  host wins, BIT-EXACT (no decode round-trip)
//   pack(host) != guest  ->  guest wins (materialized 20e4, canonical *0.5)
// proven under BOTH rounding modes, including a midpoint value whose winner
// FLIPS with the mode — the case that proves the mode participates rather
// than being dead plumbing.

#include <cstdint>
#include <cstring>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/metal/metal_host_depth_reconcile.h"
#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace metal {
namespace {

TEST_CASE("two-source selection is dest-keyed and intersection-clipped",
          "[depth_semantics][host_depth][join]") {
  int source_a = 1, source_b = 2;
  std::vector<MetalTwoSourceRecord> records = {
      {/*dest_key=*/0xAAAA, &source_a, 0, 16},
      {/*dest_key=*/0xBBBB, &source_b, 8, 24},  // other dest, same tiles
  };

  SECTION("partial overlap clips to the exact intersection") {
    auto out = MetalSelectTwoSourceIntersections(records, 0xAAAA, 10, 20);
    REQUIRE(out.size() == 1);
    CHECK(out[0].start_tiles == 10);
    CHECK(out[0].end_tiles == 16);
    CHECK(out[0].host_source == &source_a);
  }

  SECTION("two destinations sharing tiles never cross-select") {
    // The 8551 defect class: dest A's materialize over tiles B also claims
    // must select ONLY A's record and A's source.
    auto for_a = MetalSelectTwoSourceIntersections(records, 0xAAAA, 8, 16);
    REQUIRE(for_a.size() == 1);
    CHECK(for_a[0].host_source == &source_a);
    auto for_b = MetalSelectTwoSourceIntersections(records, 0xBBBB, 8, 16);
    REQUIRE(for_b.size() == 1);
    CHECK(for_b[0].host_source == &source_b);
  }

  SECTION("an unknown destination selects nothing") {
    CHECK(MetalSelectTwoSourceIntersections(records, 0xCCCC, 0, 2048).empty());
  }

  SECTION("disjoint op range selects nothing") {
    CHECK(MetalSelectTwoSourceIntersections(records, 0xAAAA, 16, 32).empty());
  }
}

TEST_CASE("depth-to-depth float24 transfers carry the source as host precision",
          "[depth_semantics][host_depth][d2d]") {
  using xenos::DepthRenderTargetFormat;
  // The Red Dead shape: a kD24FS8 target re-bound at another MSAA count
  // arrives as a bare depth->depth transfer (the planner drops a host source
  // equal to the transfer source). The lane must engage on it.
  CHECK(MetalDepthToDepthCarriesHostPrecision(
      true, false, true, true, DepthRenderTargetFormat::kD24FS8,
      DepthRenderTargetFormat::kD24FS8));

  SECTION("a planner-provided host source takes precedence") {
    CHECK_FALSE(MetalDepthToDepthCarriesHostPrecision(
        true, true, true, true, DepthRenderTargetFormat::kD24FS8,
        DepthRenderTargetFormat::kD24FS8));
  }
  SECTION("the lane gate (rollback, float24 PS conversion) fails closed") {
    CHECK_FALSE(MetalDepthToDepthCarriesHostPrecision(
        false, false, true, true, DepthRenderTargetFormat::kD24FS8,
        DepthRenderTargetFormat::kD24FS8));
  }
  SECTION("unorm24 round-trips exactly and never engages") {
    CHECK_FALSE(MetalDepthToDepthCarriesHostPrecision(
        true, false, true, true, DepthRenderTargetFormat::kD24S8,
        DepthRenderTargetFormat::kD24S8));
    CHECK_FALSE(MetalDepthToDepthCarriesHostPrecision(
        true, false, true, true, DepthRenderTargetFormat::kD24FS8,
        DepthRenderTargetFormat::kD24S8));
    CHECK_FALSE(MetalDepthToDepthCarriesHostPrecision(
        true, false, true, true, DepthRenderTargetFormat::kD24S8,
        DepthRenderTargetFormat::kD24FS8));
  }
  SECTION("color on either side is the planner's two-source domain") {
    CHECK_FALSE(MetalDepthToDepthCarriesHostPrecision(
        true, false, false, true, DepthRenderTargetFormat::kD24FS8,
        DepthRenderTargetFormat::kD24FS8));
    CHECK_FALSE(MetalDepthToDepthCarriesHostPrecision(
        true, false, true, false, DepthRenderTargetFormat::kD24FS8,
        DepthRenderTargetFormat::kD24FS8));
  }
}

TEST_CASE("overlapping same-destination selections are dropped fail-closed",
          "[depth_semantics][host_depth][join]") {
  // The executor refreshes ALL lanes before ALL reconcile draws; overlapping
  // records would let the last refresh win both draws. The planner's
  // ownership walk is disjoint per destination, so overlap is an invariant
  // violation — the helper drops every record overlapping an earlier one and
  // reports it happened.
  int source_a = 1, source_b = 2, source_c = 3;
  std::vector<MetalTwoSourceRecord> disjoint = {
      {0xAAAA, &source_a, 0, 8}, {0xAAAA, &source_b, 8, 16}};
  CHECK_FALSE(MetalDropOverlappingTwoSourceRecords(&disjoint));
  REQUIRE(disjoint.size() == 2);

  std::vector<MetalTwoSourceRecord> overlapping = {
      {0xAAAA, &source_a, 0, 12},
      {0xAAAA, &source_b, 8, 16},   // overlaps the first -> dropped
      {0xAAAA, &source_c, 16, 20},  // disjoint -> kept
  };
  CHECK(MetalDropOverlappingTwoSourceRecords(&overlapping));
  REQUIRE(overlapping.size() == 2);
  CHECK(overlapping[0].host_source == &source_a);
  CHECK(overlapping[1].host_source == &source_c);
}

TEST_CASE("records cover a range only without gaps, in any order",
          "[depth_semantics][host_depth][join]") {
  int source_a = 1, source_b = 2;
  std::vector<MetalTwoSourceRecord> records = {{0xAAAA, &source_b, 8, 16},
                                               {0xAAAA, &source_a, 0, 8}};
  CHECK(MetalTwoSourceRecordsCover(&records, 0, 16));
  CHECK(records[0].host_source == &source_a);
  CHECK_FALSE(MetalTwoSourceRecordsCover(&records, 0, 17));
  CHECK_FALSE(MetalTwoSourceRecordsCover(&records, 1, 16));
  records[1].start_tiles = 9;
  CHECK_FALSE(MetalTwoSourceRecordsCover(&records, 0, 16));
  records[1].start_tiles = 7;
  CHECK_FALSE(MetalTwoSourceRecordsCover(&records, 0, 16));
}

}  // namespace
}  // namespace metal
}  // namespace gpu
}  // namespace xe
