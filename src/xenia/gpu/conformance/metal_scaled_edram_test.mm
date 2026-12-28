/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Canonical EDRAM at a draw resolution scale
// (implement-metal-draw-resolution-scaling): the shared kEdramMsl compiled with
// the live cache's scaled tile macros must
// - address exactly as edram.xesli XeEdramOffsetBytes does at that scale,
//   injectively and in bounds over every host sample of a surface (so the
//   pack/materialize kernels, which index by host pixel, round-trip),
// - resolve each guest pixel from its representative host pixel, and
// - clear every host sample of a guest rectangle and nothing else.

#import <Metal/Metal.h>

#include <cmath>
#include <cstdint>
#include <cstring>
#include <set>
#include <string>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/conformance/metal_edram_test_functions.h"
#include "xenia/gpu/edram_layout.h"
#include "xenia/gpu/metal/metal_draw_resolution_scale.h"
#include "xenia/gpu/metal/metal_edram_msl.h"
#include "xenia/gpu/metal/metal_rt_transfer.h"
#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace test {
namespace {

// edram.xesli XeEdramOffsetBytes with a resolution scale, wrap=false: the
// independent CPU reference.
uint32_t ScaledEdramOffsetBytes(uint32_t px, uint32_t py, uint32_t base,
                                uint32_t pitch, uint32_t msaa, bool is_depth,
                                uint32_t fmt_log2, uint32_t sample,
                                uint32_t scale_x, uint32_t scale_y) {
  EdramMsaaShifts shifts = GetEdramMsaaShifts(msaa);
  uint32_t sx = (px << shifts.x) + ((sample >> 1u) & 1u);
  uint32_t sy = (py << shifts.y) + (sample & 1u);
  uint32_t tile32_w = xenos::kEdramTileWidthSamples * scale_x;
  uint32_t tile32_h = xenos::kEdramTileHeightSamples * scale_y;
  uint32_t tile_w = tile32_w >> fmt_log2;
  uint32_t tx = sx / tile_w, ty = sy / tile32_h;
  base += ty * pitch + tx;
  sx -= tx * tile_w;
  sy -= ty * tile32_h;
  if (is_depth) {
    uint32_t half = tile_w >> 1u;
    sx = sx >= half ? sx - half : sx + half;
  }
  return (base * (tile32_w * tile32_h) + ((sy * tile_w + sx) << fmt_log2)) *
         4u;
}

constexpr const char* kScaledKernels = R"MSL(
struct EdramIn {
  uint px, py, base, pitch, msaa, is_depth, fmt_log2, sample;
};
kernel void k_scaled_edram_offset(device const EdramIn* in [[buffer(0)]],
                                  device uint* out [[buffer(1)]],
                                  uint i [[thread_position_in_grid]]) {
  EdramIn e = in[i];
  out[i] = xe_edram_offset_bytes(e.px, e.py, e.base, e.pitch, e.msaa,
                                 e.is_depth, e.fmt_log2, e.sample);
}
kernel void k_resolve_host_pixel(device const uint2* in [[buffer(0)]],
                                 device uint2* out [[buffer(1)]],
                                 uint i [[thread_position_in_grid]]) {
  out[i] = xe_resolve_host_pixel(in[i]);
}
)MSL";

struct EdramIn {
  uint32_t px, py, base, pitch, msaa, is_depth, fmt_log2, sample;
};

struct ScaledMsl {
  id<MTLDevice> device = nil;
  id<MTLCommandQueue> queue = nil;
  id<MTLLibrary> library = nil;

  bool Init(uint32_t scale_x, uint32_t scale_y) {
    device = MTLCreateSystemDefaultDevice();
    if (!device) {
      return false;
    }
    queue = [device newCommandQueue];
    // The same macros MetalRenderTargetCache passes for the session scale.
    MTLCompileOptions* options = [[MTLCompileOptions alloc] init];
    options.preprocessorMacros = @{
      @"XE_EDRAM_TILE_WIDTH_SAMPLES" : [NSString
          stringWithFormat:@"%uu", xenos::kEdramTileWidthSamples * scale_x],
      @"XE_EDRAM_TILE_HEIGHT_SAMPLES" : [NSString
          stringWithFormat:@"%uu", xenos::kEdramTileHeightSamples * scale_y],
    };
    std::string source = std::string(metal::kEdramMsl) + kScaledKernels;
    NSError* error = nil;
    library = [device
        newLibraryWithSource:[NSString stringWithUTF8String:source.c_str()]
                     options:options
                       error:&error];
    if (!library) {
      FAIL("scaled kEdramMsl failed to compile: "
           << (error ? error.localizedDescription.UTF8String : "unknown"));
    }
    return true;
  }

  id<MTLComputePipelineState> Pipeline(const char* name) {
    NSError* error = nil;
    id<MTLFunction> function = xe::gpu::conformance::EdramTestFunction(
        library, [NSString stringWithUTF8String:name]);
    REQUIRE(function != nil);
    id<MTLComputePipelineState> pipeline =
        [device newComputePipelineStateWithFunction:function error:&error];
    REQUIRE(pipeline != nil);
    return pipeline;
  }

