/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// What a frame's draws cost the CPU to encode with Metal 3 (as the encoder
// thread does, metal_encode_stream.mm) and with Metal 4: argument tables,
// a residency set in place of useResource, a bump buffer in place of
// setVertexBytes, a reused command allocator. The calls per draw are options;
// XE_METAL_ENCODE_CENSUS=1 logs a game's.
//
//   xenia-gpu-metal4-encode-benchmark [--draws=5000] [--passes=30]
//     [--pipeline=0.3] [--buffers=2] [--offsets=2] [--bytes=2]
//     [--resources=1] [--state=0.5] [--frames=200]

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <string>
#include <vector>

namespace {

struct Mix {
  double draws = 5000, passes = 30, pipeline = 0.3, buffers = 2, offsets = 2,
         bytes = 2, resources = 1, state = 0.5, frames = 200;
};

constexpr NSUInteger kSize = 64;
constexpr uint32_t kSlots = 8;       // buffer slots of each stage
constexpr uint32_t kBytesSlot = 16;  // and the two that setBytes uses
constexpr uint32_t kResources = 64;

const char* kSource = R"(
#include <metal_stdlib>
using namespace metal;
struct Out { float4 position [[position]]; float4 color; };
vertex Out vs(uint id [[vertex_id]], constant float4& a [[buffer(0)]],
              constant float4& b [[buffer(1)]], constant uint4& extra [[buffer(16)]],
              uint draw [[base_instance]]) {
  // One triangle in a cell of its own for each draw.
  float2 cell = float2(draw % 64, (draw / 64) % 64);
  float2 corner = float2(id & 1, id >> 1) * 2.0;
  Out o;
  o.position = float4((cell + corner) / 32.0 - 1.0, 0.5, 1.0);
  o.color = a + b * 0.25 + float(extra.x % 7) * 0.02;
  return o;
}
fragment float4 fs(Out in [[stage_in]], constant float4& c [[buffer(0)]]) {
  return in.color + c * 0.5;
}
fragment float4 fs2(Out in [[stage_in]], constant float4& c [[buffer(0)]]) {
  return in.color.bgra + c * 0.25;
}
)";

double Cpu() {
  timespec t;
  clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t);
  return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

[[noreturn]] void Fail(const char* what, NSError* error = nil) {
  fprintf(stderr, "%s %s\n", what, error ? error.localizedDescription.UTF8String : "");
  exit(1);
}

// Spreads `rate` events a draw evenly over the draws.
uint32_t Count(double rate, uint64_t draw) {
  return uint32_t(std::floor(rate * double(draw + 1)) - std::floor(rate * double(draw)));
}

struct Bench {
  Mix mix;
  id<MTLDevice> device;
  id<MTLRenderPipelineState> pipelines[2];
  id<MTLDepthStencilState> depth[2];
  id<MTLBuffer> constants[4], indices, bump[2];
  id<MTLBuffer> resources[kResources];

  // The calls both make, in the same order with the same values. `E` turns
  // them into Metal 3 or 4.
  template <typename E>
  void Draws(E& e, uint64_t first, uint64_t end) {
    for (uint64_t d = first; d < end; ++d) {
      const bool begin = d == first;
      if (begin || Count(mix.pipeline, d)) e.Pipeline(pipelines[(d / 7) & 1]);
      if (begin || Count(mix.state, d)) e.State(depth[(d / 5) & 1], d);
      if (begin) {
        for (uint32_t s = 0; s < 2; ++s) {
          for (uint32_t i = 0; i < 2; ++i) e.Buffer(s, constants[i], 0, i);
        }
      }
      for (uint32_t i = 0, n = Count(mix.buffers, d); i < n; ++i) {
        e.Buffer(i & 1, constants[(d + i) & 3], ((d * 3 + i) % 255) * 256, (i / 2) % kSlots);
      }
      for (uint32_t i = 0, n = Count(mix.offsets, d); i < n; ++i) {
        e.Offset(i & 1, ((d * 5 + i) % 255) * 256, i / 2 % 2);
      }
      const uint32_t args[5] = {uint32_t(d), 0, 0, 1, 0};
      const uint32_t n = std::max(uint32_t(begin), Count(mix.bytes, d));
      for (uint32_t i = 0; i < n; ++i) e.Bytes(args, i ? 4 : 20, kBytesSlot + i % 2);
      for (uint32_t i = 0, n = Count(mix.resources, d); i < n; ++i) {
        e.Use(resources[(d + i) % kResources]);
      }
      e.Draw(indices, d);
    }
  }
};

