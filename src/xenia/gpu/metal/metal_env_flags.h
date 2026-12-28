/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_ENV_FLAGS_H_
#define XENIA_GPU_METAL_METAL_ENV_FLAGS_H_

#include <cstdint>
#include <cstdlib>
#include <cstring>

#include "xenia/gpu/metal/metal_edram_authority.h"

namespace xe {
namespace gpu {
namespace metal {

// Process-lifetime cache of XE_METAL_* environment switches referenced across
// multiple Metal translation units or call sites. Parsed once on first use so
// every consumer agrees on the same contract and hot loops never call getenv().
struct MetalEnvFlags {
  bool sync_wait = false;

  bool untile_timing = false;
  int64_t draw_trace = -1;
  uint64_t upload_watch = 0;
};

inline const MetalEnvFlags& GetMetalEnvFlags() {
  static const MetalEnvFlags kFlags = []() {
    auto is_set = [](const char* name) { return std::getenv(name) != nullptr; };

    MetalEnvFlags f;
    f.sync_wait = is_set("XE_METAL_SYNC_WAIT");
    f.untile_timing = is_set("XE_METAL_UNTILE_TIMING");
    if (const char* v = std::getenv("XE_METAL_DRAW_TRACE")) {
      f.draw_trace = std::strtoll(v, nullptr, 10);
    }
    if (const char* v = std::getenv("XE_METAL_UPLOAD_WATCH")) {
      f.upload_watch = std::strtoull(v, nullptr, 16);
    }
    return f;
  }();
  return kFlags;
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_ENV_FLAGS_H_
