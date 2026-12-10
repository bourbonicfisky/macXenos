/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APP_HOST_CACHE_VERSION_H_
#define XENIA_APP_HOST_CACHE_VERSION_H_

#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

namespace xe {
namespace app {

// The file in the host cache root that names the build which wrote the
// caches.
inline constexpr char kHostCacheVersionFileName[] = "cache_version.txt";

// The stamp for a build: the app version plus the full commit, so a rebuild
// of the same version from different code still counts as a new build.
std::string HostCacheVersionStamp(const char* version, const char* commit);

struct HostCacheVersionResult {
  enum class Action {
    // The caches were written by this build; nothing was done.
    kCurrent,
    // A new or empty cache root; the stamp was written.
    kStamped,
    // Another build wrote the caches (or no stamp existed); they were
    // deleted and the stamp was written.
    kCleared,
    // Another running instance holds part of the shader cache; nothing was
    // deleted and the stamp was left as it was, so the next launch tries
    // again.
    kDeferredInUse,
    // Deleting or stamping failed; the stamp was left as it was, so the next
    // launch tries again.
    kFailed,
  };
  Action action = Action::kCurrent;
  // The stamp found on disk ("" when there was none).
  std::string previous_stamp;
  uint64_t bytes_removed = 0;
  std::vector<std::string> failures;
};

// Deletes the build-specific host caches under `cache_root` when they were
// written by a different build than `stamp`, then records `stamp`.
//
// Deleted (derived from the emulator's own translation code, so a cache from
// another build may hold code this build would not produce):
//   metal/          compiled Metal shaders, pipeline archives, DXIL
//   shaders/local/  driver-specific pipeline caches
// Kept:
//   shaders/shareable/  the games' own shader code and pipeline descriptions,
//                       recorded as titles run; the new build recompiles from
//                       them at launch instead of mid-game
//   everything else (CPU module info, unrelated files)
//
// Never deletes while another process holds a cache lock (the per-title and
// DXIL store .lock files, flock'd by every running instance).
HostCacheVersionResult ReconcileHostCacheVersion(
    const std::filesystem::path& cache_root, const std::string& stamp);

}  // namespace app
}  // namespace xe

#endif  // XENIA_APP_HOST_CACHE_VERSION_H_
