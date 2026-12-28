/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// When a depth snapshot may stand in for a fetch larger than itself, decided
// by the real MetalTextureCache from its resolved-target registry.
//
// The shapes are Red Dead Redemption: Undead Nightmare's: a 128x128 scratch
// depth map resolved to the base of a 1600x1600 shadow cascade atlas whose
// cascades are separate depth resolves further into the same guest extent.
// Serving the atlas fetch from the scratch snapshot zero-fills every cascade.

#import <Metal/Metal.h>

#include <cstdint>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/conformance/test_shared_physical_memory.h"
#include "xenia/gpu/metal/metal_texture_cache.h"
#include "xenia/memory.h"

namespace xe {
namespace gpu {
namespace metal {
namespace {

constexpr uint32_t kAtlas = 0x040FB000;
constexpr uint32_t kAtlasSide = 1600;
constexpr uint32_t kScratchSide = 128;
constexpr uint32_t kScratchBytes = kScratchSide * kScratchSide * 4;
// The second cascade's resolve destination, inside the atlas extent.
constexpr uint32_t kCascade = 0x04114000;
constexpr uint32_t kCascadeBytes = 800 * 800 * 4;
// Past the end of the atlas (1600 * 1600 * 4 bytes from its base).
constexpr uint32_t kUnrelated = 0x04D00000;

id<MTLTexture> MakeSnapshot(id<MTLDevice> device, uint32_t side) {
  MTLTextureDescriptor* desc =
      [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                         width:side
                                                        height:side
                                                     mipmapped:NO];
  return [device newTextureWithDescriptor:desc];
}

}  // namespace

TEST_CASE("A depth snapshot does not bridge a fetch other resolves fill",
          "[l1][metal][reader][service]") {
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  Memory* memory = conformance::TestPhysicalMemory();
  if (!device || !memory) {
    SUCCEED("no Metal device");
    return;
  }
  id<MTLBuffer> heap = [device newBufferWithLength:16 * 1024
                                           options:MTLResourceStorageModeShared];
  REQUIRE(heap != nil);
  MetalTextureCache cache((__bridge void*)device, memory, nullptr, (__bridge void*)heap, 64);
  cache.SetSubmissionProvider([]() { return uint64_t(1); });

  id<MTLTexture> scratch = MakeSnapshot(device, kScratchSide);
  id<MTLTexture> cascade = MakeSnapshot(device, 800);
  REQUIRE(scratch != nil);
  REQUIRE(cascade != nil);

  cache.RegisterResolvedTarget(kAtlas, (__bridge void*)scratch, kScratchSide, kScratchSide,
                               /*is_depth=*/true, /*requires_fetch_swizzle=*/false, kAtlas,
                               kScratchBytes);

  // Alone, the snapshot is the only content in the larger fetch (Batman:
  // Arkham Asylum's per-caster shadow maps): the fitted view serves it.
  CHECK(cache.BridgeServes(kAtlas, kAtlasSide, kAtlasSide, kAtlasSide));

  // A resolve past the fetch's extent changes nothing.
  cache.RegisterResolvedTarget(kUnrelated, (__bridge void*)cascade, 800, 800, true, false,
                               kUnrelated, kCascadeBytes);
  CHECK(cache.BridgeServes(kAtlas, kAtlasSide, kAtlasSide, kAtlasSide));

  // A strip or column joined into the same snapshot object is part of it.
  cache.RegisterResolvedTarget(kCascade, (__bridge void*)scratch, kScratchSide, kScratchSide,
                               true, false, kCascade, kScratchBytes);
  CHECK(cache.BridgeServes(kAtlas, kAtlasSide, kAtlasSide, kAtlasSide));

  // Another resolve's snapshot inside the extent: the fetch is a composition
  // only guest RAM holds.
  cache.RegisterResolvedTarget(kCascade, (__bridge void*)cascade, 800, 800, true, false,
                               kCascade, kCascadeBytes);
  CHECK_FALSE(cache.BridgeServes(kAtlas, kAtlasSide, kAtlasSide, kAtlasSide));
  // The pitch, not the width, sets the extent: a narrow fetch on the atlas
  // pitch still reaches the cascade's rows.
  CHECK_FALSE(cache.BridgeServes(kAtlas, 256, 256, kAtlasSide));
  // A fetch the snapshot covers is unaffected.
  CHECK(cache.BridgeServes(kAtlas, kScratchSide, kScratchSide, kScratchSide));
  // So is one whose extent ends before the cascade.
  CHECK(cache.BridgeServes(kAtlas, 160, 160, 160));

  // The answer follows the registry: retiring the cascades restores the bridge.
  cache.RetireResolvedTargetsNaming((__bridge void*)cascade);
  CHECK(cache.BridgeServes(kAtlas, kAtlasSide, kAtlasSide, kAtlasSide));
}

TEST_CASE(
    "Depth fetch observation distinguishes independent cascades from stacked "
    "strips and retires stale joined strip bridges",
    "[l1][metal][reader][service][strip_continuation]") {
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  Memory* memory = conformance::TestPhysicalMemory();
  if (!device || !memory) {
    SUCCEED("no Metal device");
    return;
  }
  id<MTLBuffer> heap = [device newBufferWithLength:16 * 1024
                                           options:MTLResourceStorageModeShared];
  REQUIRE(heap != nil);
  MetalTextureCache cache((__bridge void*)device, memory, nullptr,
                          (__bridge void*)heap, 64);
  cache.SetSubmissionProvider([]() { return uint64_t(1); });

  constexpr uint32_t kCascade1 = 0x1E0FD000;
  constexpr uint32_t kCascade0 = 0x1E4FD000;  // contiguous: +1024*1024*4
  constexpr uint32_t kSide = 1024;
  constexpr uint32_t kBytes = kSide * kSide * 4;

  id<MTLTexture> tex_c1 = MakeSnapshot(device, kSide);
  id<MTLTexture> tex_c0 = MakeSnapshot(device, kSide);
  REQUIRE(tex_c1 != nil);
  REQUIRE(tex_c0 != nil);

  cache.RegisterResolvedTarget(kCascade1, (__bridge void*)tex_c1, kSide, kSide,
                               /*is_depth=*/true,
                               /*requires_fetch_swizzle=*/true, kCascade1,
                               kBytes);
  cache.RegisterResolvedTarget(kCascade0, (__bridge void*)tex_c0, kSide, kSide,
                               /*is_depth=*/true,
                               /*requires_fetch_swizzle=*/true, kCascade0,
                               kBytes);

  CHECK_FALSE(cache.WasDepthTargetFetched(kCascade1));
  CHECK_FALSE(cache.WasDepthTargetFetched(kCascade0));
  CHECK(cache.GetMaxDepthFetchHeight(kCascade1) == 0);

  // Independent 1024x1024 fetches (Jeremy McGrath's Offroad): both bases are
  // fetched directly at their own height, never taller.
  CHECK(cache.BridgeServes(kCascade1, kSide, kSide, kSide));
  CHECK(cache.BridgeServes(kCascade0, kSide, kSide, kSide));
  CHECK(cache.WasDepthTargetFetched(kCascade1));
  CHECK(cache.WasDepthTargetFetched(kCascade0));
  CHECK(cache.GetMaxDepthFetchHeight(kCascade1) == kSide);
  CHECK(cache.GetMaxDepthFetchHeight(kCascade0) == kSide);

  // Stacked composite fetch (MW2 / Burnout Paradise / Ridge Racer Unbounded):
  // the parent base is fetched taller while the continuation strip base is not.
  constexpr uint32_t kParent = 0x1F000000;
  constexpr uint32_t kStrip = 0x1F400000;
  id<MTLTexture> tex_parent = MakeSnapshot(device, kSide);
  id<MTLTexture> tex_strip = MakeSnapshot(device, kSide);
  id<MTLTexture> tex_parent_tall = MakeSnapshot(device, kSide);
  REQUIRE(tex_parent != nil);
  REQUIRE(tex_strip != nil);
  REQUIRE(tex_parent_tall != nil);

  cache.RegisterResolvedTarget(kParent, (__bridge void*)tex_parent, kSide,
                               kSide, /*is_depth=*/true,
                               /*requires_fetch_swizzle=*/true, kParent,
                               kBytes);
  cache.RegisterResolvedTarget(kStrip, (__bridge void*)tex_strip, kSide, kSide,
                               /*is_depth=*/true,
                               /*requires_fetch_swizzle=*/true, kStrip, kBytes);

  // Frame 1 composite fetch sees the separate strip and falls back to RAM,
  // while recording the 2048-row fetch height on the parent.
  CHECK_FALSE(cache.BridgeServes(kParent, kSide, kSide * 2, kSide));
  CHECK(cache.GetMaxDepthFetchHeight(kParent) == kSide * 2);
  CHECK_FALSE(cache.WasDepthTargetFetched(kStrip));

  // Frame 2: parent grows to tex_parent_tall and strip joins it; retiring the
  // stale standalone bridge at kStrip removes the blocker while preserving
  // kParent (which already names tex_parent_tall).
  cache.RegisterResolvedTarget(kParent, (__bridge void*)tex_parent_tall, kSide,
                               kSide * 2, /*is_depth=*/true,
                               /*requires_fetch_swizzle=*/true, kParent,
                               kBytes);
  cache.RetireResolvedTargetAtBase(kParent, (__bridge void*)tex_parent_tall);
  cache.RetireResolvedTargetAtBase(kStrip, (__bridge void*)tex_parent_tall);
  CHECK(cache.BridgeServes(kParent, kSide, kSide * 2, kSide));
  CHECK_FALSE(cache.WasDepthTargetFetched(kStrip));
}

TEST_CASE(
    "A color strip joined into a taller snapshot stops the older snapshot at "
    "its own base being served above 1x",
    "[l1][metal][reader][service][draw_resolution_scale]") {
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  Memory* memory = conformance::TestPhysicalMemory();
  if (!device || !memory) {
    SUCCEED("no Metal device");
    return;
  }
  id<MTLBuffer> heap =
      [device newBufferWithLength:16 * 1024
                          options:MTLResourceStorageModeShared];
  REQUIRE(heap != nil);
  MetalTextureCache cache((__bridge void*)device, memory, nullptr,
                          (__bridge void*)heap, 64);
  cache.SetSubmissionProvider([]() { return uint64_t(1); });
  cache.SetDrawResolutionScale(2, 2);
  cache.SetSnapshotFitBlitter(
      [](void*, void*, uint32_t, uint32_t, bool) { return true; });

  // Madden NFL 13's uniforms: a 1024x1024 surface, then a 1024x2048 one whose
  // row 1024 is the same address, then a 1024x512 layer resolved to it.
  constexpr uint32_t kParent = 0x12232000;
  constexpr uint32_t kStrip = 0x12632000;
  constexpr uint32_t kEndian = uint32_t(xenos::Endian::k8in32);
  auto make_color = [&](uint32_t w, uint32_t h) {
    MTLTextureDescriptor* d = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                     width:w * 2
                                    height:h * 2
                                 mipmapped:NO];
    d.textureType = MTLTextureType2DArray;
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
  };
  id<MTLTexture> old_strip = make_color(1024, 1024);
  id<MTLTexture> parent = make_color(1024, 2048);
  REQUIRE(old_strip != nil);
  REQUIRE(parent != nil);