struct Encode3 {
  id<MTLRenderCommandEncoder> enc;
  void Pipeline(id<MTLRenderPipelineState> p) { [enc setRenderPipelineState:p]; }
  void State(id<MTLDepthStencilState> s, uint64_t d) {
    [enc setDepthStencilState:s];
    [enc setCullMode:MTLCullModeNone];
    [enc setScissorRect:MTLScissorRect{0, 0, kSize, kSize}];
  }
  void Buffer(uint32_t stage, id<MTLBuffer> b, NSUInteger offset, NSUInteger i) {
    if (stage) {
      [enc setFragmentBuffer:b offset:offset atIndex:i];
    } else {
      [enc setVertexBuffer:b offset:offset atIndex:i];
    }
  }
  void Offset(uint32_t stage, NSUInteger offset, NSUInteger i) {
    if (stage) {
      [enc setFragmentBufferOffset:offset atIndex:i];
    } else {
      [enc setVertexBufferOffset:offset atIndex:i];
    }
  }
  void Bytes(const void* p, NSUInteger n, NSUInteger i) {
    [enc setVertexBytes:p length:n atIndex:i];
  }
  void Use(id<MTLResource> r) {
    [enc useResource:r usage:MTLResourceUsageRead stages:MTLRenderStageVertex | MTLRenderStageFragment];
  }
  void Draw(id<MTLBuffer> indices, NSUInteger draw) {
    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                    indexCount:3
                     indexType:MTLIndexTypeUInt16
                   indexBuffer:indices
             indexBufferOffset:0
                 instanceCount:1
                    baseVertex:0
                  baseInstance:draw];
  }
};

struct API_AVAILABLE(macos(26.0)) Encode4 {
  id<MTL4RenderCommandEncoder> enc;
  id<MTL4ArgumentTable> tables[2];
  // Addresses are asked for once, not at every call.
  struct Address { const void* key; MTLGPUAddress address; };
  const std::vector<Address>* addresses;
  MTLGPUAddress bound[2][kSlots] = {};
  uint8_t* bump;
  MTLGPUAddress bump_address;
  uint64_t bump_used = 0;
  MTLGPUAddress index_address;

  MTLGPUAddress Of(id<MTLBuffer> b) const {
    const void* key = (__bridge const void*)b;
    for (const Address& a : *addresses) {
      if (a.key == key) return a.address;
    }
    return b.gpuAddress;
  }
  void Pipeline(id<MTLRenderPipelineState> p) { [enc setRenderPipelineState:p]; }
  void State(id<MTLDepthStencilState> s, uint64_t d) {
    [enc setDepthStencilState:s];
    [enc setCullMode:MTLCullModeNone];
    [enc setScissorRect:MTLScissorRect{0, 0, kSize, kSize}];
  }
  void Buffer(uint32_t stage, id<MTLBuffer> b, NSUInteger offset, NSUInteger i) {
    bound[stage][i] = Of(b);
    [tables[stage] setAddress:bound[stage][i] + offset atIndex:i];
  }
  void Offset(uint32_t stage, NSUInteger offset, NSUInteger i) {
    [tables[stage] setAddress:bound[stage][i] + offset atIndex:i];
  }
  void Bytes(const void* p, NSUInteger n, NSUInteger i) {
    std::memcpy(bump + bump_used, p, n);
    [tables[0] setAddress:bump_address + bump_used atIndex:i];
    bump_used += 32;
  }
  void Use(id<MTLResource>) {}
  void Draw(id<MTLBuffer>, NSUInteger draw) {
    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                    indexCount:3
                     indexType:MTLIndexTypeUInt16
                   indexBuffer:index_address
             indexBufferLength:6
                 instanceCount:1
                    baseVertex:0
                  baseInstance:draw];
  }
};

struct Times {
  std::vector<double> ms;
  double Median() {
    std::sort(ms.begin(), ms.end());
    return ms[ms.size() / 2];
  }
};

