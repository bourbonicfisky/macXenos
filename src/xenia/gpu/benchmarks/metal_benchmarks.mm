/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <string_view>
#include <vector>

#include "version.h"
#include "xenia/gpu/benchmarks/metal_fused_present.h"
#include "xenia/gpu/conformance/metal_edram_test_functions.h"
#include "xenia/gpu/metal/metal_binding_layout.h"
#include "xenia/gpu/metal/metal_edram_msl.h"
#include "xenia/gpu/metal/metal_vrs_msl.h"

namespace xe::gpu::metal {
namespace {

using Texture = id<MTLTexture>;
using Command = id<MTLCommandBuffer>;
using Library = id<MTLLibrary>;
using Compute = id<MTLComputePipelineState>;
using Render = id<MTLRenderPipelineState>;
using Clock = std::chrono::steady_clock;

constexpr char kUsage[] = "xenia-gpu-metal-benchmarks [--scale=1,2,3] [--iterations=60] "
                          "[--warmup=10] [--output=results.json]\n";

[[noreturn]] void Fail(const char* message, NSError* error = nil) {
  fprintf(stderr, "%s%s%s\n", message, error ? " " : "",
          error ? error.localizedDescription.UTF8String : "");
  exit(EXIT_FAILURE);
}

int Number(std::string_view value, int min, int max) {
  int n = 0;
  auto end = value.data() + value.size();
  auto result = std::from_chars(value.data(), end, n);
  if (result.ec != std::errc{} || result.ptr != end || n < min || n > max) {
    Fail(kUsage);
  }
  return n;
}

struct Options {
  std::vector<int> scales{1, 2, 3};
  int iterations = 60;
  int warmup = 10;
  const char* output = nullptr;
};

Options Parse(int argc, char** argv) {
  Options options;
  for (int i = 1; i < argc; ++i) {
    std::string_view arg = argv[i];
    if (arg == "--help") {
      printf("%s", kUsage);
      exit(EXIT_SUCCESS);
    } else if (arg.starts_with("--iterations=")) {
      options.iterations = Number(arg.substr(13), 1, 100000);
    } else if (arg.starts_with("--warmup=")) {
      options.warmup = Number(arg.substr(9), 0, 10000);
    } else if (arg.starts_with("--output=") && arg.size() > 9) {
      options.output = argv[i] + 9;
    } else if (arg.starts_with("--scale=")) {
      arg.remove_prefix(8);
      auto& scales = options.scales;
      scales.clear();
      for (;;) {
        size_t comma = arg.find(',');
        int scale = Number(arg.substr(0, comma), 1, 3);
        if (std::find(scales.begin(), scales.end(), scale) != scales.end()) {
          Fail(kUsage);
        }
        scales.push_back(scale);
        if (comma == arg.npos) {
          break;
        }
        arg.remove_prefix(comma + 1);
      }
    } else {
      Fail(kUsage);
    }
  }
  return options;
}

void Submit(Command cb) {
  [cb commit];
  [cb waitUntilCompleted];
  if (!cb || cb.status != MTLCommandBufferStatusCompleted) {
    Fail("Command buffer failed", cb.error);
  }
}

Library Compile(id<MTLDevice> device, NSString* source, MTLCompileOptions* options = nil) {
  NSError* error = nil;
  Library lib = [device newLibraryWithSource:source options:options error:&error];
  if (!lib) {
    Fail("Metal compilation failed", error);
  }
  return lib;
}

Render Pipeline(id<MTLDevice> device, Library lib, NSString* vs, NSString* fs) {
  auto d = [MTLRenderPipelineDescriptor new];
  d.vertexFunction = xe::gpu::conformance::EdramTestFunction(lib, vs);
  d.fragmentFunction = xe::gpu::conformance::EdramTestFunction(lib, fs);
  d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
  NSError* error = nil;
  Render p = [device newRenderPipelineStateWithDescriptor:d error:&error];
  if (!p) {
    Fail(fs.UTF8String, error);
  }
  return p;
}

Compute Kernel(id<MTLDevice> device, Library lib, NSString* name) {
  NSError* error = nil;
  Compute p = [device newComputePipelineStateWithFunction:
                          xe::gpu::conformance::EdramTestFunction(lib, name)
                                                    error:&error];
  if (!p) {
    Fail(name.UTF8String, error);
  }
  return p;
}

void Copy(Command cb, Texture src, Texture dst) {
  auto blit = [cb blitCommandEncoder];
  [blit copyFromTexture:src
            sourceSlice:0
            sourceLevel:0
           sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(src.width, src.height, 1)
              toTexture:dst
       destinationSlice:0
       destinationLevel:0
      destinationOrigin:MTLOriginMake(0, 0, 0)];
  [blit endEncoding];
}

constexpr MTLTextureUsage kTarget = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
constexpr MTLTextureUsage kWritable = kTarget | MTLTextureUsageShaderWrite;

struct Suite {
  id<MTLDevice> device;
  id<MTLCommandQueue> queue;
  const Options& options;
  NSMutableArray* results;
  uint32_t scale;
  uint32_t width = 1280 * scale, height = 720 * scale;
  uint32_t bytes = width * height * 4;
  Texture input = nil;