  cache.RegisterResolvedTarget(kStrip, (__bridge void*)old_strip, 1024, 1024,
                               /*is_depth=*/false,
                               /*requires_fetch_swizzle=*/true, kStrip,
                               1024 * 1024 * 4);
  cache.MarkResolvedTargetRamBacked(kStrip, 1024, 1024, true, kEndian, 1024);
  cache.RegisterResolvedTarget(kParent, (__bridge void*)parent, 1024, 2048,
                               /*is_depth=*/false,
                               /*requires_fetch_swizzle=*/true, kParent,
                               1024 * 2048 * 4);
  cache.MarkResolvedTargetRamBacked(kParent, 1024, 2048, true, kEndian, 1024);

  auto fetch = [](uint32_t base, uint32_t h) {
    xenos::xe_gpu_texture_fetch_t f = {};
    f.type = xenos::FetchConstantType::kTexture;
    f.format = xenos::TextureFormat::k_8_8_8_8;
    f.endianness = xenos::Endian::k8in32;
    f.tiled = 1;
    f.dimension = xenos::DataDimension::k2DOrStacked;
    f.base_address = base >> 12;
    f.pitch = 1024 >> 5;
    f.size_2d.width = 1024 - 1;
    f.size_2d.height = h - 1;
    f.swizzle = 0x688u;  // RGBA
    return f;
  };
  // The strip's write-back marks its base. Were the old registration still
  // there, the top of the old snapshot would stand in for the new layer.
  cache.MarkResolvedTargetRamBacked(kStrip, 1024, 512, true, kEndian, 1024);
  CHECK(cache.ClassifyFetchService(fetch(kStrip, 512), false) ==
        ResolvedFetchService::kScaledCoverSnapshot);

