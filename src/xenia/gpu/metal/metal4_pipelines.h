/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL4_PIPELINES_H_
#define XENIA_GPU_METAL_METAL4_PIPELINES_H_

#include <cstdint>
#include <filesystem>
#include <memory>

namespace xe {
namespace gpu {
namespace metal {

// Builds the guest draw pipelines of the Metal 4 renderer with Metal's
// MTL4Compiler, and keeps them on disk.
//
// It does not use flexible pipelines (one compile of a shader pair, closed for
// each blending and format): vertices land up to a pixel apart from those of
// pipelines compiled in full, such as depth-only ones, and it saves few
// compiles. docs/dev/metal4_experiment.md has the numbers.
class Metal4Pipelines {
 public:
  // Null where the Metal 4 renderer is off or unsupported.
  static std::unique_ptr<Metal4Pipelines> Create(void* device);
  virtual ~Metal4Pipelines() = default;

  // A retained id<MTLRenderPipelineState> for the MTLRenderPipelineDescriptor,
  // whose functions come from the two id<MTLLibrary> (the pixel shader's may
  // be null), or null. `key` names the pipeline across sessions. Any thread.
  virtual void* NewState(void* descriptor, void* vertex_library,
                         void* pixel_library, uint64_t key) = 0;

  // The compiled pipelines kept in `dir` from session to session. New ones are
  // captured by the thread that compiles them, and saved by a thread of its
  // own: some minutes after the last save, or, with `wait`, now. Open and
  // Close only while nothing else runs here. Without `add`, it is only read.
  virtual void OpenArchive(const std::filesystem::path& dir, bool add) = 0;
  virtual void SaveArchive(bool wait) = 0;
  virtual void CloseArchive() = 0;
};

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL4_PIPELINES_H_
