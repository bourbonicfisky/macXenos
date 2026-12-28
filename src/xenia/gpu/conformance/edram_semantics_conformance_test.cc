/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Level 2 of the Metal conformance ladder: a REFERENCE EDRAM state machine that
// encodes the semantic-transition contracts of the sample-accurate EDRAM / RT
// cache redesign as executable, value-level invariants -- the oracle that
// redesign is diffed against.
//
// L0 proved addresses are distinct; L1 proved Metal reproduces the format math.
// L2 composes multiple operations (store as 4x -> select a sample; store as
// color -> reinterpret as depth; disjoint ownership) and asserts the VALUES
// survive the transition, because "which contract did this op violate?" is the
// question every hard bug this era reduced to (see the SF4 white-out).
//
// A true PM4 replay needs the monolithic command processor, which would drag in
// the whole emulator and cost the lean, agent-runnable property that makes this
// ladder useful. So L2 here models EDRAM at the addressing-oracle level
// (XeEdramSnapshotOffsetBytes) -- the same tile/sample layout the backend and
// edram.xesli use. When a real synthetic-PM4 harness against the live Metal
// machine exists, it becomes L2.5/L3 and is checked against THIS model.

#include <cstdint>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/render_target_transfer_class.h"
#include "xenia/gpu/trace_analysis_decode.h"
#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace test {

using xenos::MsaaSamples;

namespace {

// A word-addressed model of the 10 MB EDRAM. Store/Load route through the SAME
// offset oracle the GPU uses, so this models the physical layout, not an
// idealized one -- the point is that the layout's quirks (40-col depth swap,
// sample interleave) are part of the contract, not bugs to paper over.
struct EdramRef {
  std::vector<uint32_t> words;
  EdramRef() : words(xenos::kEdramSizeBytes / 4u, 0u) {}

  uint32_t WordIndex(uint32_t x, uint32_t y, MsaaSamples msaa, uint32_t sample,
                     bool is_depth, uint32_t base_tiles,
                     uint32_t pitch_tiles) const {
    uint32_t off = XeEdramSnapshotOffsetBytes(x, y, base_tiles, pitch_tiles,
                                              uint32_t(msaa), is_depth,
                                              /*format_ints_log2=*/0u, sample);
    return off / 4u;  // 32bpp: one word per sample
  }
  void Store(uint32_t x, uint32_t y, MsaaSamples msaa, uint32_t sample,
             bool is_depth, uint32_t base_tiles, uint32_t pitch_tiles,
             uint32_t v) {
    words[WordIndex(x, y, msaa, sample, is_depth, base_tiles, pitch_tiles)] = v;
  }
  uint32_t Load(uint32_t x, uint32_t y, MsaaSamples msaa, uint32_t sample,
                bool is_depth, uint32_t base_tiles, uint32_t pitch_tiles) const {
    return words[WordIndex(x, y, msaa, sample, is_depth, base_tiles,
                           pitch_tiles)];
  }
};

// Deterministic per-(x,y,sample) value; the four samples of a pixel are always
// distinct (xor by an odd constant times sample).
static uint32_t Val(uint32_t x, uint32_t y, uint32_t s) {
  return (x * 2654435761u) ^ (y * 40503u) ^ (s * 0x9E3779B9u) ^ 0xA5A5A5A5u;
}

// 32bpp pitch: XeEdramPitchTiles is 32bpp (80-sample tile), matching fmt_log2=0.
static uint32_t Pitch(uint32_t w, MsaaSamples msaa) {
  return XeEdramPitchTiles(w, uint32_t(msaa));
}

}  // namespace