  // The join retires it before the write-back, so guest RAM serves the layer.
  cache.RetireResolvedTargetAtBase(kStrip, (__bridge void*)parent);
  cache.MarkResolvedTargetRamBacked(kStrip, 1024, 512, true, kEndian, 1024);
  cache.ExtendResolvedTargetCoverage((__bridge void*)parent, 1024, 512, kStrip,
                                     1024 * 512 * 4, kEndian);
  CHECK(cache.ClassifyFetchService(fetch(kStrip, 512), false) ==
        ResolvedFetchService::kNotResolveBacked);
  CHECK(cache.ClassifyFetchService(fetch(kParent, 2048), false) ==
        ResolvedFetchService::kExactCoverSnapshot);
}

TEST_CASE("A copy fitted to a depth fetch follows every column of the resolve",
          "[l1][metal][reader][service]") {
  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  Memory* memory = conformance::TestPhysicalMemory();
  if (!device || !memory) {
    SUCCEED("no Metal device");
    return;
  }
  id<MTLBuffer> heap =
      [device newBufferWithLength:16 * 1024
                          options:MTLResourceStorageModeShared];
  REQUIRE(heap != nil);
  MetalTextureCache cache((__bridge void*)device, memory, nullptr,
                          (__bridge void*)heap, 64);
  cache.SetSubmissionProvider([]() { return uint64_t(1); });
  uint32_t copies = 0;
  cache.SetSnapshotFitBlitter([&](void*, void*, uint32_t, uint32_t, bool) {
    ++copies;
    return true;
  });

  // Far Cry 3: 1280x704 of depth in columns of 864 and 416, in a snapshot of
  // 720 rows, fetched as 1280x704.
  constexpr uint32_t kBase = 0x147C0000;
  MTLTextureDescriptor* desc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                   width:1280
                                  height:720
                               mipmapped:NO];
  desc.textureType = MTLTextureType2DArray;
  desc.usage = MTLTextureUsageShaderRead;
  desc.storageMode = MTLStorageModePrivate;
  id<MTLTexture> snapshot = [device newTextureWithDescriptor:desc];
  REQUIRE(snapshot != nil);
  auto resolve_first_column = [&] {
    cache.RegisterResolvedTarget(kBase, (__bridge void*)snapshot, 864, 704,
                                 /*is_depth=*/true,
                                 /*requires_fetch_swizzle=*/true, kBase,
                                 0x363000);
    cache.RefreshExistingFittedSnapshot(kBase);
  };
  xenos::xe_gpu_texture_fetch_t fetch = {};
  fetch.type = xenos::FetchConstantType::kTexture;
  fetch.format = xenos::TextureFormat::k_24_8_FLOAT;
  fetch.endianness = xenos::Endian::k8in32;
  fetch.tiled = 1;
  fetch.dimension = xenos::DataDimension::k2DOrStacked;
  fetch.base_address = kBase >> 12;
  fetch.pitch = 1280 >> 5;
  fetch.size_2d.width = 1280 - 1;
  fetch.size_2d.height = 704 - 1;
  fetch.swizzle = 0x688u;

  resolve_first_column();
  cache.NoteResolvedTargetPieceWritten((__bridge void*)snapshot);
  cache.PrepareSnapshotFit(fetch, false);
  REQUIRE(cache.GetTextureSlot(fetch) != 0);
  REQUIRE(copies == 1);

  // The next frame's first column refreshes the copy; the second one must too,
  // and before the fetch, so that no pass is split for it.
  resolve_first_column();
  const uint32_t after_first_column = copies;
  cache.NoteResolvedTargetPieceWritten((__bridge void*)snapshot);
  CHECK(copies == after_first_column + 1);
  const uint32_t after_second_column = copies;
  cache.PrepareSnapshotFit(fetch, false);
  CHECK(copies == after_second_column);

  // A piece written into some other snapshot leaves it alone.
  id<MTLTexture> other = [device newTextureWithDescriptor:desc];
  cache.NoteResolvedTargetPieceWritten((__bridge void*)other);
  cache.PrepareSnapshotFit(fetch, false);
  CHECK(copies == after_second_column);
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe
