/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Scaled-cover serving (metal_scaled_cover_predicate.h) and its place in the
// one service classification (metal_resolved_fetch_service.h): it applies only
// in a scaled session, only to a fetch that would otherwise read RAM, and only
// when the fetch samples exactly the snapshot's written surface.

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/metal/metal_resolved_fetch_service.h"
#include "xenia/gpu/metal/metal_strip_parent.h"

namespace xe {
namespace gpu {
namespace test {

using metal::ClassifyResolvedFetch;
using metal::ResolvedFetchService;
using metal::ResolvedFetchServiceInputs;
using metal::ScaledCoverInputs;
using metal::ScaledCoverSnapshotEligible;

namespace {

// JC2's composite read of its 1280x720 scene: snapshot rows written by two
// vertical halves, RGBA8, same endian.
ScaledCoverInputs EligibleScaledCover() {
  ScaledCoverInputs in;
  in.scaled_session = true;
  in.rt_is_depth = false;
  in.ram_backed = true;
  in.is_signed = false;
  in.snapshot_format_matches_fetch = true;
  in.fetch_tiled = true;
  in.fetch_dimension = xenos::DataDimension::k2DOrStacked;
  in.fetch_stacked = false;
  in.fetch_width = 1280;
  in.fetch_height = 720;
  in.fetch_pitch_texels = 1280;
  in.snapshot_width = 1280;
  in.snapshot_height = 720;
  in.rows_written = 720;
  in.fetch_endianness = 2;
  in.wb_endian = 2;
  return in;
}

// A RAM-backed color base that is neither exact cover nor bridge.
ResolvedFetchServiceInputs RamContentBase() {
  ResolvedFetchServiceInputs in;
  in.has_resolved_target = true;
  in.exact.ram_backed = true;
  in.exact.fetch_format = xenos::TextureFormat::k_8_8_8_8;
  in.exact.rt_width = 1280;
  in.exact.rt_height = 384;  // the last half's registration
  in.exact.fetch_width = 1280;
  in.exact.fetch_height = 720;
  return in;
}

}  // namespace

TEST_CASE("Scaled cover: the composite read of a fully written snapshot",
          "[metal][draw_resolution_scale]") {
  CHECK(ScaledCoverSnapshotEligible(EligibleScaledCover()));
}

TEST_CASE("Scaled cover: each condition disqualifies on its own",
          "[metal][draw_resolution_scale]") {
  auto check_off = [](auto mutate) {
    ScaledCoverInputs in = EligibleScaledCover();
    mutate(in);
    CHECK_FALSE(ScaledCoverSnapshotEligible(in));
  };
  check_off([](ScaledCoverInputs& in) { in.scaled_session = false; });
  check_off([](ScaledCoverInputs& in) { in.rt_is_depth = true; });
  check_off([](ScaledCoverInputs& in) { in.ram_backed = false; });
  check_off([](ScaledCoverInputs& in) { in.is_signed = true; });
  check_off(
      [](ScaledCoverInputs& in) { in.snapshot_format_matches_fetch = false; });
  check_off([](ScaledCoverInputs& in) { in.fetch_tiled = false; });
  check_off([](ScaledCoverInputs& in) {
    in.fetch_dimension = xenos::DataDimension::k3D;
  });
  check_off([](ScaledCoverInputs& in) { in.fetch_stacked = true; });
  check_off([](ScaledCoverInputs& in) { in.fetch_mip_max_level = 1; });
  check_off([](ScaledCoverInputs& in) { in.fetch_width = 640; });
  check_off([](ScaledCoverInputs& in) { in.fetch_height = 360; });
  check_off([](ScaledCoverInputs& in) { in.fetch_pitch_texels = 2048; });
  // Only the first half's rows are in the snapshot yet.
  check_off([](ScaledCoverInputs& in) { in.rows_written = 384; });
  check_off([](ScaledCoverInputs& in) { in.fetch_endianness = 0; });
}

TEST_CASE("Scaled cover: top rows of an 8-row-aligned taller snapshot",
          "[metal][draw_resolution_scale]") {
  // Ultra Street Fighter IV's quarter-resolution blur: a 320x180 fetch of a
  // resolve rounded up to 320x184, same pitch.
  ScaledCoverInputs in = EligibleScaledCover();
  in.fetch_width = 320;
  in.fetch_height = 180;
  in.fetch_pitch_texels = 320;
  in.snapshot_width = 320;
  in.snapshot_height = 184;
  in.rows_written = 184;
  // Refused unless a fitted view can serve it (rollback, column assembly).
  CHECK_FALSE(ScaledCoverSnapshotEligible(in));
  in.allow_taller_snapshot = true;
  CHECK(ScaledCoverSnapshotEligible(in));
  CHECK(metal::ScaledCoverNeedsFit(in));
  // The rows the fetch reads must all have been written.
  ScaledCoverInputs short_rows = in;
  short_rows.rows_written = 176;
  CHECK_FALSE(ScaledCoverSnapshotEligible(short_rows));
  // Never a taller fetch, a different width or a different pitch.
  ScaledCoverInputs taller = in;
  taller.fetch_height = 192;
  CHECK_FALSE(ScaledCoverSnapshotEligible(taller));
  ScaledCoverInputs narrower = in;
  narrower.fetch_width = 300;
  CHECK_FALSE(ScaledCoverSnapshotEligible(narrower));
  ScaledCoverInputs pitch = in;
  pitch.fetch_pitch_texels = 352;
  CHECK_FALSE(ScaledCoverSnapshotEligible(pitch));
  // Equal heights need no fit.
  CHECK_FALSE(metal::ScaledCoverNeedsFit(EligibleScaledCover()));
  // Unless the fetch reads the bits in another format.
  ScaledCoverInputs bits = EligibleScaledCover();
  bits.reinterpret_bits = true;
  CHECK(ScaledCoverSnapshotEligible(bits));
  CHECK(metal::ScaledCoverNeedsFit(bits));
}

TEST_CASE("Scaled cover: classified only where RAM would otherwise serve",
          "[metal][draw_resolution_scale]") {
  // A RAM-content fetch becomes scaled cover in a scaled session.
  ResolvedFetchServiceInputs in = RamContentBase();
  in.scaled = EligibleScaledCover();
  CHECK(ClassifyResolvedFetch(in) ==
        ResolvedFetchService::kScaledCoverSnapshot);

  // Never at 1x: the same fetch keeps the RAM path.
  ResolvedFetchServiceInputs one_x = RamContentBase();
  CHECK(ClassifyResolvedFetch(one_x) == ResolvedFetchService::kRamContent);

  // The bridge keeps precedence (a depth snapshot fetched as depth).
  ResolvedFetchServiceInputs depth = RamContentBase();
  depth.exact.rt_is_depth = true;
  depth.exact.fetch_format = xenos::TextureFormat::k_24_8;
  depth.scaled = EligibleScaledCover();
  CHECK(ClassifyResolvedFetch(depth) == ResolvedFetchService::kBridgeSnapshot);

  // A depth-backed range fetched through a colour format wants the raw
  // D24S8 words (GTA IV restores depth/stencil by drawing the saved resolve
  // back as k_8_8_8_8), which only RAM holds: never the float snapshot, and
  // not the scaled cover either.
  ResolvedFetchServiceInputs depth_words = RamContentBase();
  depth_words.exact.rt_is_depth = true;
  depth_words.scaled = EligibleScaledCover();
  CHECK(ClassifyResolvedFetch(depth_words) == ResolvedFetchService::kRamContent);

  // No registration: the ordinary guest-memory path, whatever the inputs.
  ResolvedFetchServiceInputs none;
  none.scaled = EligibleScaledCover();
  CHECK(ClassifyResolvedFetch(none) ==
        ResolvedFetchService::kNotResolveBacked);
}

TEST_CASE("Scaled cover: HDR alias preserves float representation only",
          "[metal][draw_resolution_scale]") {
  using xenos::TextureFormat;
  CHECK(metal::ScaledCoverRGBA16FloatFormat(
      TextureFormat::k_16_16_16_16_FLOAT, false));
  CHECK_FALSE(metal::ScaledCoverRGBA16FloatFormat(
      TextureFormat::k_16_16_16_16_EXPAND, false));
  CHECK(metal::ScaledCoverRGBA16FloatFormat(
      TextureFormat::k_16_16_16_16_EXPAND, true));
  CHECK_FALSE(metal::ScaledCoverRGBA16FloatFormat(
      TextureFormat::k_16_16_16_16, true));
  CHECK_FALSE(metal::ScaledCoverRGBA16FloatFormat(
      TextureFormat::k_16_16_EXPAND, true));
}

TEST_CASE("Scaled cover: signed waiver covers float and packed 2_10_10_10 only",
          "[metal][draw_resolution_scale]") {
  using xenos::TextureFormat;
  CHECK(metal::ScaledCoverPackedColorFormat(TextureFormat::k_2_10_10_10, true));
  CHECK(metal::ScaledCoverPackedColorFormat(
      TextureFormat::k_2_10_10_10_AS_16_16_16_16, true));
  CHECK_FALSE(
      metal::ScaledCoverPackedColorFormat(TextureFormat::k_2_10_10_10, false));
  CHECK_FALSE(
      metal::ScaledCoverPackedColorFormat(TextureFormat::k_8_8_8_8, true));

  CHECK(metal::ScaledCoverFetchHasNoSnormView(
      TextureFormat::k_16_16_16_16_FLOAT, false, false));
  CHECK(metal::ScaledCoverFetchHasNoSnormView(TextureFormat::k_32_FLOAT, false,
                                              false));
  CHECK(metal::ScaledCoverFetchHasNoSnormView(TextureFormat::k_2_10_10_10,
                                              false, true));
  CHECK(metal::ScaledCoverFetchHasNoSnormView(
      TextureFormat::k_2_10_10_10_AS_16_16_16_16, false, true));
  CHECK_FALSE(metal::ScaledCoverFetchHasNoSnormView(
      TextureFormat::k_2_10_10_10, false, false));
  CHECK_FALSE(metal::ScaledCoverFetchHasNoSnormView(TextureFormat::k_8_8_8_8,
                                                    true, true));
}

TEST_CASE(
    "Scaled cover: raw depth companion serves k_8_8_8_8 depth restores only",
    "[metal][draw_resolution_scale]") {
  ResolvedFetchServiceInputs in{};
  in.has_resolved_target = true;
  in.exact.rt_is_depth = true;
  in.exact.fetch_format = xenos::TextureFormat::k_8_8_8_8;

  in.scaled = EligibleScaledCover();
  in.scaled.rt_is_depth = true;
  in.scaled.ram_backed = false;
  in.scaled.from_raw_depth = true;
  in.scaled.fetch_width = 1280;
  in.scaled.fetch_height = 704;
  in.scaled.fetch_pitch_texels = 1280;
  in.scaled.snapshot_width = 1280;
  in.scaled.snapshot_height = 704;
  in.scaled.rows_written = 704;
  in.scaled.allow_taller_snapshot = false;

  CHECK(ClassifyResolvedFetch(in) ==
        ResolvedFetchService::kScaledCoverSnapshot);

  // Disabled at 1x, on signed fetches, or when raw depth companion is absent.
  auto at_1x = in;
  at_1x.scaled.scaled_session = false;
  CHECK(ClassifyResolvedFetch(at_1x) == ResolvedFetchService::kRamContent);

  auto signed_fetch = in;
  signed_fetch.scaled.is_signed = true;
  CHECK(ClassifyResolvedFetch(signed_fetch) ==
        ResolvedFetchService::kRamContent);

  auto no_raw_depth = in;
  no_raw_depth.scaled.from_raw_depth = false;
  CHECK(ClassifyResolvedFetch(no_raw_depth) ==
        ResolvedFetchService::kRamContent);

  // MLB 2K7's shadow map: 680 wide in a destination with a pitch of 704.
  auto padded = in;
  padded.scaled.fetch_width = padded.scaled.snapshot_width = 680;
  padded.scaled.fetch_height = padded.scaled.snapshot_height = 384;
  padded.scaled.rows_written = 384;
  padded.scaled.fetch_pitch_texels = padded.scaled.wb_pitch_texels = 704;
  CHECK(ClassifyResolvedFetch(padded) ==
        ResolvedFetchService::kScaledCoverSnapshot);

  // Incomplete column coverage (rows_written == 0) must fall back to RAM.
  auto partial_cols = in;
  partial_cols.scaled.rows_written = 0;
  CHECK(ClassifyResolvedFetch(partial_cols) ==
        ResolvedFetchService::kRamContent);
}

TEST_CASE(
    "Exact cover refuses strip-padded taller snapshot so scaled cover fits",
    "[metal][draw_resolution_scale]") {
  // 1280x704 resolve living in a 1280x720 strip-padded RGBA8Unorm snapshot
  // (Far Cry 3): ExactCover receives rt_height=0 (snapshot height != rt.height)
  // so it refuses the un-fitted 720-row texture and lets ScaledCover fit 704.
  ResolvedFetchServiceInputs in{};
  in.has_resolved_target = true;
  in.exact.rt_is_depth = false;
  in.exact.color_bridge = false;
  in.exact.ram_backed = true;
  in.exact.full_rect = true;
  in.exact.is_signed = false;
  in.exact.snapshot_is_rgba8unorm = true;
  in.exact.fetch_format = xenos::TextureFormat::k_8_8_8_8;
  in.exact.fetch_tiled = true;
  in.exact.fetch_dimension = xenos::DataDimension::k2DOrStacked;
  in.exact.fetch_width = 1280;
  in.exact.fetch_height = 704;
  in.exact.fetch_pitch_texels = 1280;
  in.exact.rt_width = 1280;
  in.exact.rt_height = 0;  // backing snapshot is 720 != registered 704
  in.exact.fetch_endianness = 2;
  in.exact.wb_endian = 2;

  in.scaled = EligibleScaledCover();
  in.scaled.fetch_width = 1280;
  in.scaled.fetch_height = 704;
  in.scaled.fetch_pitch_texels = 1280;
  in.scaled.snapshot_width = 1280;
  in.scaled.snapshot_height = 720;
  in.scaled.rows_written = 704;
  in.scaled.allow_taller_snapshot = true;

  CHECK(ClassifyResolvedFetch(in) ==
        ResolvedFetchService::kScaledCoverSnapshot);
  CHECK(metal::ScaledCoverNeedsFit(in.scaled));

  // At 1x, falls back to exact 1280x704 RAM rather than sampling 720 rows.
  auto at_1x = in;
  at_1x.scaled.scaled_session = false;
  CHECK(ClassifyResolvedFetch(at_1x) == ResolvedFetchService::kRamContent);
}

TEST_CASE("Strip parent skips narrower inner snapshot inside a 1280x720 buffer",
          "[metal][draw_resolution_scale]") {
  // GTA V resolves a 352x344 cell-phone sub-rect at 0x05CDF000 inside the
  // 1280x720 G-buffer 0 at 0x05B0A000. Strip 1 (1280x336 at 0x05CEA000) is
  // 0xB000 bytes (32 * 352 * 4) past 0x05CDF000 and 0x1E0000 bytes
  // (384 * 1280 * 4) past 0x05B0A000. Matching geometry inside the loop skips
  // the 352-wide snapshot so 0x05CEA000 still joins 0x05B0A000 at y=384.
  constexpr uint64_t kRgba8 = 70;
  constexpr uint64_t kR16F = 25;
  metal::StripParentCandidate phone{0x05CDF000u, 352u, 344u, kRgba8, 4u};
  metal::StripParentCandidate gbuf0{0x05B0A000u, 1280u, 720u, kRgba8, 4u};

  uint32_t y = 0;
  // Without geometry matching, the 352-wide phone snapshot falsely matches at
  // y=32 (which the caller then rejects by width, abandoning the search).
  CHECK(metal::StripParentMatches(phone, 0x05CEA000u, kRgba8, 1280u, 336u,
                                  /*match_format=*/true,
                                  /*match_geometry=*/false, &y));
  CHECK(y == 32u);

  // With geometry matching, the 352-wide phone snapshot is skipped and the
  // 1280-wide G-buffer parent matches at y=384.
  CHECK_FALSE(metal::StripParentMatches(phone, 0x05CEA000u, kRgba8, 1280u, 336u,
                                        /*match_format=*/true,
                                        /*match_geometry=*/true, &y));
  CHECK(metal::StripParentMatches(gbuf0, 0x05CEA000u, kRgba8, 1280u, 336u,
                                  /*match_format=*/true,
                                  /*match_geometry=*/true, &y));
  CHECK(y == 384u);

  // A strip that overflows the parent's height (including dest offset_y) is
  // skipped rather than falsely matched.
  CHECK_FALSE(metal::StripParentMatches(gbuf0, 0x05CEA000u, kRgba8, 1280u, 344u,
                                        /*match_format=*/true,
                                        /*match_geometry=*/true, &y));

  // Adjacent 16-bpp (2 B/texel) 256x256 shadow maps 0x20000 bytes apart do not
  // falsely match as y=128 strips.
  metal::StripParentCandidate shadow0{0x04C72000u, 256u, 256u, kR16F, 2u};
  CHECK_FALSE(metal::StripParentMatches(shadow0, 0x04C92000u, kR16F, 256u, 256u,
                                        /*match_format=*/true,
                                        /*match_geometry=*/true, &y));
}

}  // namespace test
}  // namespace gpu
}  // namespace xe