  Texture Make(MTLTextureUsage usage = kTarget, bool array = false, uint32_t samples = 1) const {
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                width:width
                                                               height:height
                                                            mipmapped:NO];
    if (array) {
      d.textureType = MTLTextureType2DArray;
    }
    if (samples > 1) {
      d.textureType = MTLTextureType2DMultisample;
    }
    d.sampleCount = samples;
    d.usage = usage;
    d.storageMode = MTLStorageModePrivate;
    Texture t = [device newTextureWithDescriptor:d];
    if (!t) {
      Fail("Texture allocation failed");
    }
    return t;
  }

  id<MTLBuffer> Buffer(size_t size) const {
    auto b = [device newBufferWithLength:size options:MTLResourceStorageModeShared];
    if (!b) {
      Fail("Buffer allocation failed");
    }
    return b;
  }

  void Seed() {
    auto staging = Buffer(bytes);
    std::mt19937 random(42);
    auto data = static_cast<uint32_t*>(staging.contents);
    std::generate_n(data, bytes / 4, [&] { return random(); });
    input = Make();
    auto cb = [queue commandBuffer];
    auto enc = [cb blitCommandEncoder];
    [enc copyFromBuffer:staging
               sourceOffset:0
          sourceBytesPerRow:width * 4
        sourceBytesPerImage:bytes
                 sourceSize:MTLSizeMake(width, height, 1)
                  toTexture:input
           destinationSlice:0
           destinationLevel:0
          destinationOrigin:MTLOriginMake(0, 0, 0)];
    [enc endEncoding];
    Submit(cb);
  }

  // Read back outside the timed samples. Compare every byte, including alpha.
  void Verify(NSString* name, Texture a, Texture b) const {
    auto data = Buffer(2 * bytes);
    auto cb = [queue commandBuffer];
    auto enc = [cb blitCommandEncoder];
    for (int i = 0; i < 2; ++i) {
      [enc copyFromTexture:(i ? b : a)
                       sourceSlice:0
                       sourceLevel:0
                      sourceOrigin:MTLOriginMake(0, 0, 0)
                        sourceSize:MTLSizeMake(width, height, 1)
                          toBuffer:data
                 destinationOffset:i * bytes
            destinationBytesPerRow:width * 4
          destinationBytesPerImage:bytes];
    }
    [enc endEncoding];
    Submit(cb);
    auto p = static_cast<const uint8_t*>(data.contents);
    auto diff = std::mismatch(p, p + bytes, p + bytes);
    if (diff.first != p + bytes) {
      fprintf(stderr, "%s at %ux differs at byte %td (%u vs %u)\n", name.UTF8String, scale,
              diff.first - p, *diff.first, *diff.second);
      exit(EXIT_FAILURE);
    }
  }

  void Skip(NSString* name, NSString* reason) {
    printf("%ux %s skipped (%s)\n", scale, name.UTF8String, reason.UTF8String);
    [results addObject:@{@"scale" : @(scale), @"case" : name, @"skipped" : reason}];
  }

