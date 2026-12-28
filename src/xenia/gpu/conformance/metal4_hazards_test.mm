/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "third_party/catch/include/catch.hpp"

#import <Metal/Metal.h>

#include <bitset>
#include <memory>
#include <random>
#include <vector>

#include "xenia/ui/metal/metal4_hazards.h"
#include "xenia/ui/metal/metal4_queue.h"

using namespace xe::ui::metal;

namespace {

constexpr uint32_t kGeometry = 1u << kMetal4Geometry;
constexpr uint32_t kPixels = 1u << kMetal4Pixels;
constexpr uint32_t kCompute = 1u << kMetal4Compute;

// Resources are named by any address.
const char kNames[8] = {};

}  // namespace

TEST_CASE("Metal 4 waits only where work conflicts", "[metal][metal4]") {
  Metal4QueueHazards queue;
  Metal4Hazards cb;
  cb.Reset(&queue);
  auto* a = cb.Find(&kNames[0]);
  auto* b = cb.Find(&kNames[1]);
  // A pass draws a, a dispatch loads b: nothing in common.
  cb.BeginEncoder();
  CHECK(cb.Use(a, kPixels, true) == 0);
  cb.BeginEncoder();
  CHECK(cb.Use(b, kCompute, true) == 0);
  // A pass samples both.
  cb.BeginEncoder();
  CHECK(cb.Use(a, kPixels, false) == Metal4Wait(kMetal4Pixels, kMetal4Pixels));
  CHECK(cb.Use(b, kPixels, false) == Metal4Wait(kMetal4Compute, kMetal4Pixels));
  // Once is enough, and reads do not wait for reads.
  CHECK(cb.Use(b, kPixels, false) == 0);
  cb.BeginEncoder();
  CHECK(cb.Use(a, kPixels, false) == 0);
  CHECK(cb.Use(a, kGeometry, false) ==
        Metal4Wait(kMetal4Pixels, kMetal4Geometry));
  // A write waits for the reads, and for those of the encoder before even if
  // its own encoder reads first.
  cb.BeginEncoder();
  CHECK(cb.Use(b, kPixels, false) == 0);
  CHECK(cb.Use(b, kPixels, true) == Metal4Wait(kMetal4Pixels, kMetal4Pixels));

  bool barrier;
  const uint64_t first = queue.Commit(cb, false, &barrier);
  CHECK(!barrier);
  // The next command buffer.
  Metal4Hazards next;
  next.Reset(&queue);
  next.BeginEncoder();
  CHECK(next.Use(next.Find(&kNames[0]), kCompute, false) ==
        Metal4Wait(kMetal4Pixels, kMetal4Compute));
  CHECK(next.Use(next.Find(&kNames[2]), kCompute, true) == 0);
  // Finished work needs no wait.
  queue.End(first);
  Metal4Hazards late;
  late.Reset(&queue);
  late.BeginEncoder();
  CHECK(late.Use(late.Find(&kNames[0]), kCompute, true) == 0);
}

TEST_CASE("Metal 4 command buffers committed out of order wait",
          "[metal][metal4]") {
  Metal4QueueHazards queue;
  Metal4Hazards frame, side, other;
  bool barrier;
  // The frame reads before the side one, committed first, writes.
  frame.Reset(&queue);
  frame.BeginEncoder();
  CHECK(frame.Use(frame.Find(&kNames[0]), kPixels, false) == 0);
  side.Reset(&queue);
  side.BeginEncoder();
  CHECK(side.Use(side.Find(&kNames[0]), kCompute, true) == 0);
  queue.Commit(side, false, &barrier);
  CHECK(!barrier);
  queue.Commit(frame, false, &barrier);
  CHECK(barrier);
  // Without anything in common, no barrier.
  frame.Reset(&queue);
  frame.BeginEncoder();
  CHECK(frame.Use(frame.Find(&kNames[1]), kPixels, true) == 0);
  other.Reset(&queue);
  other.BeginEncoder();
  CHECK(other.Use(other.Find(&kNames[2]), kCompute, true) == 0);
  queue.Commit(other, false, &barrier);
  CHECK(!barrier);
  queue.Commit(frame, false, &barrier);
  CHECK(!barrier);
  // All of an opaque one is waited for.
  other.Reset(&queue);
  queue.Commit(other, true, &barrier);
  frame.Reset(&queue);
  frame.BeginEncoder();
  CHECK(Metal4WaitsOf(frame.Use(frame.Find(&kNames[3]), kPixels, false),
                      kMetal4Pixels) == 7);
}

// Against the plain rule: if one of two uses writes, the first has to be done
// before the second starts. Known to be done before the work of a stage of an
// encoder: that of stages before a barrier or a fence for it, and what was
// known to be done before that work.
TEST_CASE("Metal 4 waits order random work", "[metal][metal4]") {
  constexpr size_t kUses = 1 << 13;
  using Uses = std::bitset<kUses>;
  struct Op {
    uint32_t encoder, resource, stage;
    // Bytes of a buffer whose ranges are told apart, otherwise all.
    uint64_t begin, end;
    bool write;
    uint32_t waits;
    Metal4FenceSet fences;
  };
  struct Past {
    uint32_t resource;
    uint64_t begin, end;
    bool write;
    uint64_t encoder;
  };
  const bool with_fences = GENERATE(false, true);
  const bool with_ranges = GENERATE(false, true);
  const bool with_joined = GENERATE(false, true);
  constexpr int kComputes = -1, kNoFence = -2;
  constexpr uint64_t kBufferBytes = 100 * kMetal4BlockBytes;
  std::mt19937 random(4);
  Metal4QueueHazards queue;
  std::vector<Past> past;
  // Done once all work so far of a stage is.
  auto done = std::make_unique<Uses[]>(kMetal4Stages);
  // Done before all work of a stage from here on.
  auto before_all = std::make_unique<Uses[]>(kMetal4Stages);
  // Done once a fence is updated.
  auto fence_done = std::make_unique<Uses[]>(kMetal4FenceCount);
  uint64_t encoder = 0;
  uint32_t wrong = 0, conflicts = 0, barriers = 0, fence_waits = 0, inner = 0;
  for (uint32_t i = 0; i < 400; ++i) {
    // One in three has another one encoded and committed in the middle.
    const bool interleaved = random() % 3 == 0;
    Metal4Hazards cbs[2];
    std::vector<Op> ops[2];
    // Of each encoder, none for those that compute.
    std::vector<int> updates[2];
    // Goes on in the encoder before.
    std::vector<bool> joined[2];
    cbs[0].Reset(&queue);
    auto encode = [&](uint32_t which, uint32_t encoders) {
      for (uint32_t e = 0; e < encoders; ++e) {
        const bool compute = random() % 2;
        // Not across the other command buffer's commit.
        const bool join = with_joined && compute && e &&
                          updates[which].back() == kComputes && random() % 4;
        const uint32_t fence = cbs[which].BeginEncoder(!compute, join);
        joined[which].push_back(join);
        updates[which].push_back(compute        ? kComputes
                                 : !with_fences ? kNoFence
                                                : int(fence));
        for (uint32_t u = 0; u < 4; ++u) {
          Op op = {uint32_t(updates[which].size() - 1),
                   uint32_t(random() % 8),
                   compute ? kMetal4Compute : uint32_t(random() % 2),
                   0,
                   kBufferBytes,
                   random() % 3 == 0};
          Metal4FenceSet fences[kMetal4Stages];
          Metal4FenceSet* const fences_out = with_fences ? fences : nullptr;
          Metal4Hazards::Resource* resource =
              cbs[which].Find(&kNames[op.resource]);
          if (with_ranges && op.resource < 4) {
            resource->start = (op.resource + 1) * (uint64_t(1) << 32);
            // Now and then all of it, or a range too long to tell apart.
            const uint32_t kind = random() % 16;
            if (kind) {
              const uint64_t length =
                  kind == 1 ? 80 * kMetal4BlockBytes
                            : 1 + random() % (4 * kMetal4BlockBytes);
              op.begin = random() % (kBufferBytes - length);
              op.end = op.begin + length;
              op.waits = cbs[which].UseRange(resource, op.begin, length,
                                             1u << op.stage, op.write,
                                             fences_out);
            }
          }
          if (op.end - op.begin == kBufferBytes) {
            op.waits = cbs[which].Use(resource, 1u << op.stage, op.write,
                                      fences_out);
          }
          op.fences = fences[op.stage];
          ops[which].push_back(op);
        }
      }
    };
    auto commit = [&](uint32_t which) {
      bool barrier;
      queue.Commit(cbs[which], false, &barrier);
      if (barrier) {
        const Uses all = done[0] | done[1] | done[2];
        for (uint32_t stage = 0; stage < kMetal4Stages; ++stage) {
          before_all[stage] |= all;
        }
      }
      size_t next = 0;
      // Before the work of this encoder from here on, and once all is done.
      auto before = std::make_unique<Uses[]>(kMetal4Stages);
      auto after = std::make_unique<Uses[]>(kMetal4Stages);
      for (uint32_t e = 0; e < updates[which].size(); ++e) {
        ++encoder;
        if (!joined[which][e]) {
          std::copy_n(before_all.get(), kMetal4Stages, before.get());
          std::fill_n(after.get(), kMetal4Stages, Uses());
        }
        for (; next < ops[which].size() && ops[which][next].encoder == e;
             ++next) {
          const Op& op = ops[which][next];
          if (op.waits & kMetal4InnerWait) {
            before[kMetal4Compute] |= after[kMetal4Compute];
            ++inner;
          }
          for (uint32_t first = 0; first < kMetal4Stages; ++first) {
            for (uint32_t then = 0; then < kMetal4Stages; ++then) {
              if (op.waits & Metal4Wait(first, then)) {
                before[then] |= done[first];
                before_all[then] |= done[first];
                ++barriers;
              }
            }
          }
          for (uint32_t fence = 0; fence < kMetal4FenceCount; ++fence) {
            if (op.fences[fence]) {
              before[op.stage] |= fence_done[fence];
              ++fence_waits;
            }
          }
          for (size_t p = 0; p < past.size(); ++p) {
            if (past[p].resource == op.resource && past[p].begin < op.end &&
                op.begin < past[p].end &&
                (past[p].write || op.write) && past[p].encoder != encoder) {
              ++conflicts;
              wrong += !before[op.stage][p];
            }
          }
          after[op.stage] |= before[op.stage];
          REQUIRE(past.size() < kUses);
          after[op.stage].set(past.size());
          past.push_back({op.resource, op.begin, op.end, op.write, encoder});
        }
        if (updates[which][e] >= 0) {
          // An update counts as work of its stage.
          after[kMetal4Pixels] |= before[kMetal4Pixels];
          fence_done[updates[which][e]] |= after[kMetal4Pixels];
        }
        // A queue barrier is for earlier encoders, not for this one's work.
        if (e + 1 == updates[which].size() || !joined[which][e + 1]) {
          for (uint32_t stage = 0; stage < kMetal4Stages; ++stage) {
            done[stage] |= after[stage];
          }
        }
      }
    };
    encode(0, 3);
    if (interleaved) {
      cbs[1].Reset(&queue);
      encode(1, 2);
      commit(1);
      encode(0, 2);
    }
    commit(0);
  }
  INFO(conflicts << " conflicts, " << barriers << " barriers, " << fence_waits
                 << " fence waits");
  CHECK(wrong == 0);
  CHECK(barriers > 100);
  CHECK((fence_waits > 100) == with_fences);
  CHECK((inner > 100) == with_joined);
}

// With fences, a pass that has nothing to do with the data is not waited for.
TEST_CASE("Metal 4 waits only for the passes it needs", "[metal][metal4]") {
  Metal4QueueHazards queue;
  Metal4Hazards cb;
  cb.Reset(&queue);
  auto use = [&](Metal4Hazards& in, uint32_t resource, uint32_t stages,
                 bool write, Metal4FenceSet* fences) {
    std::fill_n(fences, kMetal4Stages, Metal4FenceSet());
    return in.Use(in.Find(&kNames[resource]), stages, write, fences);
  };
  Metal4FenceSet fences[kMetal4Stages];
  const uint32_t first = cb.BeginEncoder(true);
  CHECK(use(cb, 0, kPixels, true, fences) == 0);
  const uint32_t second = cb.BeginEncoder(true);
  CHECK(use(cb, 1, kPixels, true, fences) == 0);
  CHECK(first != second);
  cb.BeginEncoder();
  CHECK(use(cb, 0, kCompute, false, fences) == 0);
  CHECK(fences[kMetal4Compute].count() == 1);
  CHECK(fences[kMetal4Compute][first]);
  // Also from another command buffer.
  bool barrier;
  queue.Commit(cb, false, &barrier);
  CHECK(!barrier);
  Metal4Hazards next;
  next.Reset(&queue);
  next.BeginEncoder();
  CHECK(use(next, 1, kCompute, true, fences) == 0);
  CHECK(fences[kMetal4Compute].count() == 1);
  CHECK(fences[kMetal4Compute][second]);
  // What came in between was waited for already.
  queue.Commit(next, false, &barrier);
  CHECK(!barrier);
  // Of many readers, a barrier waits for all.
  next.Reset(&queue);
  for (uint32_t i = 0; i < kMetal4MaxFenceWaits + 1; ++i) {
    next.BeginEncoder(true);
    use(next, 2, kPixels, false, fences);
  }
  next.BeginEncoder();
  CHECK(use(next, 2, kCompute, true, fences) ==
        Metal4Wait(kMetal4Pixels, kMetal4Compute));
  CHECK(fences[kMetal4Compute].none());
}

// Each step depends on the one before through another kind of stage; without
// the waits the GPU runs them at once and the sums come out wrong.
TEST_CASE("Metal 4 ranges of a buffer wait only where they meet",
          "[metal][metal4]") {
  constexpr uint32_t kGeometryStage = 1u << kMetal4Geometry;
  constexpr uint32_t kComputeStage = 1u << kMetal4Compute;
  constexpr uint32_t kWait = Metal4Wait(kMetal4Compute, kMetal4Geometry);
  constexpr uint64_t kBlock = kMetal4BlockBytes;
  Metal4QueueHazards queue;
  auto memory = [](Metal4Hazards& cb) {
    Metal4Hazards::Resource* resource = cb.Find(&kNames[0]);
    resource->start = uint64_t(1) << 32;
    return resource;
  };
  Metal4Hazards cb;
  cb.Reset(&queue);
  cb.BeginEncoder();
  CHECK(!cb.UseRange(memory(cb), 8 * kBlock, 2 * kBlock, kComputeStage, true));
  cb.BeginEncoder(true);
  CHECK(!cb.UseRange(memory(cb), 0, 8 * kBlock, kGeometryStage, false));
  CHECK(!cb.UseRange(memory(cb), 10 * kBlock, 64, kGeometryStage, false));
  // Its last byte.
  CHECK(cb.UseRange(memory(cb), 10 * kBlock - 1, 1, kGeometryStage, false) ==
        kWait);
  cb.BeginEncoder(true);
  CHECK(!cb.Use(memory(cb), kGeometryStage, false));
  bool barrier;
  queue.Commit(cb, false, &barrier);
  CHECK(!barrier);

  // The same from another command buffer, which has to wait for the vertices
  // that read all of it above, and all against a part.
  Metal4Hazards next;
  next.Reset(&queue);
  next.BeginEncoder();
  CHECK(next.UseRange(memory(next), 20 * kBlock, 1, kComputeStage, true) ==
        Metal4Wait(kMetal4Geometry, kMetal4Compute));
  next.BeginEncoder(true);
  CHECK(!next.UseRange(memory(next), 21 * kBlock, 1, kGeometryStage, false));
  CHECK(next.Use(memory(next), kGeometryStage, false) == kWait);
}

TEST_CASE("Metal 4 joined encoders wait inside and for what was before",
          "[metal][metal4]") {
  constexpr uint32_t kStage = 1u << kMetal4Compute;
  constexpr uint32_t kQueueWait = Metal4Wait(kMetal4Compute, kMetal4Compute);
  constexpr uint64_t kBlock = kMetal4BlockBytes;
  Metal4QueueHazards queue;
  Metal4Hazards cb;
  cb.Reset(&queue);
  Metal4Hazards::Resource* a = cb.Find(&kNames[0]);
  Metal4Hazards::Resource* b = cb.Find(&kNames[1]);
  SECTION("Work inside") {
    cb.BeginEncoder();
    CHECK(!cb.Use(a, kStage, true));
    cb.BeginEncoder(false, true);
    CHECK(!cb.Use(b, kStage, true));
    CHECK(cb.Use(a, kStage, false) == kMetal4InnerWait);
    cb.BeginEncoder(false, true);
    // Read after that barrier; the one for this is enough for the other too.
    CHECK(cb.Use(a, kStage, true) == kMetal4InnerWait);
    CHECK(!cb.Use(b, kStage, false));
    // Another encoder waits for all of them.
    cb.BeginEncoder();
    CHECK(cb.Use(a, kStage, false) == kQueueWait);
    CHECK(!cb.Use(b, kStage, true));
  }
  SECTION("A write after reads inside and before") {
    cb.BeginEncoder();
    CHECK(!cb.Use(a, kStage, false));
    cb.BeginEncoder();
    CHECK(!cb.Use(a, kStage, false));
    cb.BeginEncoder(false, true);
    CHECK(cb.Use(a, kStage, true) == (kMetal4InnerWait | kQueueWait));
  }
  SECTION("All of a buffer after ranges written inside and before") {
    a->start = uint64_t(1) << 32;
    cb.BeginEncoder();
    CHECK(!cb.UseRange(a, 0, 1, kStage, true));
    cb.BeginEncoder();
    CHECK(!cb.UseRange(a, 5 * kBlock, 1, kStage, true));
    cb.BeginEncoder(false, true);
    CHECK(cb.Use(a, kStage, false) == (kMetal4InnerWait | kQueueWait));
  }
}

TEST_CASE("Metal 4 work runs in the order of its data", "[metal][metal4]") {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device || !Metal4Supported(device)) {
      WARN("Metal 4 not supported on this device");
      return;
    }
    id<MTLCommandQueue> queue = NewMetal4Queue(device);
    REQUIRE(queue != nil);
    NSError* error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:@R"MSL(
#include <metal_stdlib>
using namespace metal;
constant uint kSize = 256;
kernel void step(texture2d<uint, access::read> from [[texture(0)]],
                 device uint* to [[buffer(0)]],
                 constant uint& add [[buffer(1)]],
                 uint2 at [[thread_position_in_grid]]) {
  uint value = from.read(at).r;
  // Long enough to overlap with what comes next.
  for (uint i = 0; i < 200; ++i) {
    value = value * 5u + 1u;
    value = (value - 1u) * 3435973837u;
  }
  to[at.y * kSize + at.x] = value + add;
}
struct Out { float4 position [[position]]; uint add [[flat]]; };
vertex Out cover(uint id [[vertex_id]], device const uint* from [[buffer(0)]]) {
  Out out;
  out.position = float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
  out.add = from[kSize * kSize - 1];
  return out;
}
fragment uint4 draw(Out in [[stage_in]],
                    device const uint* from [[buffer(0)]]) {
  const uint2 at = uint2(in.position.xy);
  const uint value = from[at.y * kSize + at.x];
  // All pixels are equal, so both stages have read the same step.
  return uint4(value == in.add ? value + 1u : 0x80000000u);
}
)MSL"
                                                  options:nil
                                                    error:&error];
    INFO((error ? error.localizedDescription.UTF8String : ""));
    REQUIRE(library != nil);
    id<MTLComputePipelineState> step = NewComputePipeline(
        device, [library newFunctionWithName:@"step"], &error);
    REQUIRE(step != nil);
    MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [library newFunctionWithName:@"cover"];
    desc.fragmentFunction = [library newFunctionWithName:@"draw"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    id<MTLRenderPipelineState> draw =
        [device newRenderPipelineStateWithDescriptor:desc error:&error];
    REQUIRE(draw != nil);
    MTLTextureDescriptor* texture_desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint
                                     width:256
                                    height:256
                                 mipmapped:NO];
    texture_desc.usage =
        MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    texture_desc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [device newTextureWithDescriptor:texture_desc];
    constexpr uint32_t kBytes = 256 * 256 * 4;
    id<MTLBuffer> buffer = [device newBufferWithLength:kBytes
                                               options:MTLResourceStorageModePrivate];
    id<MTLBuffer> copy = [device newBufferWithLength:kBytes
                                             options:MTLResourceStorageModePrivate];
    id<MTLBuffer> result = [device newBufferWithLength:kBytes
                                               options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> clear = [cb blitCommandEncoder];
    [clear fillBuffer:copy range:NSMakeRange(0, kBytes) value:0];
    [clear endEncoding];
    constexpr uint32_t kSteps = 300;
    std::vector<id<MTLCommandBuffer>> committed;
    for (uint32_t i = 0; i < kSteps; ++i) {
      // copy -> texture (both stages) -> buffer -> copy.
      MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor new];
      pass.colorAttachments[0].texture = texture;
      pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
      pass.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> render =
          [cb renderCommandEncoderWithDescriptor:pass];
      [render setRenderPipelineState:draw];
      [render setVertexBuffer:copy offset:0 atIndex:0];
      [render setFragmentBuffer:copy offset:0 atIndex:0];
      [render drawPrimitives:MTLPrimitiveTypeTriangle
                 vertexStart:0
                 vertexCount:3];
      [render endEncoding];
      id<MTLComputeCommandEncoder> compute = [cb computeCommandEncoder];
      const uint32_t add = 1;
      [compute setBytes:&add length:4 atIndex:1];
      [compute setTexture:texture atIndex:0];
      [compute setBuffer:buffer offset:0 atIndex:0];
      [compute setComputePipelineState:step];
      [compute dispatchThreads:MTLSizeMake(256, 256, 1)
          threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
      [compute endEncoding];
      if (i % 7 == 3) {
        [cb commit];
        committed.push_back(cb);
        cb = [queue commandBuffer];
      }
      id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
      [blit copyFromBuffer:buffer
               sourceOffset:0
                   toBuffer:copy
          destinationOffset:0
                       size:kBytes];
      [blit endEncoding];
    }
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromBuffer:copy
             sourceOffset:0
                 toBuffer:result
        destinationOffset:0
                     size:kBytes];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    CHECK(cb.status == MTLCommandBufferStatusCompleted);
    // Reported in order.
    for (id<MTLCommandBuffer> earlier : committed) {
      CHECK(earlier.status == MTLCommandBufferStatusCompleted);
    }
    const auto* values = static_cast<const uint32_t*>(result.contents);
    uint32_t wrong = 0;
    for (uint32_t i = 0; i < 256 * 256; ++i) {
      wrong += values[i] != kSteps * 2;
    }
    INFO("first value " << values[0]);
    CHECK(wrong == 0);
  }
}

// A slow stage writes a buffer and the next encoder reads it, for every pair of
// stages. Only the wait between those two stages gives the right values.
TEST_CASE("Metal 4 every stage waits for every other", "[metal][metal4]") {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device || !Metal4Supported(device)) {
      WARN("Metal 4 not supported on this device");
      return;
    }
    id<MTLCommandQueue> queue = NewMetal4Queue(device);
    REQUIRE(queue != nil);
    NSError* error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:@R"MSL(
#include <metal_stdlib>
using namespace metal;
struct Args { uint value; uint loops; };
// The input plus the value, after enough work to overlap with what follows.
static void Work(device const uint* from, device uint* to, constant Args& args,
                 uint at) {
  uint noise = at;
  for (uint i = 0; i < args.loops; ++i) {
    noise = noise * 1664525u + 1013904223u;
  }
  // Never true for the numbers above, which the compiler cannot know.
  to[at] = from[at] + args.value + (noise == 12345u && args.loops == 1u);
}
kernel void compute(device const uint* from [[buffer(0)]],
                    device uint* to [[buffer(1)]],
                    constant Args& args [[buffer(2)]],
                    uint at [[thread_position_in_grid]]) {
  Work(from, to, args, at);
}
vertex void geometry(device const uint* from [[buffer(0)]],
                     device uint* to [[buffer(1)]],
                     constant Args& args [[buffer(2)]],
                     uint at [[vertex_id]]) {
  Work(from, to, args, at);
}
vertex float4 cover(uint id [[vertex_id]]) {
  return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
}
fragment float4 pixels(float4 position [[position]],
                       device const uint* from [[buffer(0)]],
                       device uint* to [[buffer(1)]],
                       constant Args& args [[buffer(2)]]) {
  const uint2 at = uint2(position.xy);
  Work(from, to, args, at.y * 256u + at.x);
  return 0;
}
)MSL"
                                                  options:nil
                                                    error:&error];
    INFO((error ? error.localizedDescription.UTF8String : ""));
    REQUIRE(library != nil);
    id<MTLComputePipelineState> compute = NewComputePipeline(
        device, [library newFunctionWithName:@"compute"], &error);
    REQUIRE(compute != nil);
    MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = [library newFunctionWithName:@"cover"];
    desc.fragmentFunction = [library newFunctionWithName:@"pixels"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pixels =
        [device newRenderPipelineStateWithDescriptor:desc error:&error];
    REQUIRE(pixels != nil);
    desc.vertexFunction = [library newFunctionWithName:@"geometry"];
    desc.fragmentFunction = nil;
    desc.rasterizationEnabled = NO;
    id<MTLRenderPipelineState> geometry =
        [device newRenderPipelineStateWithDescriptor:desc error:&error];
    REQUIRE(geometry != nil);
    MTLTextureDescriptor* texture_desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                     width:256
                                    height:256
                                 mipmapped:NO];
    texture_desc.usage = MTLTextureUsageRenderTarget;
    texture_desc.storageMode = MTLStorageModePrivate;
    // One for each side, so that the targets themselves need no wait.
    id<MTLTexture> targets[2] = {[device newTextureWithDescriptor:texture_desc],
                                 [device newTextureWithDescriptor:texture_desc]};
    constexpr uint32_t kCount = 256 * 256;
    constexpr uint32_t kBytes = kCount * 4;
    constexpr uint32_t kRounds = 12;
    auto new_buffer = [&](uint32_t length, MTLResourceOptions options) {
      return [device newBufferWithLength:length options:options];
    };
    id<MTLBuffer> zero = new_buffer(kBytes, MTLResourceStorageModeShared);
    id<MTLBuffer> middle = new_buffer(kBytes, MTLResourceStorageModePrivate);
    id<MTLBuffer> last = new_buffer(kBytes, MTLResourceStorageModePrivate);
    id<MTLBuffer> result =
        new_buffer(kBytes * kRounds, MTLResourceStorageModeShared);
    for (uint32_t before = 0; before < kMetal4Stages; ++before) {
      for (uint32_t after = 0; after < kMetal4Stages; ++after) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        auto work = [&](uint32_t stage, id<MTLBuffer> from, id<MTLBuffer> to,
                        uint32_t value, uint32_t loops, id<MTLTexture> target) {
          const uint32_t args[2] = {value, loops};
          if (stage == kMetal4Compute) {
            id<MTLComputeCommandEncoder> encoder = [cb computeCommandEncoder];
            [encoder setComputePipelineState:compute];
            [encoder setBuffer:from offset:0 atIndex:0];
            [encoder setBuffer:to offset:0 atIndex:1];
            [encoder setBytes:args length:sizeof(args) atIndex:2];
            [encoder dispatchThreads:MTLSizeMake(kCount, 1, 1)
                threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [encoder endEncoding];
            return;
          }
          const bool is_geometry = stage == kMetal4Geometry;
          MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor new];
          pass.colorAttachments[0].texture = target;
          pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
          pass.colorAttachments[0].storeAction = MTLStoreActionStore;
          id<MTLRenderCommandEncoder> encoder =
              [cb renderCommandEncoderWithDescriptor:pass];
          const MTLRenderStages stages =
              is_geometry ? MTLRenderStageVertex : MTLRenderStageFragment;
          [encoder useResource:from usage:MTLResourceUsageRead stages:stages];
          [encoder useResource:to usage:MTLResourceUsageWrite stages:stages];
          if (is_geometry) {
            [encoder setRenderPipelineState:geometry];
            [encoder setVertexBuffer:from offset:0 atIndex:0];
            [encoder setVertexBuffer:to offset:0 atIndex:1];
            [encoder setVertexBytes:args length:sizeof(args) atIndex:2];
            [encoder drawPrimitives:MTLPrimitiveTypePoint
                        vertexStart:0
                        vertexCount:kCount];
          } else {
            [encoder setRenderPipelineState:pixels];
            [encoder setFragmentBuffer:from offset:0 atIndex:0];
            [encoder setFragmentBuffer:to offset:0 atIndex:1];
            [encoder setFragmentBytes:args length:sizeof(args) atIndex:2];
            [encoder drawPrimitives:MTLPrimitiveTypeTriangle
                        vertexStart:0
                        vertexCount:3];
          }
          [encoder endEncoding];
        };
        for (uint32_t round = 0; round < kRounds; ++round) {
          work(before, zero, middle, round + 1, 3000, targets[0]);
          work(after, middle, last, 100, 1, targets[1]);
          id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
          [blit copyFromBuffer:last
                   sourceOffset:0
                       toBuffer:result
              destinationOffset:round * kBytes
                           size:kBytes];
          [blit endEncoding];
        }
        [cb commit];
        [cb waitUntilCompleted];
        CHECK(cb.status == MTLCommandBufferStatusCompleted);
        const auto* values = static_cast<const uint32_t*>(result.contents);
        uint32_t wrong = 0;
        for (uint32_t i = 0; i < kCount * kRounds; ++i) {
          wrong += values[i] != i / kCount + 101;
        }
        INFO("stage " << after << " after stage " << before);
        CHECK(wrong == 0);
      }
    }
  }
}