int Run(const Mix& mix) {
  Bench b;
  b.mix = mix;
  b.device = MTLCreateSystemDefaultDevice();
  id<MTLDevice> device = b.device;
  NSError* error = nil;
  id<MTLLibrary> library = [device newLibraryWithSource:@(kSource) options:nil error:&error];
  if (!library) Fail("shaders:", error);
  for (int i = 0; i < 2; ++i) {
    auto d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"vs"];
    d.fragmentFunction = [library newFunctionWithName:i ? @"fs2" : @"fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    b.pipelines[i] = [device newRenderPipelineStateWithDescriptor:d error:&error];
    if (!b.pipelines[i]) Fail("pipeline:", error);
    auto s = [MTLDepthStencilDescriptor new];
    s.label = i ? @"a" : @"b";
    b.depth[i] = [device newDepthStencilStateWithDescriptor:s];
  }
  for (int i = 0; i < 4; ++i) {
    b.constants[i] = [device newBufferWithLength:65536 options:MTLResourceStorageModeShared];
    auto f = static_cast<float*>(b.constants[i].contents);
    for (int k = 0; k < 16384; ++k) f[k] = float((k * 37 + i * 11) % 101) / 101.0f;
  }
  const uint16_t tri[3] = {0, 1, 2};
  b.indices = [device newBufferWithBytes:tri length:6 options:MTLResourceStorageModeShared];
  for (uint32_t i = 0; i < kResources; ++i) {
    b.resources[i] = [device newBufferWithLength:4096 options:MTLResourceStorageModePrivate];
  }
  id<MTLTexture> targets[2];
  for (auto& t : targets) {
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                width:kSize
                                                               height:kSize
                                                            mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget;
    d.storageMode = MTLStorageModeShared;
    t = [device newTextureWithDescriptor:d];
  }
  const uint64_t draws = uint64_t(mix.draws), passes = std::max(1.0, mix.passes);
  const int frames = int(mix.frames), warmup = 20;
  auto pass_draws = [&](uint64_t p) { return draws * p / passes; };

  Times three, four;
  id<MTLCommandQueue> queue = [device newCommandQueue];
  const bool has4 = [] {
    if (@available(macOS 26.0, *)) return true;
    return false;
  }() && [device supportsFamily:MTLGPUFamily(5002)];

  auto frame3 = [&]() -> double {
    @autoreleasepool {
      const double start = Cpu();
      id<MTLCommandBuffer> cb = [queue commandBuffer];
      for (uint64_t p = 0; p < passes; ++p) {
        auto rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = targets[0];
        rp.colorAttachments[0].loadAction = p ? MTLLoadActionLoad : MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        Encode3 e{[cb renderCommandEncoderWithDescriptor:rp]};
        b.Draws(e, pass_draws(p), pass_draws(p + 1));
        [e.enc endEncoding];
      }
      [cb commit];
      const double ms = Cpu() - start;
      [cb waitUntilCompleted];
      if (cb.error) Fail("Metal 3:", cb.error);
      return ms;
    }
  };

  if (!has4) {
    for (int i = 0; i < warmup + frames; ++i) {
      const double ms = frame3();
      if (i >= warmup) three.ms.push_back(ms);
    }
    printf("%s: Metal 3 %.3f ms a frame; no Metal 4 here\n", device.name.UTF8String, three.Median());
    return 0;
  }
  if (@available(macOS 26.0, *)) {
    id<MTL4CommandQueue> queue4 = [device newMTL4CommandQueue];
    id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
    id<MTL4CommandBuffer> cb = [device newCommandBuffer];
    id<MTLSharedEvent> done = [device newSharedEvent];
    id<MTLBuffer> bump = [device newBufferWithLength:NSUInteger(draws * (std::ceil(mix.bytes) + 1) * 32 + passes * 32 + 4096)
                                             options:MTLResourceStorageModeShared];
    auto rd = [MTLResidencySetDescriptor new];
    id<MTLResidencySet> set = [device newResidencySetWithDescriptor:rd error:&error];
    if (!queue4 || !allocator || !cb || !set) Fail("Metal 4 objects", error);
    std::vector<Encode4::Address> addresses;
    for (id<MTLBuffer> c : b.constants) {
      [set addAllocation:c];
      addresses.push_back({(__bridge const void*)c, c.gpuAddress});
    }
    for (id<MTLBuffer> r : b.resources) [set addAllocation:r];
    [set addAllocation:b.indices];
    [set addAllocation:bump];
    [set addAllocation:targets[1]];
    [set commit];
    [queue4 addResidencySet:set];
    auto td = [MTL4ArgumentTableDescriptor new];
    td.maxBufferBindCount = kBytesSlot + 2;
    id<MTL4ArgumentTable> tables[2];
    for (auto& t : tables) {
      t = [device newArgumentTableWithDescriptor:td error:&error];
      if (!t) Fail("argument table:", error);
    }
    uint64_t serial = 0;
    auto frame4 = [&]() -> double {
      @autoreleasepool {
        const double start = Cpu();
        [allocator reset];
        [cb beginCommandBufferWithAllocator:allocator];
        uint64_t used = 0;
        for (uint64_t p = 0; p < passes; ++p) {
          auto rp = [MTL4RenderPassDescriptor new];
          rp.colorAttachments[0].texture = targets[1];
          rp.colorAttachments[0].loadAction = p ? MTLLoadActionLoad : MTLLoadActionClear;
          rp.colorAttachments[0].storeAction = MTLStoreActionStore;
          Encode4 e;
          e.enc = [cb renderCommandEncoderWithDescriptor:rp];
          // No hazard tracking in Metal 4: a pass waits for the last itself.
          if (p) {
            [e.enc barrierAfterQueueStages:MTLStageFragment
                              beforeStages:MTLStageFragment
                         visibilityOptions:MTL4VisibilityOptionDevice];
          }
          e.tables[0] = tables[0];
          e.tables[1] = tables[1];
          [e.enc setArgumentTable:tables[0] atStages:MTLRenderStageVertex];
          [e.enc setArgumentTable:tables[1] atStages:MTLRenderStageFragment];
          e.addresses = &addresses;
          e.bump = static_cast<uint8_t*>(bump.contents);
          e.bump_address = bump.gpuAddress;
          e.bump_used = used;
          e.index_address = b.indices.gpuAddress;
          b.Draws(e, pass_draws(p), pass_draws(p + 1));
          used = e.bump_used;
          [e.enc endEncoding];
        }
        [cb endCommandBuffer];
        [queue4 commit:&cb count:1];
        [queue4 signalEvent:done value:++serial];
        const double ms = Cpu() - start;
        if (![done waitUntilSignaledValue:serial timeoutMS:5000]) Fail("Metal 4: timed out");
        return ms;
      }
    };
    // In turn, so that a change of clock speed meets both alike.
    for (int i = 0; i < warmup + frames; ++i) {
      const double a = frame3(), c = frame4();
      if (i >= warmup) {
        three.ms.push_back(a);
        four.ms.push_back(c);
      }
    }
  }
  std::vector<uint8_t> image[2];
  uint64_t drawn = 0, differ = 0;
  for (int i = 0; i < 2; ++i) {
    image[i].resize(kSize * kSize * 4);
    [targets[i] getBytes:image[i].data()
             bytesPerRow:kSize * 4
              fromRegion:MTLRegionMake2D(0, 0, kSize, kSize)
             mipmapLevel:0];
  }
  for (size_t i = 0; i < image[0].size(); ++i) {
    drawn += image[0][i] != 0;
    differ += image[0][i] != image[1][i];
  }
  const double m3 = three.Median(), m4 = four.Median();
  printf("%s, %.0f draws in %.0f passes: Metal 3 %.3f ms, Metal 4 %.3f ms of CPU a frame "
         "(%.2f and %.2f us a draw, %+.0f%%); pictures %s\n",
         device.name.UTF8String, mix.draws, mix.passes, m3, m4, m3 * 1000 / draws, m4 * 1000 / draws,
         100 * (m4 - m3) / m3, !drawn ? "EMPTY" : differ ? "DIFFER" : "match");
  return !drawn || differ;
}

}  // namespace

int main(int argc, char** argv) {
  @autoreleasepool {
    Mix mix;
    const struct { const char* name; double* value; } options[] = {
        {"--draws=", &mix.draws},     {"--passes=", &mix.passes},       {"--pipeline=", &mix.pipeline},
        {"--buffers=", &mix.buffers}, {"--offsets=", &mix.offsets},     {"--bytes=", &mix.bytes},
        {"--state=", &mix.state},     {"--resources=", &mix.resources}, {"--frames=", &mix.frames}};
    for (int i = 1; i < argc; ++i) {
      bool known = false;
      for (const auto& o : options) {
        if (!strncmp(argv[i], o.name, strlen(o.name))) {
          *o.value = atof(argv[i] + strlen(o.name));
          known = true;
        }
      }
      if (!known) Fail(argv[i]);
    }
    return Run(mix);
  }
}