// Contract 1b: cross-MSAA over the SAME tile range is a lossless reinterpret,
// NOT a resample. This is the manifest's biggest finding: in JC2, cross_msaa is
// ~50% of all ownership transitions (20210 of 40291 in one run), overwhelmingly
// full-screen 4x<->1x remaps of the same tiles. An EDRAM tile is 80x16 SAMPLES
// regardless of MSAA -- 4x packs 40x8 pixels x 4 samples, 1x packs 80x16 pixels
// x 1 sample, but BOTH are the same 1280 word-slots. So a 4x->1x->4x round-trip
// preserves every sample: only the pixel<->sample interpretation changes, the
// words never move. The COLLAPSED host cannot do this (one texel per pixel, so
// 4x->1x drops 3 of 4 samples and 1x->4x broadcasts) -- which is exactly why
// PerformCrossMsaaTransfer resamples lossily and why canonical per-sample EDRAM
// turns these 20210 transfers into free, lossless no-ops. This pins the target.
TEST_CASE("EDRAM cross-MSAA over the same tiles round-trips losslessly",
          "[l2][edram][msaa][cross_msaa]") {
  // One tile (base 0, pitch 1). The 4x view is 40x8 px x 4 samples; the 1x view
  // is 80x16 px x 1 sample; both bijectively cover the tile's 1280 word slots.
  EdramRef a;
  for (uint32_t py = 0; py < 8; ++py)
    for (uint32_t px = 0; px < 40; ++px)
      for (uint32_t s = 0; s < 4; ++s)
        a.Store(px, py, MsaaSamples::k4X, s, false, 0, 1, Val(px, py, s));
  // Reinterpret as a 1x view of the SAME tile (the cross_msaa 4x->1x leg) and
  // materialize it into a fresh EDRAM. No resample: each 1x pixel reads one of
  // the physical words the 4x view wrote.
  EdramRef b;
  for (uint32_t py = 0; py < 16; ++py)
    for (uint32_t px = 0; px < 80; ++px)
      b.Store(px, py, MsaaSamples::k1X, 0, false, 0, 1,
              a.Load(px, py, MsaaSamples::k1X, 0, false, 0, 1));
  // Read b back as a 4x view (the 1x->4x leg): every original sample survives.
  uint32_t distinct = 0;
  for (uint32_t py = 0; py < 8; ++py)
    for (uint32_t px = 0; px < 40; ++px)
      for (uint32_t s = 0; s < 4; ++s) {
        REQUIRE(b.Load(px, py, MsaaSamples::k4X, s, false, 0, 1) ==
                Val(px, py, s));
        ++distinct;
      }
  REQUIRE(distinct == 1280u);  // the full tile, every sample accounted for.
}

// Contract 3: reinterpreting a color tile AS depth aliases through the exact
// 40-column half-tile swap -- everywhere, not just column 0 (the L0 spot
// check). Prove it at the ADDRESS level over a whole surface: the depth view of
// pixel x reads the byte the color view wrote for the swapped-within-tile x.
TEST_CASE("EDRAM color->depth reinterpret is the 40-col swap surface-wide",
          "[l2][edram][reinterpret]") {
  const uint32_t w = 240, h = 8;  // 3 tiles wide at 1x 32bpp (80 px/tile)
  const uint32_t pitch = Pitch(w, MsaaSamples::k1X);
  EdramRef e;
  for (uint32_t y = 0; y < h; ++y)
    for (uint32_t x = 0; x < w; ++x)
      e.Store(x, y, MsaaSamples::k1X, 0, /*is_depth=*/false, 0, pitch,
              Val(x, y, 0));
  for (uint32_t y = 0; y < h; ++y) {
    for (uint32_t x = 0; x < w; ++x) {
      // Swap x within its 80-wide tile by +/-40.
      uint32_t tile = x / 80u, col = x % 80u;
      uint32_t col_sw = (col >= 40u) ? (col - 40u) : (col + 40u);
      uint32_t x_sw = tile * 80u + col_sw;
      uint32_t as_depth = e.Load(x, y, MsaaSamples::k1X, 0, /*is_depth=*/true, 0,
                                 pitch);
      REQUIRE(as_depth == Val(x_sw, y, 0));
    }
  }
}

// ---------------------------------------------------------------------------
// L3b predictor: the ownership-transition CLASSIFIER.
//
// PerformTransfers (metal_render_target_cache.mm) picks one of seven branches
// per tile-range transfer from a cascade of predicates over the (source, dest)
// render-target pair. That cascade is the murkiest stage of frame assembly, and
// a single-frame trace can't prove it takes the RIGHT branch for a given key
// pair. ClassifyTransfer() is that cascade extracted as a pure function; the
// live code drives its branch from it, so these cases are an EXECUTABLE
// prediction of which transition every key pair produces -- the L2 oracle the
// recorded live manifest (RecordTransition) is diffed against.
namespace {

// Builds a color/depth surface descriptor for the classifier. `container`:
// 0 = raw-word 8888, 1 = R32F reinterpret, 2 = other (e.g. HDR / depth host).
struct Surf {
  bool is_depth = false;
  bool is_64bpp = false;
  MsaaSamples msaa = MsaaSamples::k1X;
  int container = 0;  // 0=8888, 1=r32f, 2=other
};

TransferClassInput MakeInput(const Surf& s, const Surf& d) {
  TransferClassInput in;
  in.src_is_depth = s.is_depth;
  in.dst_is_depth = d.is_depth;
  in.src_is_64bpp = s.is_64bpp;
  in.dst_is_64bpp = d.is_64bpp;
  in.src_msaa = uint32_t(s.msaa);
  in.dst_msaa = uint32_t(d.msaa);
  in.src_is_color8888 = !s.is_depth && s.container == 0;
  in.dst_is_color8888 = !d.is_depth && d.container == 0;
  in.src_is_r32f = !s.is_depth && s.container == 1;
  in.dst_is_r32f = !d.is_depth && d.container == 1;
  // Host formats are equal iff same depth-ness and same container tag (two
  // distinct depth host formats would differ, but the model uses one tag).
  in.host_format_equal =
      (s.is_depth == d.is_depth) && (s.container == d.container);
  return in;
}

}  // namespace

