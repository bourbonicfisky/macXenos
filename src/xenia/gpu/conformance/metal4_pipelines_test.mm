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
#include <unistd.h>

#include <atomic>
#include <filesystem>
#include <string>
#include <thread>
#include <vector>

#include "xenia/base/cvar.h"
#include "xenia/gpu/metal/metal4_pipelines.h"
#include "xenia/gpu/metal/metal_shader_build_census.h"
#include "xenia/ui/metal/metal4_queue.h"

DECLARE_bool(metal4);

using namespace xe::gpu::metal;

// Games go on compiling while a save writes out what is there. Metal crashes
// if both work on one archive.
TEST_CASE("Metal 4 pipelines compile while others are saved",
          "[metal][metal4]") {
  @autoreleasepool {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device || !xe::ui::metal::Metal4Supported(device)) {
      WARN("Metal 4 not supported on this device");
      return;
    }
    const bool metal4 = cvars::metal4;
    cvars::metal4 = true;
    std::unique_ptr<Metal4Pipelines> pipelines =
        Metal4Pipelines::Create((__bridge void*)device);
    cvars::metal4 = metal4;
    REQUIRE(pipelines);
    const std::filesystem::path dir =
        std::filesystem::temp_directory_path() /
        ("xe_metal4_pipelines_test_" + std::to_string(getpid()));
    std::filesystem::remove_all(dir);

    constexpr uint32_t kThreads = 6, kEach = 40;
    // Constants of their own in every shader and run, so that nothing comes
    // from Metal's cache of compiled shaders.
    const uint32_t seed = arc4random();
    std::vector<id<MTLLibrary>> libraries(kThreads * kEach);
    for (uint32_t i = 0; i < libraries.size(); ++i) {
      NSString* source = [NSString
          stringWithFormat:
              @"#include <metal_stdlib>\nusing namespace metal;\n"
               "vertex float4 v(uint i [[vertex_id]]) {\n"
               "  return float4(float(i ^ %uu), %u.0, 0.0, 1.0);\n}\n"
               "fragment float4 f(float4 p [[position]]) {\n"
               "  return sin(p * %u.0) + float4(as_type<float>(%uu));\n}\n",
              seed + i, i, i, (seed ^ i) & 0x3FFFFFFF];
      libraries[i] = [device newLibraryWithSource:source options:nil error:nil];
      REQUIRE(libraries[i]);
    }
    auto build = [&](uint32_t i) {
      @autoreleasepool {
        MTLRenderPipelineDescriptor* desc =
            [[MTLRenderPipelineDescriptor alloc] init];
        desc.vertexFunction = [libraries[i] newFunctionWithName:@"v"];
        desc.fragmentFunction = [libraries[i] newFunctionWithName:@"f"];
        desc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id state = (__bridge_transfer id)pipelines->NewState(
            (__bridge void*)desc, (__bridge void*)libraries[i],
            (__bridge void*)libraries[i], i + 1);
        return state != nil;
      }
    };

    pipelines->OpenArchive(dir, true);
    std::atomic<uint32_t> built{0}, running{kThreads};
    std::vector<std::thread> threads;
    for (uint32_t t = 0; t < kThreads; ++t) {
      threads.emplace_back([&, t] {
        for (uint32_t i = 0; i < kEach; ++i) {
          built += build(t * kEach + i);
        }
        --running;
      });
    }
    while (running) {
      pipelines->SaveArchive(true);
    }
    for (std::thread& thread : threads) {
      thread.join();
    }
    CHECK(built == libraries.size());
    pipelines->CloseArchive();

    // Each of them is in one of the files.
    pipelines->OpenArchive(dir, false);
    std::atomic<uint64_t>& hits = GetMetalShaderBuildCensus().archive_hits;
    const uint64_t before = hits;
    for (uint32_t i = 0; i < libraries.size(); ++i) {
      CHECK(build(i));
    }
    CHECK(hits - before == libraries.size());
    pipelines->CloseArchive();
    std::filesystem::remove_all(dir);
  }
}