  // Alternate order within pairs. Each arm has independent warmup and samples.
  template <typename Measure>
  void Pair(NSString* name, NSString* a, NSString* b, NSString* clock, Measure measure) {
    std::vector<double> samples[2];
    for (int i = -options.warmup; i < options.iterations; ++i) {
      for (int j = 0; j < 2; ++j) {
        @autoreleasepool {
          int arm = (i & 1) ^ j;
          double ms = measure(bool(arm));
          if (!std::isfinite(ms) || ms <= 0) {
            fprintf(stderr, "%s %ux %s\n", name.UTF8String, scale, clock.UTF8String);
            Fail("Invalid timing sample");
          }
          if (i >= 0) {
            samples[arm].push_back(ms);
          }
        }
      }
    }
    for (int arm = 0; arm < 2; ++arm) {
      auto& v = samples[arm];
      std::sort(v.begin(), v.end());
      double median = (v[(v.size() - 1) / 2] + v[v.size() / 2]) * 0.5;
      double p95 = v[(v.size() * 95 + 99) / 100 - 1];
      NSString* variant = arm ? b : a;
      printf("%ux %-4s %-18s %-24s median %.6f ms  p95 %.6f ms\n", scale, clock.UTF8String,
             name.UTF8String, variant.UTF8String, median, p95);
      [results addObject:@{
        @"case" : name,
        @"variant" : variant,
        @"clock" : clock,
        @"scale" : @(scale),
        @"width" : @(width),
        @"height" : @(height),
        @"median_ms" : @(median),
        @"p95_ms" : @(p95),
        @"verified" : @YES
      }];
    }
  }