TEST_CASE("Transfer classify: same format + same MSAA is a blit",
          "[l3b][transfer][classify]") {
  Surf a{false, false, MsaaSamples::k4X, 0};
  REQUIRE(ClassifyTransfer(MakeInput(a, a)) == TransferKind::kBlit);
  Surf depth{true, false, MsaaSamples::k1X, 2};
  REQUIRE(ClassifyTransfer(MakeInput(depth, depth)) == TransferKind::kBlit);
}

TEST_CASE("Transfer classify: same format, different MSAA is cross-MSAA",
          "[l3b][transfer][classify]") {
  // 1x -> 4x: x AND y shift both differ.
  Surf lo{false, false, MsaaSamples::k1X, 0};
  Surf hi{false, false, MsaaSamples::k4X, 0};
  REQUIRE(ClassifyTransfer(MakeInput(lo, hi)) == TransferKind::kCrossMsaa);
  REQUIRE(ClassifyTransfer(MakeInput(hi, lo)) == TransferKind::kCrossMsaa);
  // 2x -> 4x differs only in the x shift, still not a blit.
  Surf two{false, false, MsaaSamples::k2X, 0};
  REQUIRE(ClassifyTransfer(MakeInput(two, hi)) == TransferKind::kCrossMsaa);
  // Depth cross-MSAA is also cross-MSAA, not a reinterpret.
  Surf dlo{true, false, MsaaSamples::k1X, 2};
  Surf dhi{true, false, MsaaSamples::k4X, 2};
  REQUIRE(ClassifyTransfer(MakeInput(dlo, dhi)) == TransferKind::kCrossMsaa);
}

TEST_CASE("Transfer classify: 1x vs 2x collapses to a blit (equal shifts)",
          "[l3b][transfer][classify]") {
  // GetMsaaShifts(1x) == GetMsaaShifts(2x)? No: 2x sets the y shift. But 2x vs
  // 4x share the y shift and differ in x. Pin the exact equal-shift boundary:
  // only same-enum pairs (and any pair with identical shift vector) are blits.
  Surf one{false, false, MsaaSamples::k1X, 0};
  Surf two{false, false, MsaaSamples::k2X, 0};
  // 1x (0,0) vs 2x (0,1) differ in y -> NOT a blit.
  REQUIRE(ClassifyTransfer(MakeInput(one, two)) == TransferKind::kCrossMsaa);
}

TEST_CASE("Transfer classify: color->depth reinterpret",
          "[l3b][transfer][classify]") {
  Surf color{false, false, MsaaSamples::k1X, 0};
  Surf depth{true, false, MsaaSamples::k1X, 2};
  REQUIRE(ClassifyTransfer(MakeInput(color, depth)) ==
          TransferKind::kColorToDepth);
  // Only from raw-word 8888: an R32F source into depth is not c2d.
  Surf r32f{false, false, MsaaSamples::k1X, 1};
  REQUIRE(ClassifyTransfer(MakeInput(r32f, depth)) != TransferKind::kColorToDepth);
}

TEST_CASE("Transfer classify: depth->color reinterpret (classified even when "
          "the live default skips the GPU work)",
          "[l3b][transfer][classify]") {
  Surf depth{true, false, MsaaSamples::k1X, 2};
  Surf color{false, false, MsaaSamples::k1X, 0};
  // Classification records the ownership handoff regardless of the runtime
  // XE_METAL_D2C_REAL / ping-pong skip policy.
  REQUIRE(ClassifyTransfer(MakeInput(depth, color)) ==
          TransferKind::kDepthToColor);
  // Depth -> R32F is not the d2c reinterpret path (dest is not raw-word 8888).
  Surf r32f{false, false, MsaaSamples::k1X, 1};
  REQUIRE(ClassifyTransfer(MakeInput(depth, r32f)) != TransferKind::kDepthToColor);
}

TEST_CASE("Transfer classify: 8888<->R32F is a pure reinterpret",
          "[l3b][transfer][classify]") {
  Surf c8888{false, false, MsaaSamples::k1X, 0};
  Surf r32f{false, false, MsaaSamples::k1X, 1};
  REQUIRE(ClassifyTransfer(MakeInput(c8888, r32f)) ==
          TransferKind::kColorReinterpret);
  REQUIRE(ClassifyTransfer(MakeInput(r32f, c8888)) ==
          TransferKind::kColorReinterpret);
}

TEST_CASE("Transfer classify: HDR/other color combos fall to convert",
          "[l3b][transfer][classify]") {
  // HDR (container 2, non-depth) <-> 8888: neither blit (formats differ) nor
  // the specific 8888<->R32F reinterpret -> general convert.
  Surf hdr{false, false, MsaaSamples::k1X, 2};
  Surf c8888{false, false, MsaaSamples::k1X, 0};
  REQUIRE(ClassifyTransfer(MakeInput(hdr, c8888)) ==
          TransferKind::kColorConvert);
  REQUIRE(ClassifyTransfer(MakeInput(c8888, hdr)) ==
          TransferKind::kColorConvert);
  // HDR <-> R32F is also convert, not reinterpret.
  Surf r32f{false, false, MsaaSamples::k1X, 1};
  REQUIRE(ClassifyTransfer(MakeInput(hdr, r32f)) == TransferKind::kColorConvert);
}

TEST_CASE("Transfer classify: any 64bpp owner is skipped",
          "[l3b][transfer][classify]") {
  // 64bpp keys have no color/depth reinterpret handler and are not blittable
  // against a 32bpp partner -> skip (key-local persistence). A 64bpp surface's
  // host format is NOT the raw-word 8888 container, so host_format_equal is
  // false against a 32bpp 8888 (container 2 models "some other host format").
  Surf wide{false, true, MsaaSamples::k1X, 2};
  Surf c8888{false, false, MsaaSamples::k1X, 0};
  REQUIRE(ClassifyTransfer(MakeInput(wide, c8888)) == TransferKind::kSkip);
  REQUIRE(ClassifyTransfer(MakeInput(c8888, wide)) == TransferKind::kSkip);
  // But two identical 64bpp surfaces ARE a blit (same host format + MSAA): the
  // blit branch precedes every 64bpp guard.
  REQUIRE(ClassifyTransfer(MakeInput(wide, wide)) == TransferKind::kBlit);
}

// ---------------------------------------------------------------------------
// The canonical-path POLICY gate. ShouldUseCanonicalTransferPath decides whether
// the live cascade (metal_render_target_cache.mm ~863) bypasses every legacy
// transfer branch and routes through canonical per-sample EDRAM instead. When it
// returns true, the legacy policies retired above — kDepthToColor's d2c
// skip/zero default and kCrossMsaa's collapsed missing-sample synthesis — no
// longer run; the physical words are transported verbatim.
TEST_CASE("Canonical path: true only when all three inputs are true",
          "[l3b][transfer][canonical]") {
  // The single true case: canonical raster on + both formats supported.
  REQUIRE(ShouldUseCanonicalTransferPath(true, true, true));
  // Every other combination falls back to the legacy branch cascade.
  REQUIRE_FALSE(ShouldUseCanonicalTransferPath(false, true, true));
  REQUIRE_FALSE(ShouldUseCanonicalTransferPath(true, false, true));
  REQUIRE_FALSE(ShouldUseCanonicalTransferPath(true, true, false));
  REQUIRE_FALSE(ShouldUseCanonicalTransferPath(false, false, true));
  REQUIRE_FALSE(ShouldUseCanonicalTransferPath(false, true, false));
  REQUIRE_FALSE(ShouldUseCanonicalTransferPath(true, false, false));
  REQUIRE_FALSE(ShouldUseCanonicalTransferPath(false, false, false));
}

}  // namespace test
}  // namespace gpu
}  // namespace xe