  // One input element per thread at buffer(0), one output at buffer(1).
  std::vector<uint8_t> Run(const char* name, const void* in, size_t in_bytes,
                           size_t count, size_t out_element_bytes) {
    id<MTLComputePipelineState> pipeline = Pipeline(name);
    id<MTLBuffer> in_buffer =
        [device newBufferWithBytes:in
                            length:in_bytes
                           options:MTLResourceStorageModeShared];
    id<MTLBuffer> out_buffer =
        [device newBufferWithLength:count * out_element_bytes
                            options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
    id<MTLComputeCommandEncoder> encoder =
        [command_buffer computeCommandEncoder];
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:in_buffer offset:0 atIndex:0];
    [encoder setBuffer:out_buffer offset:0 atIndex:1];
    [encoder dispatchThreads:MTLSizeMake(count, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [encoder endEncoding];
    [command_buffer commit];
    [command_buffer waitUntilCompleted];
    REQUIRE(command_buffer.error == nil);
    std::vector<uint8_t> out(count * out_element_bytes);
    std::memcpy(out.data(), out_buffer.contents, out.size());
    return out;
  }
};

const uint32_t kScales[][2] = {{2, 2}, {3, 3}, {2, 1}};

}  // namespace

TEST_CASE("Kinect mask resolve packs only representative subpixels",
          "[l1][metal][kinect][draw_resolution_scale]") {
  // A 4x4 block of sixteen different channel masks should pack into the
  // consecutive nibbles 0..F. Leave the other host samples all zero.
  for (uint32_t scale : {1u, 2u, 3u}) {
    CAPTURE(scale);
    ScaledMsl msl;
    if (!msl.Init(scale, scale)) {
      WARN("No Metal device; skipping");
      return;
    }
    const uint32_t words = 80 * 16 * scale * scale;
    std::vector<uint32_t> edram(words);
    for (uint32_t i = 0; i < 16; ++i) {
      uint32_t x = (8 + i % 4) * scale + scale / 2;
      uint32_t y = (8 + i / 4) * scale + scale / 2;
      uint32_t offset = ScaledEdramOffsetBytes(x, y, 0, 1, 0, false, 0,
                                               0, scale, scale);
      for (uint32_t c = 0; c < 4; ++c) {
        // The comparison is strictly greater than 0x80, including ties.
        edram.at(offset / 4) |= (0x80u + ((i >> c) & 1u)) << (8 * c);
      }
    }
    const uint32_t params[] = {
        0, 1, 0, 0, 0, words,  // SurfaceParams.
        8, 8, 0, 1, 1,         // Source, sample, one block.
        8, 32, 0, 0, 8, 0,     // Destination base, pitch, origin, extent, endian.
        0x1111, 0x80808080, 0xFFFFFFFF, 0};
    auto input = [msl.device newBufferWithBytes:edram.data()
                                        length:words * sizeof(uint32_t)
                                       options:MTLResourceStorageModeShared];
    auto output = [msl.device newBufferWithLength:24
                                         options:MTLResourceStorageModeShared];
    REQUIRE(input != nil);
    REQUIRE(output != nil);
    std::memset(output.contents, 0xA5, 24);
    auto cb = [msl.queue commandBuffer];
    auto enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:msl.Pipeline("resolve_canonical_dxt3a_1111")];
    [enc setBuffer:input offset:0 atIndex:0];
    [enc setBytes:params length:sizeof(params) atIndex:1];
    [enc setBuffer:output offset:0 atIndex:2];
    [enc dispatchThreads:MTLSizeMake(2, 2, 1)
        threadsPerThreadgroup:MTLSizeMake(2, 2, 1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    REQUIRE(cb.status == MTLCommandBufferStatusCompleted);
    const auto* blocks = static_cast<const uint64_t*>(output.contents);
    CHECK(blocks[0] == 0xA5A5A5A5A5A5A5A5ull);
    CHECK(blocks[1] == 0xFEDCBA9876543210ull);
    CHECK(blocks[2] == 0xA5A5A5A5A5A5A5A5ull);
  }
}

TEST_CASE("Scaled EDRAM addresser matches edram.xesli at the scale",
          "[l1][metal][draw_resolution_scale]") {
  for (const auto& scale : kScales) {
    ScaledMsl msl;
    if (!msl.Init(scale[0], scale[1])) {
      SUCCEED("no device");
      return;
    }
    std::vector<EdramIn> in;
    for (uint32_t msaa = 0; msaa <= 2; ++msaa) {
      uint32_t samples = msaa == 0 ? 1u : msaa == 1 ? 2u : 4u;
      for (uint32_t fmt = 0; fmt <= 1; ++fmt) {
        for (uint32_t is_depth = 0; is_depth <= 1; ++is_depth) {
          for (uint32_t pitch : {2u, 16u}) {
            for (uint32_t py = 0; py < 40 * scale[1]; py += 3) {
              for (uint32_t px = 0; px < 170 * scale[0]; px += 5) {
                for (uint32_t s = 0; s < samples; ++s) {
                  in.push_back({px, py, 7u, pitch, msaa, is_depth, fmt, s});
                }
              }
            }
          }
        }
      }
    }
    auto bytes = msl.Run("k_scaled_edram_offset", in.data(),
                         in.size() * sizeof(EdramIn), in.size(), 4);
    const uint32_t* gpu = reinterpret_cast<const uint32_t*>(bytes.data());
    uint32_t bad = 0;
    for (size_t i = 0; i < in.size(); ++i) {
      const EdramIn& e = in[i];
      uint32_t cpu = ScaledEdramOffsetBytes(e.px, e.py, e.base, e.pitch,
                                            e.msaa, e.is_depth != 0,
                                            e.fmt_log2, e.sample, scale[0],
                                            scale[1]);
      bad += gpu[i] != cpu;
    }
    INFO("scale " << scale[0] << "x" << scale[1]);
    REQUIRE(bad == 0u);
  }
}

TEST_CASE("Scaled resolve reads the representative host pixel",
          "[l1][metal][draw_resolution_scale]") {
  for (const auto& scale : kScales) {
    ScaledMsl msl;
    if (!msl.Init(scale[0], scale[1])) {
      SUCCEED("no device");
      return;
    }
    std::vector<uint32_t> in;
    for (uint32_t y = 0; y < 9; ++y) {
      for (uint32_t x = 0; x < 13; ++x) {
        in.push_back(x);
        in.push_back(y);
      }
    }
    size_t count = in.size() / 2;
    auto bytes = msl.Run("k_resolve_host_pixel", in.data(),
                         in.size() * sizeof(uint32_t), count, 8);
    const uint32_t* out = reinterpret_cast<const uint32_t*>(bytes.data());
    uint32_t bad = 0;
    for (size_t i = 0; i < count; ++i) {
      uint32_t ex = in[i * 2] * scale[0] + (scale[0] >> 1);
      uint32_t ey = in[i * 2 + 1] * scale[1] + (scale[1] >> 1);
      bad += out[i * 2] != ex || out[i * 2 + 1] != ey;
    }
    INFO("scale " << scale[0] << "x" << scale[1]);
    REQUIRE(bad == 0u);
  }
}

TEST_CASE("Scaled canonical clear covers exactly the rectangle's host samples",
          "[l1][metal][draw_resolution_scale]") {
  for (const auto& scale : kScales) {
    ScaledMsl msl;
    if (!msl.Init(scale[0], scale[1])) {
      SUCCEED("no device");
      return;
    }
    for (uint32_t msaa : {0u, 2u}) {
      for (uint32_t is_depth : {0u, 1u}) {
        struct SurfaceParams {
          uint32_t base, pitch, msaa, is_depth, fmt_log2, words;
        };
        struct ClearParams {
          SurfaceParams surface;
          uint32_t source_x, source_y, width, height, clear_lo, clear_hi;
        };
        const uint32_t words =
            xenos::kEdramSizeBytes / 4u * scale[0] * scale[1];
        const uint32_t pitch = XeEdramPitchTiles(96, msaa, 0);
        ClearParams params{{5u, pitch, msaa, is_depth, 0u, words},
                           11u, 6u, 23u, 9u, 0xC1EA12u, 0u};
        id<MTLBuffer> canonical =
            [msl.device newBufferWithLength:size_t(words) * 4u
                                    options:MTLResourceStorageModeShared];
        std::memset(canonical.contents, 0, size_t(words) * 4u);
        id<MTLComputePipelineState> pipeline =
            msl.Pipeline("resolve_canonical_clear");
        id<MTLCommandBuffer> command_buffer = [msl.queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder =
            [command_buffer computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setBuffer:canonical offset:0 atIndex:0];
        [encoder setBytes:&params length:sizeof(params) atIndex:1];
        // The live dispatch: the guest rectangle at the draw resolution scale.
        uint32_t host_w = params.width * scale[0];
        uint32_t host_h = params.height * scale[1];
        [encoder dispatchThreadgroups:MTLSizeMake((host_w + 7) / 8,
                                                  (host_h + 7) / 8,
                                                  1u << msaa)
                threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [encoder endEncoding];
        [command_buffer commit];
        [command_buffer waitUntilCompleted];
        REQUIRE(command_buffer.error == nil);

        std::set<uint32_t> expected;
        for (uint32_t y = 0; y < host_h; ++y) {
          for (uint32_t x = 0; x < host_w; ++x) {
            for (uint32_t s = 0; s < (1u << msaa); ++s) {
              expected.insert(
                  ScaledEdramOffsetBytes(
                      params.source_x * scale[0] + x,
                      params.source_y * scale[1] + y, params.surface.base,
                      pitch, msaa, is_depth != 0, 0u, s, scale[0], scale[1]) /
                  4u);
            }
          }
        }
        const uint32_t* data = static_cast<const uint32_t*>(canonical.contents);
        uint32_t missing = 0, stray = 0;
        for (uint32_t i = 0; i < words; ++i) {
          bool cleared = data[i] == params.clear_lo;
          bool want = expected.count(i) != 0;
          missing += want && !cleared;
          stray += cleared && !want;
        }
        INFO("scale " << scale[0] << "x" << scale[1] << " msaa " << msaa
                      << " depth " << is_depth);
        REQUIRE(missing == 0u);
        REQUIRE(stray == 0u);
      }
    }
  }
}

TEST_CASE("Packed color snapshots retain every scaled subpixel",
          "[l1][metal][draw_resolution_scale][packed_snapshot]") {
  for (uint32_t scale : {1u, 2u, 3u}) {
    ScaledMsl msl;
    REQUIRE(msl.Init(scale, scale));
    const uint32_t width = 2 * scale, height = 2 * scale;
    std::vector<uint32_t> expected(width * height);
    std::vector<uint32_t> edram(80 * 16 * scale * scale);
    for (uint32_t y = 0; y < height; ++y) {
      for (uint32_t x = 0; x < width; ++x) {
        const uint32_t i = y * width + x;
        // Distinct 10-bit channels and all four alpha codes, including ends.
        const uint32_t word = ((i * 29) & 1023) |
            (((1023 - i * 17) & 1023) << 10) |
            (((i * 113) & 1023) << 20) | ((i & 3) << 30);
        expected[i] = word;
        edram[ScaledEdramOffsetBytes(x, y, 0, 1, 0, false, 0, 0,
                                    scale, scale) / 4] = word;
      }
    }
    id<MTLBuffer> source = [msl.device newBufferWithBytes:edram.data()
        length:edram.size() * 4 options:MTLResourceStorageModeShared];
    MTLTextureDescriptor* desc = [[MTLTextureDescriptor alloc] init];
    desc.textureType = MTLTextureType2DArray;
    desc.pixelFormat = MTLPixelFormatRGB10A2Unorm;
    desc.width = width;
    desc.height = height;
    desc.arrayLength = 1;
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> output = [msl.device newTextureWithDescriptor:desc];
    REQUIRE(output != nil);
    desc.textureType = MTLTextureType2D;
    id<MTLTexture> direct_source = [msl.device newTextureWithDescriptor:desc];
    REQUIRE(direct_source != nil);
    [direct_source replaceRegion:MTLRegionMake2D(0, 0, width, height)
        mipmapLevel:0 withBytes:expected.data() bytesPerRow:width * 4];
    // Madden reinterprets an HDR attachment as packed UNORM at resolve time.
    // Preserve the 7e3 words through the direct source's RGBA16Float container.
    desc.pixelFormat = MTLPixelFormatRGBA16Float;
    id<MTLTexture> hdr_source = [msl.device newTextureWithDescriptor:desc];
    REQUIRE(hdr_source != nil);
    std::vector<_Float16> hdr(expected.size() * 4);
    for (size_t i = 0; i < expected.size(); ++i) {
      for (uint32_t c = 0; c < 3; ++c) {
        hdr[i * 4 + c] = _Float16(xenos::Float7e3To32(
            (expected[i] >> (c * 10)) & 1023));
      }
      hdr[i * 4 + 3] = _Float16(float(expected[i] >> 30) / 3.0f);
    }
    [hdr_source replaceRegion:MTLRegionMake2D(0, 0, width, height)
        mipmapLevel:0 withBytes:hdr.data() bytesPerRow:width * 8];
    // CanonicalResolveParams (30 words), identical to the production layout.
    uint32_t params[30] = {};
    params[1] = 1;  // pitch in tiles
    params[5] = uint32_t(edram.size());
    params[10] = 2;  // source k_2_10_10_10
    float bias = 1.0f;
    std::memcpy(&params[13], &bias, 4);
    params[14] = 2;  // guest width
    params[15] = 2;  // guest height
    params[16] = 7;  // destination packed 10:10:10:2
    uint32_t origin[2] = {};
    uint32_t src_info[6] = {2u, 0u, 0u, 0u, 0u, 0u};
    for (uint32_t source_kind : {0u, 1u, 2u}) {
      bool direct = source_kind != 0;
      src_info[0] = source_kind == 2 ? 3u : 2u;
      auto pipeline = msl.Pipeline(direct ? "resolve_direct_color_cs_1x"
                                         : "resolve_canonical_color_cs");
      auto command = [msl.queue commandBuffer];
      auto encoder = [command computeCommandEncoder];
      [encoder setComputePipelineState:pipeline];
      [encoder setBuffer:source offset:0 atIndex:0];
      [encoder setBytes:params length:sizeof(params) atIndex:1];
      [encoder setBytes:origin length:sizeof(origin) atIndex:2];
      [encoder setBytes:src_info length:sizeof(src_info) atIndex:3];
      [encoder setTexture:output atIndex:0];
      if (direct) {
        [encoder setTexture:source_kind == 2 ? hdr_source : direct_source
                    atIndex:1];
      }
      [encoder dispatchThreads:MTLSizeMake(width, height, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [encoder endEncoding];
      [command commit];
      [command waitUntilCompleted];
      REQUIRE(command.error == nil);
      std::vector<uint32_t> actual(expected.size());
      [output getBytes:actual.data() bytesPerRow:width * 4
          bytesPerImage:width * height * 4
          fromRegion:MTLRegionMake2D(0, 0, width, height)
          mipmapLevel:0 slice:0];
      INFO("scale=" << scale << " source_kind=" << source_kind);
      CHECK(actual == expected);
    }
  }
}

TEST_CASE("Direct extended color and fused resolves match canonical at scale",
          "[l1][metal][draw_resolution_scale][direct_fused]") {
  for (uint32_t scale : {1u, 2u, 3u}) {
    ScaledMsl msl;
    REQUIRE(msl.Init(scale, scale));
    const uint32_t gw = 16, gh = 8;
    const uint32_t hw = gw * scale, hh = gh * scale;
    const uint32_t pitch_tiles = 1;
    const uint32_t edram_words = 80 * 16 * scale * scale;
    // Test 64bpp raw-view k_16_16_16_16_FLOAT (format 7): RGBA16Uint texture
    // packed into canonical EDRAM vs direct 64_raw_1x and fused+fwd kernels.
    std::vector<uint16_t> raw_tex(hw * hh * 4);
    std::vector<uint32_t> edram(edram_words, 0u);
    for (uint32_t y = 0; y < hh; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        uint32_t i = y * hw + x;
        uint16_t h0 = uint16_t(0x3C00u + ((i * 13u) & 0x3FFu));
        uint16_t h1 = uint16_t(0x3800u + ((i * 29u) & 0x3FFu));
        uint16_t h2 = uint16_t(0x3400u + ((i * 47u) & 0x3FFu));
        uint16_t h3 = 0x3C00u;
        raw_tex[i * 4 + 0] = h0;
        raw_tex[i * 4 + 1] = h1;
        raw_tex[i * 4 + 2] = h2;
        raw_tex[i * 4 + 3] = h3;
        uint32_t off = ScaledEdramOffsetBytes(x, y, 0, pitch_tiles, 0, false, 1,
                                              0, scale, scale) /
                       4u;
        edram[off] = uint32_t(h0) | (uint32_t(h1) << 16u);
        edram[off + 1] = uint32_t(h2) | (uint32_t(h3) << 16u);
      }
    }
    id<MTLBuffer> canonical =
        [msl.device newBufferWithBytes:edram.data()
                                length:edram.size() * 4u
                               options:MTLResourceStorageModeShared];
    MTLTextureDescriptor* td = [[MTLTextureDescriptor alloc] init];
    td.textureType = MTLTextureType2D;
    td.pixelFormat = MTLPixelFormatRGBA16Uint;
    td.width = hw;
    td.height = hh;
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> direct_tex = [msl.device newTextureWithDescriptor:td];
    REQUIRE(direct_tex != nil);
    [direct_tex replaceRegion:MTLRegionMake2D(0, 0, hw, hh)
                  mipmapLevel:0
                    withBytes:raw_tex.data()
                  bytesPerRow:hw * 8];

    auto make_snap = [&]() {
      MTLTextureDescriptor* sd = [[MTLTextureDescriptor alloc] init];
      sd.textureType = MTLTextureType2DArray;
      sd.pixelFormat = MTLPixelFormatRGBA16Float;
      sd.width = hw;
      sd.height = hh;
      sd.arrayLength = 1;
      sd.storageMode = MTLStorageModeShared;
      sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
      return [msl.device newTextureWithDescriptor:sd];
    };
    auto make_fwd = [&]() {
      MTLTextureDescriptor* fd = [[MTLTextureDescriptor alloc] init];
      fd.textureType = MTLTextureType2D;
      fd.pixelFormat = MTLPixelFormatRGBA16Uint;
      fd.width = gw;
      fd.height = gh;
      fd.storageMode = MTLStorageModeShared;
      fd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
      return [msl.device newTextureWithDescriptor:fd];
    };
    const uint32_t dest_extent = 32u * 32u * 8u;
    auto make_buf = [&]() {
      id<MTLBuffer> b =
          [msl.device newBufferWithLength:dest_extent
                                  options:MTLResourceStorageModeShared];
      std::memset(b.contents, 0, dest_extent);
      return b;
    };
    id<MTLTexture> snap_ref = make_snap();
    id<MTLTexture> snap_dir = make_snap();
    id<MTLTexture> snap_fused = make_snap();
    id<MTLTexture> fwd_ref = make_fwd();
    id<MTLTexture> fwd_fused = make_fwd();
    id<MTLBuffer> buf_ref = make_buf();
    id<MTLBuffer> buf_dir = make_buf();
    id<MTLBuffer> buf_fused = make_buf();

    uint32_t params[30] = {};
    params[0] = 0;            // base
    params[1] = pitch_tiles;  // pitch
    params[2] = 0;            // msaa 1x
    params[3] = 0;            // is_depth
    params[4] = 1;            // fmt_log2 (64bpp)
    params[5] = edram_words;
    params[10] = 7;  // color_format k_16_16_16_16_FLOAT
    params[11] = 1;  // dest_swap
    float bias = 1.0f;
    std::memcpy(&params[13], &bias, 4);
    params[14] = gw;
    params[15] = gh;
    params[16] = 32;  // k_16_16_16_16_FLOAT texture dest
    params[17] = 3;   // dest_bpp_log2 = 8 bytes
    params[18] = 2;   // 8in32 endian
    params[19] = 0;   // raw_copy = 0
    params[20] = 1;   // scatter_enable
    params[21] = 0;   // dest_base
    params[22] = 32;  // dest_pitch_aligned
    params[25] = dest_extent;
    uint32_t origin[2] = {0, 0};
    uint32_t src_info[6] = {7u, 0u, 0u, 0u, 0u, 0u};
    uint32_t snap_pack_1010102 = 0;
    uint32_t fwd_params[5] = {2u, 2u, gw, gh, 0u};

    id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
    // Reference: canonical cs + canonical packed_fwd.
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline("resolve_canonical_color_cs")];
      [enc setBuffer:canonical offset:0 atIndex:0];
      [enc setBytes:params length:sizeof(params) atIndex:1];
      [enc setBytes:origin length:sizeof(origin) atIndex:2];
      [enc setTexture:snap_ref atIndex:0];
      [enc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline(
                                       "resolve_canonical_color_packed_fwd")];
      [enc setBuffer:canonical offset:0 atIndex:0];
      [enc setBuffer:buf_ref offset:0 atIndex:1];
      [enc setBytes:params length:sizeof(params) atIndex:2];
      [enc setBytes:fwd_params length:sizeof(fwd_params) atIndex:5];
      [enc setTexture:fwd_ref atIndex:2];
      [enc dispatchThreads:MTLSizeMake(gw, gh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    // Direct unfused: direct 64_raw_1x cs + packed.
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline(
                                       "resolve_direct_color_cs_64_raw_1x")];
      [enc setTexture:direct_tex atIndex:1];
      [enc setBytes:params length:sizeof(params) atIndex:1];
      [enc setBytes:origin length:sizeof(origin) atIndex:2];
      [enc setBytes:src_info length:sizeof(src_info) atIndex:3];
      [enc setTexture:snap_dir atIndex:0];
      [enc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline(
                                       "resolve_direct_color_packed_64_raw_1x")];
      [enc setTexture:direct_tex atIndex:0];
      [enc setBuffer:buf_dir offset:0 atIndex:1];
      [enc setBytes:params length:sizeof(params) atIndex:2];
      [enc setBytes:src_info length:sizeof(src_info) atIndex:3];
      [enc dispatchThreads:MTLSizeMake(gw, gh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    // Direct fused + forward in one dispatch.
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:
               msl.Pipeline("resolve_direct_color_fused_fwd_64_raw_1x")];
      [enc setTexture:direct_tex atIndex:1];
      [enc setBytes:params length:sizeof(params) atIndex:1];
      [enc setBytes:origin length:sizeof(origin) atIndex:2];
      [enc setBytes:src_info length:sizeof(src_info) atIndex:3];
      [enc setBuffer:buf_fused offset:0 atIndex:4];
      [enc setBytes:fwd_params length:sizeof(fwd_params) atIndex:5];
      [enc setBytes:&snap_pack_1010102
             length:sizeof(snap_pack_1010102)
            atIndex:6];
      [enc setTexture:snap_fused atIndex:0];
      [enc setTexture:fwd_fused atIndex:2];
      [enc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    [cb commit];
    [cb waitUntilCompleted];
    REQUIRE(cb.error == nil);

    std::vector<uint8_t> s_ref(hw * hh * 8), s_dir(hw * hh * 8),
        s_fus(hw * hh * 8);
    [snap_ref getBytes:s_ref.data()
           bytesPerRow:hw * 8
         bytesPerImage:hw * hh * 8
            fromRegion:MTLRegionMake2D(0, 0, hw, hh)
           mipmapLevel:0
                 slice:0];
    [snap_dir getBytes:s_dir.data()
           bytesPerRow:hw * 8
         bytesPerImage:hw * hh * 8
            fromRegion:MTLRegionMake2D(0, 0, hw, hh)
           mipmapLevel:0
                 slice:0];
    [snap_fused getBytes:s_fus.data()
             bytesPerRow:hw * 8
           bytesPerImage:hw * hh * 8
              fromRegion:MTLRegionMake2D(0, 0, hw, hh)
             mipmapLevel:0
                   slice:0];
    std::vector<uint8_t> f_ref(gw * gh * 8), f_fus(gw * gh * 8);
    [fwd_ref getBytes:f_ref.data()
          bytesPerRow:gw * 8
           fromRegion:MTLRegionMake2D(0, 0, gw, gh)
          mipmapLevel:0];
    [fwd_fused getBytes:f_fus.data()
            bytesPerRow:gw * 8
             fromRegion:MTLRegionMake2D(0, 0, gw, gh)
            mipmapLevel:0];
    INFO("scale=" << scale);
    CHECK(s_dir == s_ref);
    CHECK(s_fus == s_ref);
    CHECK(std::memcmp(buf_dir.contents, buf_ref.contents, dest_extent) == 0);
    CHECK(std::memcmp(buf_fused.contents, buf_ref.contents, dest_extent) == 0);
    CHECK(f_fus == f_ref);
  }
}

TEST_CASE("Direct depth and fused depth resolves match canonical at scale",
          "[l1][metal][draw_resolution_scale][direct_depth]") {
  for (uint32_t scale : {1u, 2u, 3u}) {
    ScaledMsl msl;
    REQUIRE(msl.Init(scale, scale));
    const uint32_t gw = 16, gh = 8;
    const uint32_t hw = gw * scale, hh = gh * scale;
    const uint32_t edram_words = 80 * 16 * scale * scale;
    // Create private Depth32Float_Stencil8 attachment, populate it via a
    // render pass (varying depth + stencil), pack to canonical, then compare
    // direct depth cs/raw/fused vs canonical cs/raw bit-for-bit.
    MTLTextureDescriptor* dd = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                     width:hw
                                    height:hh
                                 mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate;
    dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
               MTLTextureUsagePixelFormatView;
    id<MTLTexture> depth_tex = [msl.device newTextureWithDescriptor:dd];
    REQUIRE(depth_tex != nil);
    id<MTLTexture> stencil_view =
        [depth_tex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    REQUIRE(stencil_view != nil);

    // Fill canonical EDRAM with distinct D24FS8 words, materialize into
    // depth_tex, then compare direct resolve against canonical resolve.
    std::vector<uint32_t> init_edram(edram_words, 0u);
    for (uint32_t y = 0; y < hh; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        uint32_t i = y * hw + x;
        uint32_t d24 = 0x400000u + ((i * 997u) & 0x3FFFFFu);
        uint32_t sten = (i * 37u + 11u) & 0xFFu;
        uint32_t off = ScaledEdramOffsetBytes(x, y, 0, 1, 0, true, 0, 0, scale,
                                              scale) /
                       4u;
        init_edram[off] = (d24 << 8u) | sten;
      }
    }
    id<MTLBuffer> canonical =
        [msl.device newBufferWithBytes:init_edram.data()
                                length:init_edram.size() * 4u
                               options:MTLResourceStorageModeShared];
    // Populate depth_tex with varying per-pixel depth and stencil via
    // materialize_depth_sten_ms_range_fs (msaa=0, sample_count=1) so every
    // pixel has distinct depth24 and stencil8 values, then pack to canonical.
    MTLRenderPipelineDescriptor* rpd =
        [[MTLRenderPipelineDescriptor alloc] init];
    rpd.vertexFunction =
        xe::gpu::conformance::EdramTestFunction(msl.library, @"xe_depth_vs");
    rpd.fragmentFunction = xe::gpu::conformance::EdramTestFunction(
        msl.library, @"materialize_depth_sten_ms_range_fs");
    rpd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    rpd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    rpd.rasterSampleCount = 1;
    NSError* rpe = nil;
    id<MTLRenderPipelineState> mat_pso =
        [msl.device newRenderPipelineStateWithDescriptor:rpd error:&rpe];
    REQUIRE(mat_pso != nil);
    MTLDepthStencilDescriptor* dsd = [[MTLDepthStencilDescriptor alloc] init];
    dsd.depthCompareFunction = MTLCompareFunctionAlways;
    dsd.depthWriteEnabled = YES;
    MTLStencilDescriptor* sd_s = [[MTLStencilDescriptor alloc] init];
    sd_s.stencilCompareFunction = MTLCompareFunctionAlways;
    sd_s.depthStencilPassOperation = MTLStencilOperationReplace;
    sd_s.writeMask = 0xFF;
    dsd.frontFaceStencil = sd_s;
    dsd.backFaceStencil = sd_s;
    id<MTLDepthStencilState> dss =
        [msl.device newDepthStencilStateWithDescriptor:dsd];
    {
      MTLRenderPassDescriptor* rp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      rp.depthAttachment.texture = depth_tex;
      rp.depthAttachment.loadAction = MTLLoadActionDontCare;
      rp.depthAttachment.storeAction = MTLStoreActionStore;
      rp.stencilAttachment.texture = depth_tex;
      rp.stencilAttachment.loadAction = MTLLoadActionDontCare;
      rp.stencilAttachment.storeAction = MTLStoreActionStore;
      id<MTLCommandBuffer> cb0 = [msl.queue commandBuffer];
      id<MTLRenderCommandEncoder> renc =
          [cb0 renderCommandEncoderWithDescriptor:rp];
      uint32_t sp[6] = {0, 1, 0, 2, 0, edram_words};
      uint32_t rng[2] = {0, 2048};
      uint32_t hl = 0;
      id<MTLBuffer> dummy_lane =
          [msl.device newBufferWithLength:16
                                  options:MTLResourceStorageModeShared];
      [renc setRenderPipelineState:mat_pso];
      [renc setDepthStencilState:dss];
      [renc setFragmentBuffer:canonical offset:0 atIndex:0];
      [renc setFragmentBytes:sp length:sizeof(sp) atIndex:1];
      [renc setFragmentBytes:rng length:sizeof(rng) atIndex:2];
      [renc setFragmentBytes:&hl length:sizeof(hl) atIndex:3];
      [renc setFragmentBuffer:dummy_lane offset:0 atIndex:4];
      [renc drawPrimitives:MTLPrimitiveTypeTriangle
               vertexStart:0
               vertexCount:3];
      [renc endEncoding];
      auto penc = [cb0 computeCommandEncoder];
      [penc setComputePipelineState:msl.Pipeline("pack_depth")];
      [penc setTexture:depth_tex atIndex:0];
      [penc setTexture:stencil_view atIndex:1];
      [penc setBuffer:canonical offset:0 atIndex:0];
      [penc setBytes:sp length:sizeof(sp) atIndex:1];
      [penc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [penc endEncoding];
      [cb0 commit];
      [cb0 waitUntilCompleted];
      REQUIRE(cb0.error == nil);
    }

    auto make_snap = [&]() {
      MTLTextureDescriptor* sd = [[MTLTextureDescriptor alloc] init];
      sd.textureType = MTLTextureType2DArray;
      sd.pixelFormat = MTLPixelFormatR32Float;
      sd.width = hw;
      sd.height = hh;
      sd.arrayLength = 1;
      sd.storageMode = MTLStorageModeShared;
      sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
      return [msl.device newTextureWithDescriptor:sd];
    };
    const uint32_t dest_extent = 32u * 32u * 4u;
    auto make_buf = [&]() {
      id<MTLBuffer> b =
          [msl.device newBufferWithLength:dest_extent
                                  options:MTLResourceStorageModeShared];
      std::memset(b.contents, 0, dest_extent);
      return b;
    };
    id<MTLTexture> snap_ref = make_snap();
    id<MTLTexture> snap_dir = make_snap();
    id<MTLTexture> snap_fused = make_snap();
    id<MTLBuffer> buf_ref = make_buf();
    id<MTLBuffer> buf_dir = make_buf();
    id<MTLBuffer> buf_fused = make_buf();

    uint32_t params[30] = {};
    params[0] = 0;  // base
    params[1] = 1;  // pitch
    params[2] = 0;  // msaa 1x
    params[3] = 2;  // is_depth = kD24FS8
    params[4] = 0;
    params[5] = edram_words;
    float bias = 1.0f;
    std::memcpy(&params[13], &bias, 4);
    params[14] = gw;
    params[15] = gh;
    params[17] = 2;  // 32bpp
    params[18] = 2;  // 8in32 endian
    params[19] = 1;  // raw
    params[20] = 1;  // scatter
    params[22] = 32;
    params[25] = dest_extent;
    uint32_t origin[2] = {0, 0};

    id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline("resolve_canonical_depth_cs")];
      [enc setBuffer:canonical offset:0 atIndex:0];
      [enc setBytes:params length:sizeof(params) atIndex:1];
      [enc setBytes:origin length:sizeof(origin) atIndex:2];
      [enc setTexture:snap_ref atIndex:0];
      [enc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline("resolve_canonical_depth_raw")];
      [enc setBuffer:canonical offset:0 atIndex:0];
      [enc setBuffer:buf_ref offset:0 atIndex:1];
      [enc setBytes:params length:sizeof(params) atIndex:2];
      [enc dispatchThreads:MTLSizeMake(gw, gh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline("resolve_direct_depth_cs_1x")];
      [enc setTexture:depth_tex atIndex:1];
      [enc setBytes:params length:sizeof(params) atIndex:1];
      [enc setBytes:origin length:sizeof(origin) atIndex:2];
      [enc setTexture:snap_dir atIndex:0];
      [enc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline("resolve_direct_depth_raw_1x")];
      [enc setTexture:depth_tex atIndex:0];
      [enc setTexture:stencil_view atIndex:1];
      [enc setBuffer:buf_dir offset:0 atIndex:1];
      [enc setBytes:params length:sizeof(params) atIndex:2];
      [enc dispatchThreads:MTLSizeMake(gw, gh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline(
                                       "resolve_direct_depth_fused_1x")];
      [enc setTexture:depth_tex atIndex:1];
      [enc setTexture:stencil_view atIndex:3];
      [enc setBytes:params length:sizeof(params) atIndex:1];
      [enc setBytes:origin length:sizeof(origin) atIndex:2];
      [enc setBuffer:buf_fused offset:0 atIndex:4];
      [enc setTexture:snap_fused atIndex:0];
      [enc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    [cb commit];
    [cb waitUntilCompleted];
    REQUIRE(cb.error == nil);

    std::vector<uint32_t> s_ref(hw * hh), s_dir(hw * hh), s_fus(hw * hh);
    [snap_ref getBytes:s_ref.data()
           bytesPerRow:hw * 4
         bytesPerImage:hw * hh * 4
            fromRegion:MTLRegionMake2D(0, 0, hw, hh)
           mipmapLevel:0
                 slice:0];
    [snap_dir getBytes:s_dir.data()
           bytesPerRow:hw * 4
         bytesPerImage:hw * hh * 4
            fromRegion:MTLRegionMake2D(0, 0, hw, hh)
           mipmapLevel:0
                 slice:0];
    [snap_fused getBytes:s_fus.data()
             bytesPerRow:hw * 4
           bytesPerImage:hw * hh * 4
              fromRegion:MTLRegionMake2D(0, 0, hw, hh)
             mipmapLevel:0
                   slice:0];
    INFO("scale=" << scale);
    CHECK(s_dir == s_ref);
    CHECK(s_fus == s_ref);
    CHECK(std::memcmp(buf_dir.contents, buf_ref.contents, dest_extent) == 0);
    CHECK(std::memcmp(buf_fused.contents, buf_ref.contents, dest_extent) == 0);
  }
}

TEST_CASE("Direct kD24S8 depth resolves match canonical bit-for-bit in [0.75, 1.0]",
          "[l1][metal][draw_resolution_scale][direct_depth][unorm24]") {
  // Regression test for 02e2ecd9d: multiplying round(d * 16777215.0) by
  // float32(1.0 / 16777215.0) (= 0x33800001) biased 100% of depth values in
  // [0.75, 1.0) upward by +1 ULP (and clamped 0xFFFFFE to 1.0), breaking
  // LessEqual depth-tested composite passes in Madden NFL 13/15/16/17/25 and
  // NCAA Football 14.
  for (uint32_t scale : {1u, 2u}) {
    ScaledMsl msl;
    REQUIRE(msl.Init(scale, scale));
    const uint32_t gw = 16, gh = 8;
    const uint32_t hw = gw * scale, hh = gh * scale;
    const uint32_t edram_words = 80 * 16 * scale * scale;

    MTLTextureDescriptor* dd = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                     width:hw
                                    height:hh
                                 mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate;
    dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
               MTLTextureUsagePixelFormatView;
    id<MTLTexture> depth_tex = [msl.device newTextureWithDescriptor:dd];
    REQUIRE(depth_tex != nil);
    id<MTLTexture> stencil_view =
        [depth_tex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    REQUIRE(stencil_view != nil);

    // Populate canonical EDRAM with kD24S8 words spanning [0, 1], heavily
    // exercising [0.75, 1.0] (0xC00000..0xFFFFFF including 0xFFFFFE).
    static constexpr uint32_t kEdgeD24[] = {
        0x000000u, 0x000001u, 0x7FFFFFu, 0x800000u,
        0xBFFFFFu, 0xC00000u, 0xC00001u, 0xE00000u,
        0xF80000u, 0xFFFFFDu, 0xFFFFFEu, 0xFFFFFFu,
    };
    std::vector<uint32_t> init_edram(edram_words, 0u);
    for (uint32_t y = 0; y < hh; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        uint32_t i = y * hw + x;
        uint32_t d24 =
            i < std::size(kEdgeD24)
                ? kEdgeD24[i]
                : (0xC00000u + ((i * 32749u) & 0x3FFFFFu));
        uint32_t sten = (i * 29u + 7u) & 0xFFu;
        uint32_t off = ScaledEdramOffsetBytes(x, y, 0, 1, 0, true, 0, 0, scale,
                                              scale) /
                       4u;
        init_edram[off] = (d24 << 8u) | sten;
      }
    }
    id<MTLBuffer> canonical =
        [msl.device newBufferWithBytes:init_edram.data()
                                length:init_edram.size() * 4u
                               options:MTLResourceStorageModeShared];

    MTLRenderPipelineDescriptor* rpd =
        [[MTLRenderPipelineDescriptor alloc] init];
    rpd.vertexFunction =
        xe::gpu::conformance::EdramTestFunction(msl.library, @"xe_depth_vs");
    rpd.fragmentFunction = xe::gpu::conformance::EdramTestFunction(
        msl.library, @"materialize_depth_sten_ms_range_fs");
    rpd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    rpd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    rpd.rasterSampleCount = 1;
    NSError* rpe = nil;
    id<MTLRenderPipelineState> mat_pso =
        [msl.device newRenderPipelineStateWithDescriptor:rpd error:&rpe];
    REQUIRE(mat_pso != nil);

    MTLDepthStencilDescriptor* dsd = [[MTLDepthStencilDescriptor alloc] init];
    dsd.depthCompareFunction = MTLCompareFunctionAlways;
    dsd.depthWriteEnabled = YES;
    MTLStencilDescriptor* sd_s = [[MTLStencilDescriptor alloc] init];
    sd_s.stencilCompareFunction = MTLCompareFunctionAlways;
    sd_s.depthStencilPassOperation = MTLStencilOperationReplace;
    sd_s.writeMask = 0xFF;
    dsd.frontFaceStencil = sd_s;
    dsd.backFaceStencil = sd_s;
    id<MTLDepthStencilState> dss =
        [msl.device newDepthStencilStateWithDescriptor:dsd];

    {
      MTLRenderPassDescriptor* rp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      rp.depthAttachment.texture = depth_tex;
      rp.depthAttachment.loadAction = MTLLoadActionDontCare;
      rp.depthAttachment.storeAction = MTLStoreActionStore;
      rp.stencilAttachment.texture = depth_tex;
      rp.stencilAttachment.loadAction = MTLLoadActionDontCare;
      rp.stencilAttachment.storeAction = MTLStoreActionStore;
      id<MTLCommandBuffer> cb0 = [msl.queue commandBuffer];
      id<MTLRenderCommandEncoder> renc =
          [cb0 renderCommandEncoderWithDescriptor:rp];
      uint32_t sp[6] = {0, 1, 0, 1, 0, edram_words};  // is_depth = 1 (kD24S8)
      uint32_t rng[2] = {0, 2048};
      uint32_t hl = 0;
      id<MTLBuffer> dummy_lane =
          [msl.device newBufferWithLength:16
                                  options:MTLResourceStorageModeShared];
      [renc setRenderPipelineState:mat_pso];
      [renc setDepthStencilState:dss];
      [renc setFragmentBuffer:canonical offset:0 atIndex:0];
      [renc setFragmentBytes:sp length:sizeof(sp) atIndex:1];
      [renc setFragmentBytes:rng length:sizeof(rng) atIndex:2];
      [renc setFragmentBytes:&hl length:sizeof(hl) atIndex:3];
      [renc setFragmentBuffer:dummy_lane offset:0 atIndex:4];
      [renc drawPrimitives:MTLPrimitiveTypeTriangle
               vertexStart:0
               vertexCount:3];
      [renc endEncoding];
      [cb0 commit];
      [cb0 waitUntilCompleted];
      REQUIRE(cb0.error == nil);
    }

    auto make_snap_cs = [&]() {
      MTLTextureDescriptor* sd = [[MTLTextureDescriptor alloc] init];
      sd.textureType = MTLTextureType2DArray;
      sd.pixelFormat = MTLPixelFormatR32Float;
      sd.width = hw;
      sd.height = hh;
      sd.arrayLength = 1;
      sd.storageMode = MTLStorageModeShared;
      sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
      return [msl.device newTextureWithDescriptor:sd];
    };
    auto make_snap_fs = [&]() {
      MTLTextureDescriptor* sd = [MTLTextureDescriptor
          texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                       width:hw
                                      height:hh
                                   mipmapped:NO];
      sd.storageMode = MTLStorageModeShared;
      sd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      return [msl.device newTextureWithDescriptor:sd];
    };
    id<MTLTexture> snap_ref = make_snap_cs();
    id<MTLTexture> snap_dir_cs = make_snap_cs();
    id<MTLTexture> snap_dir_fs = make_snap_fs();
    id<MTLTexture> snap_fast_fs = make_snap_fs();

    auto make_fs_pso = [&](NSString* fn) {
      MTLRenderPipelineDescriptor* d =
          [[MTLRenderPipelineDescriptor alloc] init];
      d.vertexFunction =
          xe::gpu::conformance::EdramTestFunction(msl.library, @"xe_color_vs");
      d.fragmentFunction =
          xe::gpu::conformance::EdramTestFunction(msl.library, fn);
      d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
      NSError* e = nil;
      id<MTLRenderPipelineState> pso =
          [msl.device newRenderPipelineStateWithDescriptor:d error:&e];
      REQUIRE(pso != nil);
      return pso;
    };
    id<MTLRenderPipelineState> dir_fs_pso =
        make_fs_pso(@"resolve_direct_depth_fs_1x");
    id<MTLRenderPipelineState> fast_fs_pso =
        make_fs_pso(@"resolve_direct_depth_fast_1x_fs");

    uint32_t params[30] = {};
    params[0] = 0;  // base
    params[1] = 1;  // pitch
    params[2] = 0;  // msaa 1x
    params[3] = 1;  // is_depth = kD24S8 (unorm24)
    params[4] = 0;
    params[5] = edram_words;
    float bias = 1.0f;
    std::memcpy(&params[13], &bias, 4);
    params[14] = gw;
    params[15] = gh;
    uint32_t origin[2] = {0, 0};

    id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline("resolve_canonical_depth_cs")];
      [enc setBuffer:canonical offset:0 atIndex:0];
      [enc setBytes:params length:sizeof(params) atIndex:1];
      [enc setBytes:origin length:sizeof(origin) atIndex:2];
      [enc setTexture:snap_ref atIndex:0];
      [enc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    {
      auto enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline("resolve_direct_depth_cs_1x")];
      [enc setTexture:depth_tex atIndex:1];
      [enc setBytes:params length:sizeof(params) atIndex:1];
      [enc setBytes:origin length:sizeof(origin) atIndex:2];
      [enc setTexture:snap_dir_cs atIndex:0];
      [enc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
    }
    auto run_fs = [&](id<MTLRenderPipelineState> pso, id<MTLTexture> dst) {
      MTLRenderPassDescriptor* rp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      rp.colorAttachments[0].texture = dst;
      rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> renc =
          [cb renderCommandEncoderWithDescriptor:rp];
      [renc setRenderPipelineState:pso];
      [renc setFragmentTexture:depth_tex atIndex:1];
      [renc setFragmentBytes:params length:sizeof(params) atIndex:1];
      [renc drawPrimitives:MTLPrimitiveTypeTriangle
               vertexStart:0
               vertexCount:3];
      [renc endEncoding];
    };
    run_fs(dir_fs_pso, snap_dir_fs);
    run_fs(fast_fs_pso, snap_fast_fs);
    [cb commit];
    [cb waitUntilCompleted];
    REQUIRE(cb.error == nil);

    std::vector<uint32_t> s_ref(hw * hh), s_cs(hw * hh), s_fs(hw * hh),
        s_fast(hw * hh);
    [snap_ref getBytes:s_ref.data()
           bytesPerRow:hw * 4
         bytesPerImage:hw * hh * 4
            fromRegion:MTLRegionMake2D(0, 0, hw, hh)
           mipmapLevel:0
                 slice:0];
    [snap_dir_cs getBytes:s_cs.data()
              bytesPerRow:hw * 4
            bytesPerImage:hw * hh * 4
               fromRegion:MTLRegionMake2D(0, 0, hw, hh)
              mipmapLevel:0
                    slice:0];
    [snap_dir_fs getBytes:s_fs.data()
              bytesPerRow:hw * 4
               fromRegion:MTLRegionMake2D(0, 0, hw, hh)
              mipmapLevel:0];
    [snap_fast_fs getBytes:s_fast.data()
               bytesPerRow:hw * 4
                fromRegion:MTLRegionMake2D(0, 0, hw, hh)
               mipmapLevel:0];
    INFO("scale=" << scale);
    CHECK(s_cs == s_ref);
    CHECK(s_fs == s_ref);
    CHECK(s_fast == s_ref);
  }
}

TEST_CASE("Tight materialize pass preserves rows below misaligned work_height",
          "[l1][metal][tight_materialize]") {
  // Unit contract: MTLLoadActionDontCare is only allowed when the pass covers
  // the full attachment height (work_height == texture_height) and the tile
  // range covers every row from base_tiles. Any partial-height pass (including
  // 16 px EDRAM tile heights that land mid-32 px TBDR tile) must keep Load.
  const uint32_t pitch_tiles = 2;  // 160 px wide at 1x (2 * 80)
  const uint32_t tex_height = 160;
  for (uint32_t partial_rows : {1u, 3u, 5u, 7u}) {
    const uint32_t work_height = partial_rows * xenos::kEdramTileHeightSamples;
    const uint32_t end_tiles = partial_rows * pitch_tiles;
    CHECK_FALSE(CanonicalMaterializeRangeAllowsDontCare(
        0u, pitch_tiles, 0u, 0u, end_tiles, work_height, tex_height, 1u));
    // Even if end_tiles covers the whole texture, a truncated pass height must
    // still refuse DontCare.
    CHECK_FALSE(CanonicalMaterializeRangeAllowsDontCare(
        0u, pitch_tiles, 0u, 0u, 10u * pitch_tiles, work_height, tex_height,
        1u));
  }
  // MSAA 2x (8 px tile rows) partial heights must also refuse DontCare.
  CHECK_FALSE(CanonicalMaterializeRangeAllowsDontCare(
      0u, pitch_tiles, uint32_t(xenos::MsaaSamples::k2X), 0u, 3u * pitch_tiles,
      24u, tex_height, 1u));
  // Non-zero start_tiles past base_tiles refuses DontCare even at full height.
  CHECK_FALSE(CanonicalMaterializeRangeAllowsDontCare(
      0u, pitch_tiles, 0u, pitch_tiles, 10u * pitch_tiles, tex_height,
      tex_height, 1u));
  // Full attachment height with full tile coverage allows DontCare.
  CHECK(CanonicalMaterializeRangeAllowsDontCare(
      0u, pitch_tiles, 0u, 0u, 10u * pitch_tiles, tex_height, tex_height, 1u));

  // Live Metal GPU check on private (compressible on Apple Silicon) color and
  // depth attachments: pre-clear to a sentinel value, then run the production
  // range materialize fragment passes with pass.renderTargetHeight =
  // work_height for misaligned heights (16, 48, 80, 112 px) and full height
  // (160 px). Every row in [work_height, tex_height) must retain the sentinel.
  ScaledMsl msl;
  REQUIRE(msl.Init(1u, 1u));

  const uint32_t width = 160;
  const uint32_t height = tex_height;
  const uint32_t total_tiles = (height / xenos::kEdramTileHeightSamples) *
                               pitch_tiles;
  const uint32_t edram_words = total_tiles * xenos::kEdramTileWidthSamples *
                               xenos::kEdramTileHeightSamples;

  // Color payload: R=0x22, G=0x99, B=0xEE, A=0xFF (0xFFEE9922 in RGBA8).
  const uint32_t color_word = PackEdramColor8888(0x22u, 0x99u, 0xEEu, 0xFFu);
  const uint32_t color_sentinel =
      PackEdramColor8888(0xCCu, 0x66u, 0x33u, 0xFFu);
  std::vector<uint32_t> color_edram(edram_words, color_word);
  id<MTLBuffer> color_canonical =
      [msl.device newBufferWithBytes:color_edram.data()
                              length:color_edram.size() * sizeof(uint32_t)
                             options:MTLResourceStorageModeShared];
  REQUIRE(color_canonical != nil);

  // Depth payload: D24UNORM = 0xC00000 (0.75f); sentinel clear = 0.25f.
  const uint32_t depth_word = PackEdramDepthStencil(0xC00000u, 0u);
  const float expected_depth = float(0xC00000u) / float(0xFFFFFFu);
  const float sentinel_depth = 0.25f;
  std::vector<uint32_t> depth_edram(edram_words, depth_word);
  id<MTLBuffer> depth_canonical =
      [msl.device newBufferWithBytes:depth_edram.data()
                              length:depth_edram.size() * sizeof(uint32_t)
                             options:MTLResourceStorageModeShared];
  REQUIRE(depth_canonical != nil);
  id<MTLBuffer> dummy_lane =
      [msl.device newBufferWithLength:sizeof(float)
                              options:MTLResourceStorageModeShared];
  REQUIRE(dummy_lane != nil);

  // Build production fragment materialize render pipelines.
  NSError* err = nil;
  MTLRenderPipelineDescriptor* color_pipe_desc =
      [[MTLRenderPipelineDescriptor alloc] init];
  color_pipe_desc.vertexFunction =
      xe::gpu::conformance::EdramTestFunction(msl.library, @"xe_color_vs");
  color_pipe_desc.fragmentFunction = xe::gpu::conformance::EdramTestFunction(
      msl.library, @"materialize_color_ms_range_fs");
  color_pipe_desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
  id<MTLRenderPipelineState> color_pipe =
      [msl.device newRenderPipelineStateWithDescriptor:color_pipe_desc
                                                 error:&err];
  REQUIRE(color_pipe != nil);
  REQUIRE(err == nil);

  MTLRenderPipelineDescriptor* depth_pipe_desc =
      [[MTLRenderPipelineDescriptor alloc] init];
  depth_pipe_desc.vertexFunction =
      xe::gpu::conformance::EdramTestFunction(msl.library, @"xe_depth_vs");
  depth_pipe_desc.fragmentFunction = xe::gpu::conformance::EdramTestFunction(
      msl.library, @"materialize_depth_ms_range_fs");
  depth_pipe_desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
  id<MTLRenderPipelineState> depth_pipe =
      [msl.device newRenderPipelineStateWithDescriptor:depth_pipe_desc
                                                 error:&err];
  REQUIRE(depth_pipe != nil);
  REQUIRE(err == nil);

  MTLDepthStencilDescriptor* ds_desc = [[MTLDepthStencilDescriptor alloc] init];
  ds_desc.depthCompareFunction = MTLCompareFunctionAlways;
  ds_desc.depthWriteEnabled = YES;
  id<MTLDepthStencilState> depth_always =
      [msl.device newDepthStencilStateWithDescriptor:ds_desc];
  REQUIRE(depth_always != nil);

  MTLTextureDescriptor* color_tex_desc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                   width:width
                                  height:height
                               mipmapped:NO];
  color_tex_desc.storageMode = MTLStorageModePrivate;
  color_tex_desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  id<MTLTexture> color_tex =
      [msl.device newTextureWithDescriptor:color_tex_desc];
  REQUIRE(color_tex != nil);

  MTLTextureDescriptor* depth_tex_desc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                   width:width
                                  height:height
                               mipmapped:NO];
  depth_tex_desc.storageMode = MTLStorageModePrivate;
  depth_tex_desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  id<MTLTexture> depth_tex =
      [msl.device newTextureWithDescriptor:depth_tex_desc];
  REQUIRE(depth_tex != nil);

  const NSUInteger readback_bytes = width * height * sizeof(uint32_t);
  id<MTLBuffer> color_readback =
      [msl.device newBufferWithLength:readback_bytes
                              options:MTLResourceStorageModeShared];
  id<MTLBuffer> depth_readback =
      [msl.device newBufferWithLength:readback_bytes
                              options:MTLResourceStorageModeShared];
  REQUIRE(color_readback != nil);
  REQUIRE(depth_readback != nil);

  struct RangeParams {
    uint32_t start_tiles;
    uint32_t end_tiles;
  };
  const uint32_t color_format = 0u;  // k_8_8_8_8
  const uint32_t hl_mode = 0u;

  for (uint32_t tile_rows : {1u, 3u, 5u, 7u, 10u}) {
    const NSUInteger work_height =
        NSUInteger(tile_rows) * xenos::kEdramTileHeightSamples;
    const uint32_t end_tiles = tile_rows * pitch_tiles;
    const bool full_cover = CanonicalMaterializeRangeAllowsDontCare(
        0u, pitch_tiles, 0u, 0u, end_tiles, work_height, height, 1u);
    CHECK(full_cover == (work_height == height));

    id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
    // 1) Pre-fill full attachments with sentinel values.
    {
      MTLRenderPassDescriptor* clear_pass =
          [MTLRenderPassDescriptor renderPassDescriptor];
      clear_pass.colorAttachments[0].texture = color_tex;
      clear_pass.colorAttachments[0].loadAction = MTLLoadActionClear;
      clear_pass.colorAttachments[0].storeAction = MTLStoreActionStore;
      clear_pass.colorAttachments[0].clearColor =
          MTLClearColorMake(double(0xCC) / 255.0, double(0x66) / 255.0,
                            double(0x33) / 255.0, 1.0);
      clear_pass.depthAttachment.texture = depth_tex;
      clear_pass.depthAttachment.loadAction = MTLLoadActionClear;
      clear_pass.depthAttachment.storeAction = MTLStoreActionStore;
      clear_pass.depthAttachment.clearDepth = sentinel_depth;
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:clear_pass];
      [enc endEncoding];
    }
    // 2) Tight color fragment materialize pass.
    {
      EdramSurfaceParams sp{0u, pitch_tiles, 0u, 0u, 0u, edram_words};
      RangeParams range{0u, end_tiles};
      MTLRenderPassDescriptor* pass =
          [MTLRenderPassDescriptor renderPassDescriptor];
      pass.renderTargetWidth = width;
      pass.renderTargetHeight = work_height;
      pass.colorAttachments[0].texture = color_tex;
      pass.colorAttachments[0].loadAction =
          full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
      pass.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:pass];
      [enc setScissorRect:MTLScissorRect{0, 0, width, work_height}];
      [enc setRenderPipelineState:color_pipe];
      [enc setFragmentBuffer:color_canonical offset:0 atIndex:0];
      [enc setFragmentBytes:&sp length:sizeof(sp) atIndex:1];
      [enc setFragmentBytes:&color_format length:sizeof(color_format) atIndex:2];
      [enc setFragmentBytes:&range length:sizeof(range) atIndex:3];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
    }
    // 3) Tight depth fragment materialize pass.
    {
      EdramSurfaceParams sp{0u, pitch_tiles, 0u, 1u, 0u, edram_words};
      RangeParams range{0u, end_tiles};
      MTLRenderPassDescriptor* pass =
          [MTLRenderPassDescriptor renderPassDescriptor];
      pass.renderTargetWidth = width;
      pass.renderTargetHeight = work_height;
      pass.depthAttachment.texture = depth_tex;
      pass.depthAttachment.loadAction =
          full_cover ? MTLLoadActionDontCare : MTLLoadActionLoad;
      pass.depthAttachment.storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:pass];
      [enc setScissorRect:MTLScissorRect{0, 0, width, work_height}];
      [enc setRenderPipelineState:depth_pipe];
      [enc setDepthStencilState:depth_always];
      [enc setFragmentBuffer:depth_canonical offset:0 atIndex:0];
      [enc setFragmentBytes:&sp length:sizeof(sp) atIndex:1];
      [enc setFragmentBytes:&range length:sizeof(range) atIndex:2];
      [enc setFragmentBytes:&hl_mode length:sizeof(hl_mode) atIndex:3];
      [enc setFragmentBuffer:dummy_lane offset:0 atIndex:4];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
    }
    // 4) Blit both attachments to shared readback buffers.
    {
      id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
      [blit copyFromTexture:color_tex
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(width, height, 1)
                   toBuffer:color_readback
          destinationOffset:0
     destinationBytesPerRow:width * sizeof(uint32_t)
   destinationBytesPerImage:readback_bytes];
      [blit copyFromTexture:depth_tex
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(width, height, 1)
                   toBuffer:depth_readback
          destinationOffset:0
     destinationBytesPerRow:width * sizeof(float)
   destinationBytesPerImage:readback_bytes];
      [blit endEncoding];
    }
    [cb commit];
    [cb waitUntilCompleted];
    REQUIRE(cb.error == nil);

    const auto* color_px = static_cast<const uint32_t*>(color_readback.contents);
    const auto* depth_px = static_cast<const float*>(depth_readback.contents);
    uint32_t color_mismatches_in = 0, color_mismatches_below = 0;
    uint32_t depth_mismatches_in = 0, depth_mismatches_below = 0;
    for (uint32_t y = 0; y < height; ++y) {
      const bool in_range = y < work_height;
      for (uint32_t x = 0; x < width; ++x) {
        const uint32_t idx = y * width + x;
        if (in_range) {
          if (color_px[idx] != color_word) ++color_mismatches_in;
          if (std::abs(depth_px[idx] - expected_depth) > 1e-5f) {
            ++depth_mismatches_in;
          }
        } else {
          if (color_px[idx] != color_sentinel) ++color_mismatches_below;
          if (std::abs(depth_px[idx] - sentinel_depth) > 1e-5f) {
            ++depth_mismatches_below;
          }
        }
      }
    }
    INFO("tile_rows=" << tile_rows << " work_height=" << work_height);
    CHECK(color_mismatches_in == 0);
    CHECK(color_mismatches_below == 0);
    CHECK(depth_mismatches_in == 0);
    CHECK(depth_mismatches_below == 0);
  }
}

TEST_CASE("Scaled canonical EDRAM: lazy tile-range clear matches resolve_canonical_clear",
          "[metal][scaled_edram][lazy_clear]") {
  const uint32_t scales[][2] = {{1, 1}, {2, 2}, {3, 3}};
  for (const auto& sc : scales) {
    const uint32_t sx = sc[0], sy = sc[1];
    ScaledMsl msl;
    if (!msl.Init(sx, sy)) {
      WARN("No Metal device available");
      return;
    }
    id<MTLFunction> fn_ref = xe::gpu::conformance::EdramTestFunction(
        msl.library, @"resolve_canonical_clear");
    id<MTLFunction> fn_fast = xe::gpu::conformance::EdramTestFunction(
        msl.library, @"clear_canonical_tiles_range");
    REQUIRE(fn_ref != nil);
    REQUIRE(fn_fast != nil);
    NSError* err = nil;
    id<MTLComputePipelineState> pso_ref =
        [msl.device newComputePipelineStateWithFunction:fn_ref error:&err];
    REQUIRE(pso_ref != nil);
    id<MTLComputePipelineState> pso_fast =
        [msl.device newComputePipelineStateWithFunction:fn_fast error:&err];
    REQUIRE(pso_fast != nil);

    const uint32_t words_per_tile = 80u * 16u * sx * sy;
    const uint32_t total_tiles = 12u;
    const uint32_t total_words = total_tiles * words_per_tile;
    const size_t buf_bytes = size_t(total_words) * sizeof(uint32_t);
    id<MTLBuffer> buf_ref =
        [msl.device newBufferWithLength:buf_bytes
                                options:MTLResourceStorageModeShared];
    id<MTLBuffer> buf_fast =
        [msl.device newBufferWithLength:buf_bytes
                                options:MTLResourceStorageModeShared];
    REQUIRE(buf_ref != nil);
    REQUIRE(buf_fast != nil);

    struct Case {
      uint32_t msaa;
      uint32_t is_depth;
      uint32_t fmt_log2;
      uint32_t lo;
      uint32_t hi;
    };
    const Case cases[] = {
        {0u, 0u, 0u, 0xA1B2C3D4u, 0xA1B2C3D4u},  // 1x 32bpp color
        {2u, 1u, 0u, 0x7F80005Au, 0x7F80005Au},  // 4x depth+stencil
        {1u, 0u, 1u, 0x11223344u, 0x55667788u},  // 2x 64bpp color
    };
    for (const auto& c : cases) {
      std::memset(buf_ref.contents, 0xCC, buf_bytes);
      std::memset(buf_fast.contents, 0xCC, buf_bytes);
      const uint32_t base_tile = 2u;
      const uint32_t pitch_tiles = 3u;
      const uint32_t rows_tiles = 2u;
      const uint32_t tile_w = (80u >> c.fmt_log2) >> (c.msaa >= 2u ? 1u : 0u);
      const uint32_t tile_h = 16u >> (c.msaa >= 1u ? 1u : 0u);
      const uint32_t width = pitch_tiles * tile_w;
      const uint32_t height = rows_tiles * tile_h;
      struct RefParams {
        uint32_t base, pitch, msaa, is_depth, fmt_log2, words;
        uint32_t source_x, source_y, width, height, clear_lo, clear_hi;
      } ref_p{base_tile, pitch_tiles, c.msaa, c.is_depth, c.fmt_log2,
              total_words, 0u, 0u, width, height, c.lo, c.hi};
      struct FastParams {
        uint32_t start_tile, tile_count, clear_lo, clear_hi, words;
      } fast_p{base_tile, pitch_tiles * rows_tiles, c.lo, c.hi, total_words};

      id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:pso_ref];
      [enc setBuffer:buf_ref offset:0 atIndex:0];
      [enc setBytes:&ref_p length:sizeof(ref_p) atIndex:1];
      [enc dispatchThreadgroups:MTLSizeMake((width * sx + 7u) / 8u,
                                            (height * sy + 7u) / 8u,
                                            1u << c.msaa)
          threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
      [enc setComputePipelineState:pso_fast];
      [enc setBuffer:buf_fast offset:0 atIndex:0];
      [enc setBytes:&fast_p length:sizeof(fast_p) atIndex:1];
      const uint32_t total_pairs =
          (fast_p.tile_count * words_per_tile) >> 1u;
      [enc dispatchThreads:MTLSizeMake(total_pairs, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
      [enc endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      REQUIRE(cb.error == nil);

      INFO("scale=" << sx << "x" << sy << " msaa=" << c.msaa
                    << " depth=" << c.is_depth << " fmt_log2=" << c.fmt_log2);
      CHECK(std::memcmp(buf_ref.contents, buf_fast.contents, buf_bytes) == 0);
    }
  }
}

TEST_CASE("Wave 2: direct host-to-host depth/color transfer and in-pass MRT isolation",
          "[metal][scaled_edram][wave2_direct]") {
  const uint32_t scales[][2] = {{1, 1}, {2, 2}, {3, 3}};
  for (const auto& sc : scales) {
    const uint32_t sx = sc[0], sy = sc[1];
    ScaledMsl msl;
    if (!msl.Init(sx, sy)) {
      WARN("No Metal device available");
      return;
    }
    id<MTLFunction> vs =
        xe::gpu::conformance::EdramTestFunction(msl.library, @"xe_color_vs");
    id<MTLFunction> fs_d_1to4 = xe::gpu::conformance::EdramTestFunction(
        msl.library, @"direct_transfer_depth_sten_1x_to_ms_fs");
    id<MTLFunction> fs_d_4to1 = xe::gpu::conformance::EdramTestFunction(
        msl.library, @"direct_transfer_depth_sten_ms_to_1x_fs");
    id<MTLFunction> fs_c_1to4 = xe::gpu::conformance::EdramTestFunction(
        msl.library, @"direct_transfer_color_1x_to_ms_fs");
    id<MTLFunction> fs_c_4to1 = xe::gpu::conformance::EdramTestFunction(
        msl.library, @"direct_transfer_color_ms_to_1x_fs");
    id<MTLFunction> fs_inpass_c = xe::gpu::conformance::EdramTestFunction(
        msl.library, @"inpass_materialize_color_1x_fs");
    REQUIRE(vs != nil);
    REQUIRE(fs_d_1to4 != nil);
    REQUIRE(fs_d_4to1 != nil);
    REQUIRE(fs_c_1to4 != nil);
    REQUIRE(fs_c_4to1 != nil);
    REQUIRE(fs_inpass_c != nil);

    // Build 1x -> 4x -> 1x round-trip pipelines for depth+stencil and color.
    auto make_depth_pso = [&](id<MTLFunction> fs, NSUInteger samples,
                              bool with_mrt_colors) {
      MTLRenderPipelineDescriptor* rpd =
          [[MTLRenderPipelineDescriptor alloc] init];
      rpd.vertexFunction = vs;
      rpd.fragmentFunction = fs;
      rpd.rasterSampleCount = samples;
      rpd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
      rpd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
      if (with_mrt_colors) {
        rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        rpd.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
        rpd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
        rpd.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
      }
      NSError* err = nil;
      id<MTLRenderPipelineState> pso =
          [msl.device newRenderPipelineStateWithDescriptor:rpd error:&err];
      REQUIRE(pso != nil);
      return pso;
    };
    auto make_color_pso = [&](id<MTLFunction> fs, NSUInteger samples,
                              bool with_mrt) {
      MTLRenderPipelineDescriptor* rpd =
          [[MTLRenderPipelineDescriptor alloc] init];
      rpd.vertexFunction = vs;
      rpd.fragmentFunction = fs;
      rpd.rasterSampleCount = samples;
      rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
      rpd.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
      if (with_mrt) {
        rpd.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
        rpd.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
        rpd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        rpd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
      }
      NSError* err = nil;
      id<MTLRenderPipelineState> pso =
          [msl.device newRenderPipelineStateWithDescriptor:rpd error:&err];
      REQUIRE(pso != nil);
      return pso;
    };

    id<MTLRenderPipelineState> pso_d_1to4 = make_depth_pso(fs_d_1to4, 4, false);
    id<MTLRenderPipelineState> pso_d_4to1_mrt =
        make_depth_pso(fs_d_4to1, 1, true);
    id<MTLRenderPipelineState> pso_c_1to4 = make_color_pso(fs_c_1to4, 4, false);
    id<MTLRenderPipelineState> pso_c_4to1_mrt =
        make_color_pso(fs_c_4to1, 1, true);

    MTLDepthStencilDescriptor* dsd_w = [[MTLDepthStencilDescriptor alloc] init];
    dsd_w.depthCompareFunction = MTLCompareFunctionAlways;
    dsd_w.depthWriteEnabled = YES;
    MTLStencilDescriptor* sd_w = [[MTLStencilDescriptor alloc] init];
    sd_w.stencilCompareFunction = MTLCompareFunctionAlways;
    sd_w.depthStencilPassOperation = MTLStencilOperationReplace;
    sd_w.writeMask = 0xFF;
    dsd_w.frontFaceStencil = sd_w;
    dsd_w.backFaceStencil = sd_w;
    id<MTLDepthStencilState> ds_write =
        [msl.device newDepthStencilStateWithDescriptor:dsd_w];

    MTLDepthStencilDescriptor* dsd_no =
        [[MTLDepthStencilDescriptor alloc] init];
    dsd_no.depthCompareFunction = MTLCompareFunctionAlways;
    dsd_no.depthWriteEnabled = NO;
    MTLStencilDescriptor* sd_no = [[MTLStencilDescriptor alloc] init];
    sd_no.stencilCompareFunction = MTLCompareFunctionAlways;
    sd_no.writeMask = 0x00;
    dsd_no.frontFaceStencil = sd_no;
    dsd_no.backFaceStencil = sd_no;
    id<MTLDepthStencilState> ds_none =
        [msl.device newDepthStencilStateWithDescriptor:dsd_no];

    // 2x2 tiles: 1x is 160*sx x 32*sy, 4x is 80*sx x 16*sy.
    const uint32_t pitch = 2u;
    const uint32_t w1 = 80u * pitch * sx;
    const uint32_t h1 = 16u * 2u * sy;
    const uint32_t w4 = w1 / 2u;
    const uint32_t h4 = h1 / 2u;

    auto new_tex = [&](MTLPixelFormat fmt, uint32_t w, uint32_t h,
                       NSUInteger samples, MTLTextureUsage usage) {
      MTLTextureDescriptor* d = [[MTLTextureDescriptor alloc] init];
      d.textureType = samples > 1 ? MTLTextureType2DMultisample
                                  : MTLTextureType2D;
      d.pixelFormat = fmt;
      d.width = w;
      d.height = h;
      d.sampleCount = samples;
      d.usage = usage;
      d.storageMode = MTLStorageModePrivate;
      id<MTLTexture> t = [msl.device newTextureWithDescriptor:d];
      REQUIRE(t != nil);
      return t;
    };

    const MTLTextureUsage d_usage = MTLTextureUsageRenderTarget |
                                    MTLTextureUsageShaderRead |
                                    MTLTextureUsagePixelFormatView;
    const MTLTextureUsage c_usage =
        MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> d_src_1x =
        new_tex(MTLPixelFormatDepth32Float_Stencil8, w1, h1, 1, d_usage);
    id<MTLTexture> d_mid_4x =
        new_tex(MTLPixelFormatDepth32Float_Stencil8, w4, h4, 4, d_usage);
    id<MTLTexture> d_dst_1x =
        new_tex(MTLPixelFormatDepth32Float_Stencil8, w1, h1, 1, d_usage);
    id<MTLTexture> c_src_1x =
        new_tex(MTLPixelFormatRGBA8Unorm, w1, h1, 1, c_usage);
    id<MTLTexture> c_mid_4x =
        new_tex(MTLPixelFormatRGBA8Unorm, w4, h4, 4, c_usage);
    id<MTLTexture> c_dst_1x =
        new_tex(MTLPixelFormatRGBA8Unorm, w1, h1, 1, c_usage);
    id<MTLTexture> c_guard_1x =
        new_tex(MTLPixelFormatRGBA8Unorm, w1, h1, 1, c_usage);

    // Seed d_src_1x (depth=0.25, stencil=0x5A) and c_src_1x (0.2, 0.4, 0.6,
    // 0.8), and c_guard_1x with sentinel (1.0, 0.0, 1.0, 1.0).
    id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
    {
      MTLRenderPassDescriptor* rp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      rp.depthAttachment.texture = d_src_1x;
      rp.depthAttachment.loadAction = MTLLoadActionClear;
      rp.depthAttachment.storeAction = MTLStoreActionStore;
      rp.depthAttachment.clearDepth = 0.25;
      rp.stencilAttachment.texture = d_src_1x;
      rp.stencilAttachment.loadAction = MTLLoadActionClear;
      rp.stencilAttachment.storeAction = MTLStoreActionStore;
      rp.stencilAttachment.clearStencil = 0x5A;
      rp.colorAttachments[0].texture = c_src_1x;
      rp.colorAttachments[0].loadAction = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].clearColor =
          MTLClearColorMake(51.0 / 255.0, 102.0 / 255.0, 153.0 / 255.0, 1.0);
      rp.colorAttachments[1].texture = c_guard_1x;
      rp.colorAttachments[1].loadAction = MTLLoadActionClear;
      rp.colorAttachments[1].storeAction = MTLStoreActionStore;
      rp.colorAttachments[1].clearColor = MTLClearColorMake(1.0, 0.0, 1.0, 1.0);
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:rp];
      [enc endEncoding];
    }

    struct DirectParams {
      uint32_t dst_base, dst_pitch, dst_msaa;
      uint32_t src_base, src_pitch, src_msaa;
      uint32_t start_tiles, end_tiles;
      uint32_t format, fmt_log2;
      uint32_t src_fill_axes;
    };
    id<MTLTexture> d_src_sten =
        [d_src_1x newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    id<MTLTexture> d_mid_sten =
        [d_mid_4x newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    REQUIRE(d_src_sten != nil);
    REQUIRE(d_mid_sten != nil);

    // Step 1: Direct 1x -> 4x (depth+stencil and color).
    {
      DirectParams dp{0, pitch, 2, 0, pitch, 0, 0, 4, 1, 0, 0};
      MTLRenderPassDescriptor* rp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      rp.depthAttachment.texture = d_mid_4x;
      rp.depthAttachment.loadAction = MTLLoadActionDontCare;
      rp.depthAttachment.storeAction = MTLStoreActionStore;
      rp.stencilAttachment.texture = d_mid_4x;
      rp.stencilAttachment.loadAction = MTLLoadActionDontCare;
      rp.stencilAttachment.storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:rp];
      [enc setRenderPipelineState:pso_d_1to4];
      [enc setDepthStencilState:ds_write];
      [enc setStencilReferenceValue:0];
      [enc setFragmentTexture:d_src_1x atIndex:0];
      [enc setFragmentTexture:d_src_sten atIndex:1];
      [enc setFragmentBytes:&dp length:sizeof(dp) atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
    }
    {
      DirectParams cp{0, pitch, 2, 0, pitch, 0, 0, 4, 0, 0, 0};
      MTLRenderPassDescriptor* rp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      rp.colorAttachments[0].texture = c_mid_4x;
      rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:rp];
      [enc setRenderPipelineState:pso_c_1to4];
      [enc setFragmentTexture:c_src_1x atIndex:0];
      [enc setFragmentBytes:&cp length:sizeof(cp) atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
    }
    // Step 2: In-pass MRT 4x -> 1x: depth into d_dst_1x, color into c_dst_1x,
    // while c_guard_1x is ALSO bound as color[1] and must stay untouched!
    {
      DirectParams dp{0, pitch, 0, 0, pitch, 2, 0, 4, 1, 0, 0};
      DirectParams cp{0, pitch, 0, 0, pitch, 2, 0, 4, 0, 0, 0};
      MTLRenderPassDescriptor* rp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      rp.depthAttachment.texture = d_dst_1x;
      rp.depthAttachment.loadAction = MTLLoadActionDontCare;
      rp.depthAttachment.storeAction = MTLStoreActionStore;
      rp.stencilAttachment.texture = d_dst_1x;
      rp.stencilAttachment.loadAction = MTLLoadActionDontCare;
      rp.stencilAttachment.storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].texture = c_dst_1x;
      rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[1].texture = c_guard_1x;
      rp.colorAttachments[1].loadAction = MTLLoadActionLoad;
      rp.colorAttachments[1].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:rp];
      // Draw 0: depth+stencil 4x -> 1x (color0 & color1 masked out).
      [enc setRenderPipelineState:pso_d_4to1_mrt];
      [enc setDepthStencilState:ds_write];
      [enc setStencilReferenceValue:0];
      [enc setFragmentTexture:d_mid_4x atIndex:0];
      [enc setFragmentTexture:d_mid_sten atIndex:1];
      [enc setFragmentBytes:&dp length:sizeof(dp) atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      // Draw 1: color0 4x -> 1x (color1 & depth/stencil masked out).
      [enc setRenderPipelineState:pso_c_4to1_mrt];
      [enc setDepthStencilState:ds_none];
      [enc setFragmentTexture:c_mid_4x atIndex:0];
      [enc setFragmentBytes:&cp length:sizeof(cp) atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
    }

    const size_t px_count = size_t(w1) * h1;
    id<MTLBuffer> rb_d =
        [msl.device newBufferWithLength:px_count * sizeof(float)
                                options:MTLResourceStorageModeShared];
    id<MTLBuffer> rb_s =
        [msl.device newBufferWithLength:px_count
                                options:MTLResourceStorageModeShared];
    id<MTLBuffer> rb_c =
        [msl.device newBufferWithLength:px_count * sizeof(uint32_t)
                                options:MTLResourceStorageModeShared];
    id<MTLBuffer> rb_g =
        [msl.device newBufferWithLength:px_count * sizeof(uint32_t)
                                options:MTLResourceStorageModeShared];
    {
      id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
      [blit copyFromTexture:d_dst_1x
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(w1, h1, 1)
                   toBuffer:rb_d
          destinationOffset:0
     destinationBytesPerRow:w1 * sizeof(float)
   destinationBytesPerImage:px_count * sizeof(float)
                    options:MTLBlitOptionDepthFromDepthStencil];
      [blit copyFromTexture:d_dst_1x
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(w1, h1, 1)
                   toBuffer:rb_s
          destinationOffset:0
     destinationBytesPerRow:w1
   destinationBytesPerImage:px_count
                    options:MTLBlitOptionStencilFromDepthStencil];
      [blit copyFromTexture:c_dst_1x
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(w1, h1, 1)
                   toBuffer:rb_c
          destinationOffset:0
     destinationBytesPerRow:w1 * sizeof(uint32_t)
   destinationBytesPerImage:px_count * sizeof(uint32_t)];
      [blit copyFromTexture:c_guard_1x
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(w1, h1, 1)
                   toBuffer:rb_g
          destinationOffset:0
     destinationBytesPerRow:w1 * sizeof(uint32_t)
   destinationBytesPerImage:px_count * sizeof(uint32_t)];
      [blit endEncoding];
    }
    [cb commit];
    [cb waitUntilCompleted];
    REQUIRE(cb.error == nil);

    const auto* d_out = static_cast<const float*>(rb_d.contents);
    const auto* s_out = static_cast<const uint8_t*>(rb_s.contents);
    const auto* c_out = static_cast<const uint32_t*>(rb_c.contents);
    const auto* g_out = static_cast<const uint32_t*>(rb_g.contents);
    uint32_t d_bad = 0, s_bad = 0, c_bad = 0, g_bad = 0;
    const uint32_t expect_c = 0xFF996633u;  // (51, 102, 153, 255)
    const uint32_t expect_g = 0xFFFF00FFu;  // (255, 0, 255, 255)
    for (size_t i = 0; i < px_count; ++i) {
      if (std::abs(d_out[i] - 0.25f) > 1e-6f) ++d_bad;
      if (s_out[i] != 0x5Au) ++s_bad;
      if (c_out[i] != expect_c) ++c_bad;
      if (g_out[i] != expect_g) ++g_bad;
    }
    INFO("scale=" << sx << "x" << sy);
    CHECK(d_bad == 0);
    CHECK(s_bad == 0);
    CHECK(c_bad == 0);
    CHECK(g_bad == 0);
  }
}

TEST_CASE("Scaled snapshot-fit DoF prefilter predicate and GPU kernel",
          "[l1][metal][draw_resolution_scale][snapshot_fit_prefilter]") {
  // Regression guard for Ultra Street Fighter IV (434307FC) 2x/3x DoF blur
  // chain aliasing: small (<= 320x256) scaled color fitted views must engage
  // the scale-matched 9-tap Gaussian prefilter while 1x, depth, and full-res
  // targets stay raw blits.
  CHECK(metal::MetalScaledSnapshotFitWantsPrefilter(false, 320, 180, 2, 2));
  CHECK(metal::MetalScaledSnapshotFitWantsPrefilter(false, 288, 160, 3, 3));
  CHECK(metal::MetalScaledSnapshotFitWantsPrefilter(false, 72, 40, 3, 3));
  CHECK(metal::MetalScaledSnapshotFitWantsPrefilter(false, 160, 90, 3, 3));
  CHECK(metal::MetalScaledSnapshotFitWantsPrefilter(false, 320, 256, 2, 2));
  CHECK_FALSE(
      metal::MetalScaledSnapshotFitWantsPrefilter(false, 320, 180, 3, 3, true));
  CHECK_FALSE(
      metal::MetalScaledSnapshotFitWantsPrefilter(false, 160, 90, 2, 2, true));
  CHECK_FALSE(metal::MetalScaledSnapshotFitWantsPrefilter(true, 320, 180, 3, 3));
  CHECK_FALSE(
      metal::MetalScaledSnapshotFitWantsPrefilter(false, 320, 180, 1, 1));
  CHECK_FALSE(
      metal::MetalScaledSnapshotFitWantsPrefilter(false, 321, 180, 3, 3));
  CHECK_FALSE(
      metal::MetalScaledSnapshotFitWantsPrefilter(false, 1280, 720, 3, 3));
  CHECK(metal::MetalScaledSnapshotFitPrefilterOffset(2, 1) == Approx(1.0f));
  CHECK(metal::MetalScaledSnapshotFitPrefilterOffset(3, 1) == Approx(1.5f));
  CHECK(metal::MetalScaledSnapshotFitPrefilterOffset(3, 2) == Approx(2.25f));

  id<MTLDevice> device = MTLCreateSystemDefaultDevice();
  if (!device) {
    WARN("No Metal device available");
    return;
  }
  NSError* err = nil;
  id<MTLLibrary> lib = [device
      newLibraryWithSource:
          [NSString stringWithUTF8String:metal::kMetalSnapshotFitPrefilterMsl]
                   options:nil
                     error:&err];
  REQUIRE(lib != nil);
  id<MTLFunction> fn = xe::gpu::conformance::EdramTestFunction(
      lib, @"snapshot_fit_prefilter_cs");
  REQUIRE(fn != nil);
  id<MTLComputePipelineState> pso =
      [device newComputePipelineStateWithFunction:fn error:&err];
  REQUIRE(pso != nil);
  id<MTLCommandQueue> queue = [device newCommandQueue];
  REQUIRE(queue != nil);

  for (uint32_t scale : {2u, 3u}) {
    const uint32_t gw = 32, gh = 16;
    const uint32_t hw = gw * scale, hh = gh * scale;
    MTLTextureDescriptor* td = [[MTLTextureDescriptor alloc] init];
    td.textureType = MTLTextureType2DArray;
    td.pixelFormat = MTLPixelFormatRGBA8Unorm;
    td.width = hw;
    td.height = hh;
    td.arrayLength = 1;
    td.mipmapLevelCount = 1;
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

    id<MTLTexture> src = [device newTextureWithDescriptor:td];
    id<MTLTexture> dst = [device newTextureWithDescriptor:td];
    REQUIRE(src != nil);
    REQUIRE(dst != nil);

    // Top half: uniform color (must preserve DC level exactly).
    // Bottom half: sub-guest-texel high-frequency stripes (must attenuate
    // contrast so fixed-tap 2*scale guest blur shaders don't produce blocky
    // bokeh aliasing).
    std::vector<uint8_t> in_bytes(size_t(hw) * hh * 4u, 0u);
    for (uint32_t y = 0; y < hh; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        const size_t idx = (size_t(y) * hw + x) * 4u;
        if (y < hh / 2u) {
          in_bytes[idx + 0] = 64;
          in_bytes[idx + 1] = 128;
          in_bytes[idx + 2] = 192;
          in_bytes[idx + 3] = 255;
        } else {
          // Alternating bright/dark host texels inside each guest texel.
          const uint8_t v = ((x + y) & 1u) ? 240 : 16;
          in_bytes[idx + 0] = v;
          in_bytes[idx + 1] = v;
          in_bytes[idx + 2] = v;
          in_bytes[idx + 3] = 255;
        }
      }
    }
    [src replaceRegion:MTLRegionMake2D(0, 0, hw, hh)
           mipmapLevel:0
                 slice:0
             withBytes:in_bytes.data()
           bytesPerRow:hw * 4u
         bytesPerImage:0];

    const metal::MetalScaledSnapshotFitPrefilterParams params{
        hw,
        hh,
        metal::MetalScaledSnapshotFitPrefilterOffset(scale, 1u),
        metal::MetalScaledSnapshotFitPrefilterOffset(scale, 1u),
    };
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> comp = [cb computeCommandEncoder];
    [comp setComputePipelineState:pso];
    [comp setTexture:src atIndex:0];
    [comp setTexture:dst atIndex:1];
    [comp setBytes:&params length:sizeof(params) atIndex:0];
    const NSUInteger tw = pso.threadExecutionWidth;
    const NSUInteger th =
        std::max<NSUInteger>(1, pso.maxTotalThreadsPerThreadgroup / tw);
    [comp dispatchThreads:MTLSizeMake(hw, hh, 1)
        threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    [comp endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    REQUIRE(cb.status == MTLCommandBufferStatusCompleted);

    std::vector<uint8_t> out_bytes(size_t(hw) * hh * 4u, 0u);
    [dst getBytes:out_bytes.data()
          bytesPerRow:hw * 4u
        bytesPerImage:0
           fromRegion:MTLRegionMake2D(0, 0, hw, hh)
          mipmapLevel:0
                slice:0];

    // Interior uniform region (away from the midline seam) stays exact.
    for (uint32_t y = 0; y < hh / 2u - scale; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        const size_t idx = (size_t(y) * hw + x) * 4u;
        CHECK(std::abs(int(out_bytes[idx + 0]) - 64) <= 1);
        CHECK(std::abs(int(out_bytes[idx + 1]) - 128) <= 1);
        CHECK(std::abs(int(out_bytes[idx + 2]) - 192) <= 1);
        CHECK(out_bytes[idx + 3] == 255);
      }
    }
    // Interior striped region must be strongly smoothed toward the midpoint
    // (128), reducing peak-to-peak swing from 224 to well under 80.
    int min_v = 255, max_v = 0;
    for (uint32_t y = hh / 2u + scale; y < hh - scale; ++y) {
      for (uint32_t x = scale; x < hw - scale; ++x) {
        const int v = out_bytes[(size_t(y) * hw + x) * 4u];
        min_v = std::min(min_v, v);
        max_v = std::max(max_v, v);
      }
    }
    INFO("scale=" << scale << " min_v=" << min_v << " max_v=" << max_v);
    CHECK((max_v - min_v) < 80);
    CHECK(min_v > 80);
    CHECK(max_v < 180);
  }
}

TEST_CASE(
    "Scaled canonical EDRAM pack fills half-pixel-offset origin subpixels",
    "[metal][draw_resolution_scale]") {
  for (uint32_t scale : {1u, 2u, 3u}) {
    ScaledMsl msl;
    if (!msl.Init(scale, scale)) {
      return;
    }
    const uint32_t gw = 80u, gh = 16u;
    const uint32_t hw = gw * scale, hh = gh * scale;
    const uint32_t fill_px = scale >> 1u;
    const uint32_t edram_words = hw * hh;
    const uint32_t kSentinel = 0xFFFF00FFu;  // bright magenta (R=255,G=0,B=255,A=255)

    MTLTextureDescriptor* td = [[MTLTextureDescriptor alloc] init];
    td.textureType = MTLTextureType2D;
    td.pixelFormat = MTLPixelFormatRGBA8Unorm;
    td.width = hw;
    td.height = hh;
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [msl.device newTextureWithDescriptor:td];
    REQUIRE(tex != nil);

    std::vector<uint32_t> pixels(size_t(hw) * hh, 0u);
    for (uint32_t y = 0; y < hh; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        if (x < fill_px || y < fill_px) {
          pixels[size_t(y) * hw + x] = kSentinel;
        } else {
          uint32_t r = (x * 7u + 13u) & 0xFFu;
          uint32_t g = (y * 11u + 29u) & 0xFFu;
          uint32_t b = ((x + y) * 5u + 41u) & 0xFFu;
          pixels[size_t(y) * hw + x] = r | (g << 8) | (b << 16) | (0xFFu << 24);
        }
      }
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, hw, hh)
           mipmapLevel:0
             withBytes:pixels.data()
           bytesPerRow:hw * 4u];

    struct SurfaceParamsHost {
      uint32_t base, pitch, msaa, is_depth, fmt_log2, words;
    } sp{0u, 1u, 0u, 0u, 0u, edram_words};
    uint32_t range[2] = {0u, 1u};
    uint32_t color_format = 0u;  // k_8_8_8_8
    uint32_t row_start = 0u;

    auto run_pack = [&](uint32_t fill_axes) {
      id<MTLBuffer> canonical =
          [msl.device newBufferWithLength:edram_words * 4u
                                  options:MTLResourceStorageModeShared];
      std::memset(canonical.contents, 0, edram_words * 4u);
      id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      id<MTLComputePipelineState> pso = msl.Pipeline("pack_color_range");
      [enc setComputePipelineState:pso];
      [enc setTexture:tex atIndex:0];
      [enc setBuffer:canonical offset:0 atIndex:0];
      [enc setBytes:&sp length:sizeof(sp) atIndex:1];
      [enc setBytes:&color_format length:sizeof(color_format) atIndex:2];
      [enc setBytes:range length:sizeof(range) atIndex:3];
      [enc setBytes:&row_start length:sizeof(row_start) atIndex:7];
      [enc setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
      [enc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      REQUIRE(cb.status == MTLCommandBufferStatusCompleted);
      std::vector<uint32_t> out(edram_words);
      std::memcpy(out.data(), canonical.contents, edram_words * 4u);
      return out;
    };

    const auto packed_nofill = run_pack(0u);
    const auto packed_fill = run_pack(3u);
    for (uint32_t y = 0; y < hh; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        const uint32_t idx =
            ScaledEdramOffsetBytes(x, y, 0u, 1u, 0u, false, 0u, 0u, scale,
                                   scale) >>
            2u;
        const uint32_t expected_nofill = pixels[size_t(y) * hw + x];
        const uint32_t rx = std::max(x, fill_px);
        const uint32_t ry = std::max(y, fill_px);
        const uint32_t expected_fill = pixels[size_t(ry) * hw + rx];
        REQUIRE(packed_nofill[idx] == expected_nofill);
        REQUIRE(packed_fill[idx] == expected_fill);
      }
    }
  }
}

TEST_CASE("Packing compiled for one surface format writes the same words",
          "[l1][metal][draw_resolution_scale]") {
  // The render target cache compiles the EDRAM kernels for each kind of surface
  // (MetalRenderTargetCache::SurfaceShape). The other tests here use them
  // reading everything from the parameters.
  const uint32_t scale = 2;
  ScaledMsl msl;
  if (!msl.Init(scale, scale)) {
    SUCCEED("no device");
    return;
  }
  const uint32_t width = 80 * scale, height = 16 * scale;
  const uint32_t words = width * height;
  std::vector<float> texels(size_t(words) * 4);
  for (size_t i = 0; i < texels.size(); ++i) {
    // In and out of the range of every format.
    texels[i] = float(int(i * 7919 % 4001) - 400) / 97.0f;
  }
  MTLTextureDescriptor* descriptor = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                                   width:width
                                  height:height
                               mipmapped:NO];
  descriptor.usage = MTLTextureUsageShaderRead;
  id<MTLTexture> texture = [msl.device newTextureWithDescriptor:descriptor];
  [texture replaceRegion:MTLRegionMake2D(0, 0, width, height)
             mipmapLevel:0
               withBytes:texels.data()
             bytesPerRow:width * 4 * sizeof(float)];
  const uint32_t surface[] = {0, 1, 0, 0, 0, words};
  const uint32_t range[] = {0, 1};
  const uint32_t row_start = 0;
  for (uint32_t fill_axes : {0u, 3u}) {
    for (xenos::ColorRenderTargetFormat format :
         {xenos::ColorRenderTargetFormat::k_8_8_8_8,
          xenos::ColorRenderTargetFormat::k_8_8_8_8_GAMMA,
          xenos::ColorRenderTargetFormat::k_2_10_10_10,
          xenos::ColorRenderTargetFormat::k_2_10_10_10_FLOAT,
          xenos::ColorRenderTargetFormat::k_16_16,
          xenos::ColorRenderTargetFormat::k_16_16_FLOAT}) {
      CAPTURE(fill_axes, uint32_t(format));
      std::vector<uint32_t> packed[2];
      for (uint32_t shaped = 0; shaped < 2; ++shaped) {
        NSError* error = nil;
        id<MTLFunction> function =
            shaped ? metal::ShapedEdramFunction(
                         msl.library, @"pack_color_range", 1,
                         (uint32_t(format) << 5) | (fill_axes << 9), &error)
                   : conformance::EdramTestFunction(msl.library,
                                                    @"pack_color_range");
        id<MTLComputePipelineState> pipeline =
            [msl.device newComputePipelineStateWithFunction:function
                                                      error:&error];
        REQUIRE(pipeline != nil);
        id<MTLBuffer> edram =
            [msl.device newBufferWithLength:words * 4
                                    options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> command_buffer = [msl.queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder =
            [command_buffer computeCommandEncoder];
        [encoder setComputePipelineState:pipeline];
        [encoder setTexture:texture atIndex:0];
        [encoder setBuffer:edram offset:0 atIndex:0];
        [encoder setBytes:surface length:sizeof(surface) atIndex:1];
        [encoder setBytes:&format length:sizeof(format) atIndex:2];
        [encoder setBytes:range length:sizeof(range) atIndex:3];
        [encoder setBytes:&row_start length:sizeof(row_start) atIndex:7];
        [encoder setBytes:&fill_axes length:sizeof(fill_axes) atIndex:8];
        [encoder dispatchThreads:MTLSizeMake(width, height, 1)
            threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [encoder endEncoding];
        [command_buffer commit];
        [command_buffer waitUntilCompleted];
        REQUIRE(command_buffer.status == MTLCommandBufferStatusCompleted);
        const auto* data = static_cast<const uint32_t*>(edram.contents);
        packed[shaped].assign(data, data + words);
      }
      REQUIRE(packed[0] == packed[1]);
      REQUIRE(packed[0] != std::vector<uint32_t>(words));
    }
  }
}

TEST_CASE(
    "Scaled snapshot resolve fills half-pixel-offset origin subpixels",
    "[metal][draw_resolution_scale]") {
  for (uint32_t scale : {1u, 2u, 3u}) {
    ScaledMsl msl;
    if (!msl.Init(scale, scale)) {
      return;
    }
    const uint32_t gw = 16u, gh = 8u;
    const uint32_t hw = gw * scale, hh = gh * scale;
    const uint32_t fill_px = scale >> 1u;
    const uint32_t edram_words = 80u * scale * 16u * scale;
    const uint32_t kSentinel = 0xFFFF00FFu;
    const uint32_t source_y_guest = 8u;  // Test non-zero vertical strip offset.

    std::vector<uint32_t> edram(edram_words, 0u);
    auto pixel_color = [&](uint32_t x, uint32_t y) -> uint32_t {
      uint32_t r = (x * 9u + 17u) & 0xFFu;
      uint32_t g = (y * 13u + 23u) & 0xFFu;
      uint32_t b = ((x + y) * 3u + 51u) & 0xFFu;
      return r | (g << 8) | (b << 16) | (0xFFu << 24);
    };
    for (uint32_t y = 0; y < hh; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        const uint32_t hy = source_y_guest * scale + y;
        const uint32_t idx =
            ScaledEdramOffsetBytes(x, hy, 0u, 1u, 0u, false, 0u, 0u, scale,
                                   scale) >>
            2u;
        edram[idx] = (x < fill_px || y < fill_px) ? kSentinel
                                                  : pixel_color(x, y);
      }
    }
    id<MTLBuffer> canonical =
        [msl.device newBufferWithBytes:edram.data()
                                length:edram.size() * 4u
                               options:MTLResourceStorageModeShared];

    auto run_resolve = [&](uint32_t fill_hpo) {
      MTLTextureDescriptor* sd = [[MTLTextureDescriptor alloc] init];
      sd.textureType = MTLTextureType2DArray;
      sd.pixelFormat = MTLPixelFormatRGBA8Unorm;
      sd.width = hw;
      sd.height = hh;
      sd.arrayLength = 1;
      sd.storageMode = MTLStorageModeShared;
      sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
      id<MTLTexture> snap = [msl.device newTextureWithDescriptor:sd];
      REQUIRE(snap != nil);

      uint32_t params[30] = {};
      params[1] = 1u;  // pitch
      params[5] = edram_words;
      params[7] = source_y_guest;  // source_y
      float bias = 1.0f;
      std::memcpy(&params[13], &bias, 4);
      params[14] = gw;
      params[15] = gh;
      params[29] = fill_hpo;
      uint32_t origin[2] = {0u, 0u};

      id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      [enc setComputePipelineState:msl.Pipeline("resolve_canonical_color_cs")];
      [enc setBuffer:canonical offset:0 atIndex:0];
      [enc setBytes:params length:sizeof(params) atIndex:1];
      [enc setBytes:origin length:sizeof(origin) atIndex:2];
      [enc setTexture:snap atIndex:0];
      [enc dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [enc endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      REQUIRE(cb.status == MTLCommandBufferStatusCompleted);

      std::vector<uint32_t> out(size_t(hw) * hh, 0u);
      [snap getBytes:out.data()
            bytesPerRow:hw * 4u
          bytesPerImage:0
             fromRegion:MTLRegionMake2D(0, 0, hw, hh)
            mipmapLevel:0
                  slice:0];
      return out;
    };

    const auto out_nofill = run_resolve(0u);
    const auto out_fill = run_resolve(3u);
    for (uint32_t y = 0; y < hh; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        const uint32_t expected_nofill =
            (x < fill_px || y < fill_px) ? kSentinel : pixel_color(x, y);
        const uint32_t rx = std::max(x, fill_px);
        const uint32_t ry = std::max(y, fill_px);
        const uint32_t expected_fill = pixel_color(rx, ry);
        REQUIRE(out_nofill[size_t(y) * hw + x] == expected_nofill);
        REQUIRE(out_fill[size_t(y) * hw + x] == expected_fill);
      }
    }
  }
}

TEST_CASE(
    "Direct host-to-host transfer fills half-pixel-offset origin subpixels",
    "[metal][draw_resolution_scale][wave2_direct]") {
  for (uint32_t scale : {1u, 2u, 3u}) {
    ScaledMsl msl;
    if (!msl.Init(scale, scale)) {
      return;
    }
    id<MTLFunction> vs =
        xe::gpu::conformance::EdramTestFunction(msl.library, @"xe_color_vs");
    id<MTLFunction> fs = xe::gpu::conformance::EdramTestFunction(
        msl.library, @"direct_transfer_color_1x_to_1x_fs");
    REQUIRE(vs != nil);
    REQUIRE(fs != nil);

    MTLRenderPipelineDescriptor* rpd =
        [[MTLRenderPipelineDescriptor alloc] init];
    rpd.vertexFunction = vs;
    rpd.fragmentFunction = fs;
    rpd.rasterSampleCount = 1;
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    rpd.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
    NSError* err = nil;
    id<MTLRenderPipelineState> pso =
        [msl.device newRenderPipelineStateWithDescriptor:rpd error:&err];
    REQUIRE(pso != nil);

    const uint32_t pitch = 1u;
    const uint32_t hw = 80u * scale;
    const uint32_t hh = 16u * scale;
    const uint32_t fill_px = scale >> 1u;
    const uint32_t kSentinel = 0xFFFF00FFu;

    std::vector<uint32_t> src_pixels(size_t(hw) * hh, 0u);
    auto pixel_color = [&](uint32_t x, uint32_t y) -> uint32_t {
      uint32_t r = (x * 7u + 19u) & 0xFFu;
      uint32_t g = (y * 11u + 29u) & 0xFFu;
      uint32_t b = ((x + y) * 5u + 41u) & 0xFFu;
      return r | (g << 8) | (b << 16) | (0xFFu << 24);
    };
    for (uint32_t y = 0; y < hh; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        src_pixels[size_t(y) * hw + x] =
            (x < fill_px || y < fill_px) ? kSentinel : pixel_color(x, y);
      }
    }

    MTLTextureDescriptor* td = [[MTLTextureDescriptor alloc] init];
    td.textureType = MTLTextureType2D;
    td.pixelFormat = MTLPixelFormatRGBA8Unorm;
    td.width = hw;
    td.height = hh;
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> src_tex = [msl.device newTextureWithDescriptor:td];
    REQUIRE(src_tex != nil);
    [src_tex replaceRegion:MTLRegionMake2D(0, 0, hw, hh)
               mipmapLevel:0
                 withBytes:src_pixels.data()
               bytesPerRow:hw * 4u];

    struct DirectParams {
      uint32_t dst_base, dst_pitch, dst_msaa;
      uint32_t src_base, src_pitch, src_msaa;
      uint32_t start_tiles, end_tiles;
      uint32_t format, fmt_log2;
      uint32_t src_fill_axes;
    };

    auto run_transfer = [&](uint32_t src_fill_axes) {
      id<MTLTexture> dst_tex = [msl.device newTextureWithDescriptor:td];
      REQUIRE(dst_tex != nil);
      DirectParams dp{0, pitch, 0, 0, pitch, 0, 0, 1, 0, 0, src_fill_axes};
      id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
      MTLRenderPassDescriptor* rp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      rp.colorAttachments[0].texture = dst_tex;
      rp.colorAttachments[0].loadAction = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:rp];
      [enc setRenderPipelineState:pso];
      [enc setFragmentTexture:src_tex atIndex:0];
      [enc setFragmentBytes:&dp length:sizeof(dp) atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      REQUIRE(cb.status == MTLCommandBufferStatusCompleted);

      std::vector<uint32_t> out(size_t(hw) * hh, 0u);
      [dst_tex getBytes:out.data()
            bytesPerRow:hw * 4u
             fromRegion:MTLRegionMake2D(0, 0, hw, hh)
            mipmapLevel:0];
      return out;
    };

    const auto out_nofill = run_transfer(0u);
    const auto out_fill = run_transfer(3u);
    for (uint32_t y = 0; y < hh; ++y) {
      for (uint32_t x = 0; x < hw; ++x) {
        const uint32_t expected_nofill = src_pixels[size_t(y) * hw + x];
        const uint32_t rx = std::max(x, fill_px);
        const uint32_t ry = std::max(y, fill_px);
        const uint32_t expected_fill = src_pixels[size_t(ry) * hw + rx];
        REQUIRE(out_nofill[size_t(y) * hw + x] == expected_nofill);
        REQUIRE(out_fill[size_t(y) * hw + x] == expected_fill);
      }
    }
  }
}

TEST_CASE(
    "Half-tile HPO fill (bit 2) and raw RGBA8 depth snapshot at 2x and 3x",
    "[metal][draw_resolution_scale][raw_depth_snapshot]") {
  for (uint32_t scale : {2u, 3u}) {
    ScaledMsl msl;
    if (!msl.Init(scale, scale)) {
      return;
    }

    // 1) Verify xe_pack_fill_pixel bit 2 fills [40*S*k, +S>>1) at every
    //    half-tile X boundary via direct_transfer_color_1x_to_1x_fs.
    {
      id<MTLFunction> vs =
          xe::gpu::conformance::EdramTestFunction(msl.library, @"xe_color_vs");
      id<MTLFunction> fs = xe::gpu::conformance::EdramTestFunction(
          msl.library, @"direct_transfer_color_1x_to_1x_fs");
      REQUIRE(vs != nil);
      REQUIRE(fs != nil);
      MTLRenderPipelineDescriptor* rpd =
          [[MTLRenderPipelineDescriptor alloc] init];
      rpd.vertexFunction = vs;
      rpd.fragmentFunction = fs;
      rpd.rasterSampleCount = 1;
      rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
      rpd.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
      NSError* err = nil;
      id<MTLRenderPipelineState> pso =
          [msl.device newRenderPipelineStateWithDescriptor:rpd error:&err];
      REQUIRE(pso != nil);

      const uint32_t hw = 80u * scale;
      const uint32_t hh = 16u * scale;
      const uint32_t half_tile = 40u * scale;
      const uint32_t fill_px = scale >> 1u;
      const uint32_t kOverhang = 0xFF00FF00u;

      std::vector<uint32_t> src_pixels(size_t(hw) * hh, 0u);
      auto valid_px = [&](uint32_t x, uint32_t y) -> uint32_t {
        return ((x * 3u + 17u) & 0xFFu) | (((y * 9u + 31u) & 0xFFu) << 8) |
               (((x + y * 2u) & 0xFFu) << 16) | (0xFFu << 24);
      };
      for (uint32_t y = 0; y < hh; ++y) {
        for (uint32_t x = 0; x < hw; ++x) {
          const bool overhang = (x % half_tile) < fill_px || y < fill_px;
          src_pixels[size_t(y) * hw + x] =
              overhang ? kOverhang : valid_px(x, y);
        }
      }
      MTLTextureDescriptor* td = [[MTLTextureDescriptor alloc] init];
      td.textureType = MTLTextureType2D;
      td.pixelFormat = MTLPixelFormatRGBA8Unorm;
      td.width = hw;
      td.height = hh;
      td.storageMode = MTLStorageModeShared;
      td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
      id<MTLTexture> src_tex = [msl.device newTextureWithDescriptor:td];
      id<MTLTexture> dst_tex = [msl.device newTextureWithDescriptor:td];
      REQUIRE(src_tex != nil);
      REQUIRE(dst_tex != nil);
      [src_tex replaceRegion:MTLRegionMake2D(0, 0, hw, hh)
                 mipmapLevel:0
                   withBytes:src_pixels.data()
                 bytesPerRow:hw * 4u];

      struct DirectParams {
        uint32_t dst_base, dst_pitch, dst_msaa;
        uint32_t src_base, src_pitch, src_msaa;
        uint32_t start_tiles, end_tiles;
        uint32_t format, fmt_log2;
        uint32_t src_fill_axes;
      } dp{0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 7u};

      id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
      MTLRenderPassDescriptor* rp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      rp.colorAttachments[0].texture = dst_tex;
      rp.colorAttachments[0].loadAction = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
      id<MTLRenderCommandEncoder> enc =
          [cb renderCommandEncoderWithDescriptor:rp];
      [enc setRenderPipelineState:pso];
      [enc setFragmentTexture:src_tex atIndex:0];
      [enc setFragmentBytes:&dp length:sizeof(dp) atIndex:0];
      [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
      [enc endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      REQUIRE(cb.status == MTLCommandBufferStatusCompleted);

      std::vector<uint32_t> out(size_t(hw) * hh, 0u);
      [dst_tex getBytes:out.data()
            bytesPerRow:hw * 4u
             fromRegion:MTLRegionMake2D(0, 0, hw, hh)
            mipmapLevel:0];
      for (uint32_t y = 0; y < hh; ++y) {
        const uint32_t ry = std::max(y, fill_px);
        for (uint32_t x = 0; x < hw; ++x) {
          uint32_t rx = std::max(x, fill_px);
          if ((rx % half_tile) < fill_px) {
            rx += fill_px - (rx % half_tile);
          }
          REQUIRE(out[size_t(y) * hw + x] == valid_px(rx, ry));
        }
      }
    }

    // 2) Verify resolve_canonical_depth_raw_rgba8_cs preserves packed D24S8
    //    (depth + stencil) per host subpixel in RGBA8Unorm.
    {
      id<MTLFunction> fn = xe::gpu::conformance::EdramTestFunction(
          msl.library, @"resolve_canonical_depth_raw_rgba8_cs");
      REQUIRE(fn != nil);
      NSError* err = nil;
      id<MTLComputePipelineState> cps =
          [msl.device newComputePipelineStateWithFunction:fn error:&err];
      REQUIRE(cps != nil);

      const uint32_t gw = 80u, gh = 16u;
      const uint32_t hw = gw * scale, hh = gh * scale;
      const uint32_t words = hw * hh;
      std::vector<uint32_t> canonical(words, 0u);
      auto expected_word = [&](uint32_t hx, uint32_t hy) -> uint32_t {
        uint32_t d24 = ((hx * 4093u + hy * 131u) ^ 0x5A3C19u) & 0xFFFFFFu;
        uint32_t sten = (hx * 7u + hy * 13u) & 0xFFu;
        return (d24 << 8u) | sten;
      };
      for (uint32_t hy = 0; hy < hh; ++hy) {
        for (uint32_t hx = 0; hx < hw; ++hx) {
          uint32_t off = ScaledEdramOffsetBytes(hx, hy, 0u, 1u, 0u, true, 0u,
                                                0u, scale, scale) >>
                         2u;
          canonical[off] = expected_word(hx, hy);
        }
      }
      id<MTLBuffer> cbuf =
          [msl.device newBufferWithBytes:canonical.data()
                                  length:words * sizeof(uint32_t)
                                 options:MTLResourceStorageModeShared];
      MTLTextureDescriptor* sd = [[MTLTextureDescriptor alloc] init];
      sd.textureType = MTLTextureType2DArray;
      sd.pixelFormat = MTLPixelFormatRGBA8Unorm;
      sd.width = hw;
      sd.height = hh;
      sd.arrayLength = 1;
      sd.storageMode = MTLStorageModeShared;
      sd.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
      id<MTLTexture> snap = [msl.device newTextureWithDescriptor:sd];
      REQUIRE(snap != nil);

      struct ResolveParams {
        EdramSurfaceParams surface;
        uint32_t source_x, source_y, dest_y, sample_select;
        uint32_t color_format, dest_swap, dest_red_only;
        float exp_bias_scale;
        uint32_t width, height;
        uint32_t dest_format, dest_bpp_log2, dest_endian, raw_copy;
        uint32_t scatter_enable;
        uint32_t dest_base, dest_pitch_aligned;
        uint32_t dest_offset_x, dest_offset_y, dest_extent_bytes;
        uint32_t dest_number, dest_int_bits, depth_pass_direction;
        uint32_t fill_half_pixel_offset;
        uint32_t scatter_unused[7];
      } rp{{0u, 1u, 0u, 1u, 0u, words},
           0u, 0u, 0u, 0u, 0u, 0u, 0u, 1.0f, gw, gh,
           0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u, {}};
      const uint32_t origin[2] = {0u, 0u};

      id<MTLCommandBuffer> cb = [msl.queue commandBuffer];
      id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
      [ce setComputePipelineState:cps];
      [ce setBuffer:cbuf offset:0 atIndex:0];
      [ce setBytes:&rp length:sizeof(rp) atIndex:1];
      [ce setBytes:origin length:sizeof(origin) atIndex:2];
      [ce setTexture:snap atIndex:0];
      [ce dispatchThreads:MTLSizeMake(hw, hh, 1)
          threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
      [ce endEncoding];
      [cb commit];
      [cb waitUntilCompleted];
      REQUIRE(cb.status == MTLCommandBufferStatusCompleted);

      std::vector<uint32_t> out(size_t(hw) * hh, 0u);
      [snap getBytes:out.data()
          bytesPerRow:hw * 4u
        bytesPerImage:hw * hh * 4u
           fromRegion:MTLRegionMake2D(0, 0, hw, hh)
          mipmapLevel:0
                slice:0];
      for (uint32_t hy = 0; hy < hh; ++hy) {
        for (uint32_t hx = 0; hx < hw; ++hx) {
          REQUIRE(out[size_t(hy) * hw + hx] == expected_word(hx, hy));
        }
      }
    }
  }
}

}  // namespace test
}  // namespace gpu
}  // namespace xe
