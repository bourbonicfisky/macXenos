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

#include <chrono>
#include <thread>
#include <vector>

#include "xenia/ui/metal/metal4_queue.h"

using namespace xe::ui::metal;

// The command processor goes on with a command buffer, and commits it, while
// the encoder thread still encodes render passes that come earlier in it.
TEST_CASE("Metal 4 passes encoded late keep their place", "[metal][metal4]") {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device || !Metal4Supported(device)) {
      WARN("Metal 4 not supported on this device");
      return;
    }
    id<MTLCommandQueue> queue = NewMetal4Queue(device);
    REQUIRE(queue != nil);
    MTLTextureDescriptor* desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                     width:64
                                    height:64
                                 mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
    constexpr uint32_t kRounds = 40, kRuns = 3, kRow = 64 * 4;
    constexpr uint32_t kSize = kRow * 64;
    id<MTLBuffer> copies =
        [device newBufferWithLength:kSize * kRounds * kRuns
                            options:MTLResourceStorageModeShared];
    id<MTLBuffer> last = [device newBufferWithLength:kSize * kRounds
                                             options:MTLResourceStorageModeShared];
    std::vector<std::vector<id<MTLCommandBuffer>>> passes(kRounds);
    auto value = [](uint32_t round, uint32_t run) {
      return uint8_t(1 + round * kRuns + run);
    };
    auto encode = [&](uint32_t round) {
      for (uint32_t run = 0; run < kRuns; ++run) {
        // Two passes: the second one's color stays.
        for (uint32_t i = 0; i < 2; ++i) {
          MTLRenderPassDescriptor* pass =
              [MTLRenderPassDescriptor renderPassDescriptor];
          pass.colorAttachments[0].texture = texture;
          pass.colorAttachments[0].loadAction = MTLLoadActionClear;
          pass.colorAttachments[0].storeAction = MTLStoreActionStore;
          const double c = i ? value(round, run) / 255.0 : 1.0;
          pass.colorAttachments[0].clearColor = MTLClearColorMake(c, c, c, c);
          [[passes[round][run] renderCommandEncoderWithDescriptor:pass]
              endEncoding];
        }
        if (round % 8 == 0) {
          std::this_thread::sleep_for(std::chrono::milliseconds(3));
        }
        FinishMetal4Passes(passes[round][run]);
      }
    };
    std::vector<id<MTLCommandBuffer>> committed;
    for (uint32_t round = 0; round < kRounds; ++round) {
      id<MTLCommandBuffer> cb = [queue commandBuffer];
      for (uint32_t run = 0; run < kRuns; ++run) {
        passes[round].push_back(NewMetal4Passes(cb));
        REQUIRE(passes[round].back() != nil);
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:texture
                         sourceSlice:0
                         sourceLevel:0
                        sourceOrigin:MTLOriginMake(0, 0, 0)
                          sourceSize:MTLSizeMake(64, 64, 1)
                            toBuffer:copies
                   destinationOffset:kSize * (round * kRuns + run)
              destinationBytesPerRow:kRow
            destinationBytesPerImage:kSize];
        [blit endEncoding];
      }
      [cb commit];
      // Has no passes, but comes after those above.
      id<MTLCommandBuffer> next = [queue commandBuffer];
      id<MTLBlitCommandEncoder> blit = [next blitCommandEncoder];
      [blit copyFromBuffer:copies
               sourceOffset:kSize * (round * kRuns + kRuns - 1)
                   toBuffer:last
          destinationOffset:kSize * round
                       size:kSize];
      [blit endEncoding];
      [next commit];
      committed.push_back(cb);
      committed.push_back(next);
    }
    CHECK(committed[0].status == MTLCommandBufferStatusCommitted);
    std::thread encoder([&] {
      for (uint32_t round = 0; round < kRounds; ++round) {
        encode(round);
      }
    });
    for (id<MTLCommandBuffer> cb : committed) {
      [cb waitUntilCompleted];
      CHECK(cb.status == MTLCommandBufferStatusCompleted);
    }
    encoder.join();
    const auto* a = static_cast<const uint8_t*>(copies.contents);
    const auto* b = static_cast<const uint8_t*>(last.contents);
    uint32_t wrong = 0;
    for (uint32_t round = 0; round < kRounds; ++round) {
      for (uint32_t run = 0; run < kRuns; ++run) {
        wrong += a[kSize * (round * kRuns + run) + 777] != value(round, run);
      }
      wrong += b[kSize * round + 777] != value(round, kRuns - 1);
    }
    CHECK(wrong == 0);
    CHECK(NewMetal4Passes([[device newCommandQueue] commandBuffer]) == nil);
  }
}