  template <typename Encode>
  void Gpu(NSString* name, NSString* a, NSString* b, Texture first, Texture second, Encode encode) {
    Pair(name, a, b, @"GPU", [&](bool arm) {
      auto cb = [queue commandBuffer];
      encode(cb, arm);
      Submit(cb);
      return (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
    });
    Verify(name, first, second);
  }

  void Present();
  void Edram();
  void Msaa();
  void Vrs();
  void Allocation();
  void Bindings();
};

auto BeginPass(Command cb, Texture out, Render pipeline) {
  auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
  auto color = pass.colorAttachments[0];
  color.texture = out;
  color.loadAction = MTLLoadActionDontCare;
  color.storeAction = MTLStoreActionStore;
  auto enc = [cb renderCommandEncoderWithDescriptor:pass];
  [enc setRenderPipelineState:pipeline];
  return enc;
}

void Draw(id<MTLRenderCommandEncoder> enc) {
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  [enc endEncoding];
}

void Suite::Present() {
  auto lib = Compile(device, FusedPresentSource());
  auto swizzle = Pipeline(device, lib, @"xe_swz_vs", @"xe_swz_fs_array");
  auto gamma = Pipeline(device, lib, @"xe_gamma_vs", @"xe_gamma_fs");
  auto fused = Pipeline(device, lib, @"xe_gamma_vs", @"xe_fused_present");
  auto src = Make(kTarget, true), temp = Make(kTarget, true), pre = Make(MTLTextureUsageShaderRead);
  auto a = Make(), b = Make();
  auto cb = [queue commandBuffer];
  Copy(cb, input, src);
  Submit(cb);
  auto ramp = Buffer(256 * sizeof(uint32_t));
  std::mt19937 random(17);
  std::generate_n(static_cast<uint32_t*>(ramp.contents), 256,
                  [&] { return random() & 0x3FFFFFFFu; });
  const uint32_t mask = 0xA0A;
  Gpu(@"present", @"swizzle_blit_gamma", @"fused", a, b, [&](Command cmd, bool combine) {
    if (!combine) {
      auto enc = BeginPass(cmd, temp, swizzle);
      [enc setFragmentTexture:src atIndex:0];
      [enc setFragmentBytes:&mask length:sizeof(mask) atIndex:0];
      Draw(enc);
      Copy(cmd, temp, pre);
    }
    auto enc = BeginPass(cmd, combine ? b : a, combine ? fused : gamma);
    [enc setFragmentTexture:(combine ? src : pre) atIndex:0];
    [enc setFragmentBuffer:ramp offset:0 atIndex:0];
    if (combine) {
      [enc setFragmentBytes:&mask length:sizeof(mask) atIndex:1];
    }
    Draw(enc);
  });
}

void Dispatch(id<MTLComputeCommandEncoder> enc, Compute pipeline, uint32_t width, uint32_t height) {
  [enc setComputePipelineState:pipeline];
  auto tw = pipeline.threadExecutionWidth;
  [enc dispatchThreads:MTLSizeMake(width, height, 1)
      threadsPerThreadgroup:MTLSizeMake(tw, pipeline.maxTotalThreadsPerThreadgroup / tw, 1)];
  [enc endEncoding];
}

void Suite::Edram() {
  auto opts = [MTLCompileOptions new];
  opts.preprocessorMacros = @{
    @"XE_EDRAM_TILE_WIDTH_SAMPLES" : [NSString stringWithFormat:@"%uu", 80 * scale],
    @"XE_EDRAM_TILE_HEIGHT_SAMPLES" : [NSString stringWithFormat:@"%uu", 16 * scale]
  };
  auto lib = Compile(device, [NSString stringWithUTF8String:kEdramMsl], opts);
  auto pack = Kernel(device, lib, @"pack_8888");
  auto materialize = Kernel(device, lib, @"materialize_8888");
  auto canonical = Kernel(device, lib, @"resolve_canonical_color_cs");
  auto direct = Kernel(device, lib, @"resolve_direct_color_cs_1x");
  auto fragment = Pipeline(device, lib, @"xe_color_vs", @"resolve_direct_color_fs_1x");
  // Mirrors CanonicalResolveParams in metal_edram_msl.cc. One 1280x720
  // RGBA8 surface fills exactly 16 x 45 scaled EDRAM tiles.
  struct Params {
    uint32_t surface[6];
    uint32_t source_x, source_y, dest_y, sample, color_format, swap, red;
    float bias;
    uint32_t width, height;
    uint32_t unused[14];
  } p{};
  static_assert(sizeof(p) == 30 * sizeof(uint32_t));
  p.surface[1] = 16;
  p.surface[5] = bytes / 4;
  p.bias = 1;
  p.width = width / scale;
  p.height = height / scale;
  auto storage = [device newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
  if (!storage) {
    Fail("EDRAM allocation failed");
  }
  auto transfer = [&](Command cb, Compute pipeline, Texture texture) {
    auto enc = [cb computeCommandEncoder];
    [enc setBuffer:storage offset:0 atIndex:0];
    [enc setBytes:p.surface length:sizeof(p.surface) atIndex:1];
    [enc setTexture:texture atIndex:0];
    Dispatch(enc, pipeline, width, height);
  };
  @autoreleasepool {
    auto a = Make(kWritable), b = Make(kWritable);
    Gpu(@"edram", @"pack_materialize", @"blit", a, b, [&](Command cb, bool blit) {
      if (blit) {
        Copy(cb, input, b);
      } else {
        transfer(cb, pack, input);
        transfer(cb, materialize, a);
      }
    });
    Verify(@"edram", input, a);
  }

  auto a = Make(kWritable, true), b = Make(kWritable, true);
  const uint32_t origin[2] = {};
  const uint32_t format = 0;
  auto resolve = [&](Command cb, bool from_rt) {
    auto enc = [cb computeCommandEncoder];
    if (from_rt) {
      [enc setTexture:input atIndex:1];
      [enc setBytes:&format length:sizeof(format) atIndex:3];
    } else {
      [enc setBuffer:storage offset:0 atIndex:0];
    }
    [enc setTexture:(from_rt ? b : a) atIndex:0];
    [enc setBytes:&p length:sizeof(p) atIndex:1];
    [enc setBytes:origin length:sizeof(origin) atIndex:2];
    Dispatch(enc, from_rt ? direct : canonical, width, height);
  };
  Gpu(@"resolve", @"pack_canonical", @"direct", a, b, [&](Command cb, bool from_rt) {
    if (!from_rt) {
      transfer(cb, pack, input);
    }
    resolve(cb, from_rt);
  });
  Verify(@"resolve", input, b);
  auto snapshot = Make(kTarget, true);
  // Compare the renderer's two usage policies. Metal chooses whether to
  // compress the actual allocation, which this test cannot observe.
  Gpu(@"snapshot", @"writable_compute", @"compressible_fragment", b, snapshot,
      [&](Command cb, bool use_fragment) {
        if (!use_fragment) {
          resolve(cb, true);
          return;
        }
        auto enc = BeginPass(cb, snapshot, fragment);
        [enc setFragmentTexture:input atIndex:1];
        [enc setFragmentBytes:&p length:sizeof(p) atIndex:1];
        [enc setFragmentBytes:&format length:sizeof(format) atIndex:3];
        Draw(enc);
      });
}

void Suite::Msaa() {
  if (![device supportsTextureSampleCount:4]) {
    Skip(@"msaa", @"4x MSAA unsupported");
    return;
  }
  auto ms = Make(MTLTextureUsageRenderTarget, false, 4);
  auto a = Make(), b = Make();
  Gpu(@"msaa", @"clear_store_resolve_4x", @"clear_store_1x", a, b, [&](Command cb, bool single) {
    auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
    auto color = pass.colorAttachments[0];
    color.texture = single ? b : ms;
    color.loadAction = MTLLoadActionClear;
    color.clearColor = MTLClearColorMake(1, 0, 1, 1);
    color.storeAction = single ? MTLStoreActionStore : MTLStoreActionStoreAndMultisampleResolve;
    if (!single) {
      color.resolveTexture = a;
    }
    auto enc = [cb renderCommandEncoderWithDescriptor:pass];
    [enc endEncoding];
  });
}

void Suite::Vrs() {
  if (![device supportsRasterizationRateMapWithLayerCount:1]) {
    Skip(@"vrs", @"Rasterization rate maps unsupported");
    return;
  }
  auto d = [MTLRasterizationRateMapDescriptor new];
  d.screenSize = MTLSizeMake(width, height, 1);
  const float rate = 0.5f;
  auto layer = [[MTLRasterizationRateLayerDescriptor alloc] initWithSampleCount:MTLSizeMake(1, 1, 0)
                                                                     horizontal:&rate
                                                                       vertical:&rate];
  [d setLayer:layer atIndex:0];
  auto map = [device newRasterizationRateMapWithDescriptor:d];
  if (!map) {
    Fail("Failed to create VRS map");
  }
  auto params = Buffer(std::max<NSUInteger>(map.parameterBufferSizeAndAlign.size, 64u));
  [map copyParameterDataToBuffer:params offset:0];
  auto opts = [MTLCompileOptions new];
  opts.languageVersion = MTLLanguageVersion3_0;
  auto lib = Compile(device, [NSString stringWithUTF8String:kVrsMsl], opts);
  auto expand = Kernel(device, lib, @"expand_vrs_color_cs");
  auto direct = Kernel(device, lib, @"resolve_vrs_color_cs");
  const uint32_t rect[] = {0, 0, 0, 0, width, height, width, height};
  auto scratch = Make(MTLTextureUsageShaderWrite), linear = Make();
  auto a = Make(kTarget, true), b = Make(kWritable, true);
  Gpu(@"vrs", @"expand_blit_snapshot", @"direct", a, b, [&](Command cb, bool fused) {
    auto enc = [cb computeCommandEncoder];
    [enc setTexture:(fused ? b : scratch) atIndex:0];
    [enc setTexture:input atIndex:1];
    [enc setBuffer:params offset:0 atIndex:0];
    [enc setBytes:rect length:sizeof(rect) atIndex:1];
    Dispatch(enc, fused ? direct : expand, width, height);
    if (!fused) {
      // Keep the seeded source intact for the next iteration.
      Copy(cb, scratch, linear);
      Copy(cb, linear, a);
    }
  });
}

void Suite::Allocation() {
  auto cached = Make(kTarget, true);
  Texture fresh = nil;
  Pair(@"allocation", @"new_texture", @"reuse_texture", @"CPU", [&](bool reuse) {
    auto start = Clock::now();
    // Batch to exceed the host clock resolution without keeping a batch of
    // 4K allocations live. Report the cost of one descriptor and texture.
    constexpr int batch = 32;
    for (int i = 0; i < batch; ++i) {
      @autoreleasepool {
        Texture texture = reuse ? cached : Make(kTarget, true);
        if (texture.width != width || texture.height != height) {
          Fail("Unexpected texture extent");
        }
        if (!reuse) {
          fresh = texture;
        }
      }
    }
    auto end = Clock::now();
    return std::chrono::duration<double, std::milli>(end - start).count() / batch;
  });
  auto cb = [queue commandBuffer];
  Copy(cb, input, cached);
  Copy(cb, input, fresh);
  Submit(cb);
  Verify(@"allocation", fresh, cached);
}

void Suite::Bindings() {
  // Constant and descriptor uploads are per draw, independent of resolution.
  // Change the first constant every 16 draws to force one upload per group.
  RegisterFile regs;
  constexpr uint32_t base = XE_GPU_REG_SHADER_CONSTANT_000_X;
  for (uint32_t i = 0; i < 1024; ++i) {
    regs[base + i] = i + 1;
  }
  Shader::ConstantRegisterMap map{};
  for (auto& bits : map.float_bitmap) {
    bits = 0x00FF00FF00FF00FFull;
  }
  constexpr size_t count = 256, stride = 128 * 4 + 32;
  auto upload = Buffer(count * stride * sizeof(uint32_t));
  auto words = static_cast<uint32_t*>(upload.contents);
  auto write = [&](uint32_t* dst) {
    if (!PackMetalFloatConstants(regs, map, base, dst, 512 * sizeof(uint32_t)) ||
        !InitializeMetalDescriptorIndices({32, true}, dst + 512, 32 * sizeof(uint32_t))) {
      Fail("Binding layout rejected");
    }
    for (uint32_t i = 0; i < 32; ++i) {
      dst[512 + i] = i + 17;
    }
  };
  // Independent reference for the eight-on, eight-off register pattern.
  std::array<uint32_t, stride> expected{};
  for (uint32_t i = 0; i < 512; ++i) {
    expected[i] = (i / 32) * 64 + (i % 32) + 1;
  }
  for (uint32_t i = 0; i < 32; ++i) {
    expected[512 + i] = i + 17;
  }
  std::array<uint32_t, count> offsets{};
  Pair(@"bindings_256", @"pack_and_write", @"reuse_16_draws", @"CPU", [&](bool reuse) {
    auto start = Clock::now();
    for (size_t i = 0; i < count; ++i) {
      offsets[i] = uint32_t((reuse ? i / 16 : i) * stride);
      if (!reuse || i % 16 == 0) {
        regs[base] = uint32_t(i / 16 + 1);
        write(words + offsets[i]);
      }
    }
    auto end = Clock::now();
    for (size_t i = 0; i < count; ++i) {
      const uint32_t* slice = words + offsets[i];
      expected[0] = uint32_t(i / 16 + 1);
      if (std::memcmp(slice, expected.data(), stride * sizeof(uint32_t))) {
        Fail("Binding mismatch");
      }
    }
    return std::chrono::duration<double, std::milli>(end - start).count();
  });
}

int Run(const Options& options) {
  auto device = MTLCreateSystemDefaultDevice();
  if (!device) {
    Fail("No Metal device");
  }
  auto queue = [device newCommandQueue];
  if (!queue) {
    Fail("No Metal queue");
  }
  auto results = [NSMutableArray array];
  printf("%s  %s  warmup=%d  samples=%d\n", device.name.UTF8String, XE_BUILD_COMMIT_SHORT,
         options.warmup, options.iterations);
  for (int scale : options.scales) {
    @autoreleasepool {
      Suite suite{device, queue, options, results, uint32_t(scale)};
      suite.Seed();
      @autoreleasepool {
        suite.Present();
      }
      @autoreleasepool {
        suite.Edram();
      }
      @autoreleasepool {
        suite.Msaa();
      }
      @autoreleasepool {
        suite.Vrs();
      }
      @autoreleasepool {
        suite.Allocation();
      }
      suite.Bindings();
    }
  }
  if (options.output) {
    NSDictionary* report = @{
      @"schema_version" : @1,
      @"device" : device.name,
      @"os" : NSProcessInfo.processInfo.operatingSystemVersionString,
      @"memory_bytes" : @(NSProcessInfo.processInfo.physicalMemory),
      @"commit" : @XE_BUILD_COMMIT,
      @"branch" : @XE_BUILD_BRANCH,
      @"configuration" : @XE_BENCHMARK_CONFIG,
      @"iterations" : @(options.iterations),
      @"warmup" : @(options.warmup),
      @"results" : results
    };
    NSError* error = nil;
    NSData* json =
        [NSJSONSerialization dataWithJSONObject:report
                                        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                          error:&error];
    if (!json || ![json writeToFile:[NSString stringWithUTF8String:options.output]
                            options:NSDataWritingAtomic
                              error:&error]) {
      Fail("Cannot write JSON", error);
    }
  }
  return EXIT_SUCCESS;
}
}  // namespace
}  // namespace xe::gpu::metal

int main(int argc, char** argv) {
  @autoreleasepool {
    return xe::gpu::metal::Run(xe::gpu::metal::Parse(argc, argv));
  }
}
