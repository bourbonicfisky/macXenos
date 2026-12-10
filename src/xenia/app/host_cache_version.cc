/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/app/host_cache_version.h"

#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

#include <fstream>

#include "third_party/fmt/include/fmt/format.h"

namespace xe {
namespace app {

namespace {

namespace fs = std::filesystem;

// The build-specific folders, relative to the cache root.
const fs::path kMetalFolder = "metal";
const fs::path kShaderLocalFolder = fs::path("shaders") / "local";

constexpr char kLockName[] = ".lock";

std::string ReadStamp(const fs::path& path) {
  std::ifstream in(path, std::ios::binary);
  if (!in) {
    return std::string();
  }
  std::string line;
  std::getline(in, line);
  while (!line.empty() && (line.back() == '\r' || line.back() == ' ' ||
                           line.back() == '\t')) {
    line.pop_back();
  }
  return line;
}

// Written through a temporary name, so an interrupted write never leaves a
// stamp that names this build over caches it did not clear.
bool WriteStamp(const fs::path& path, const std::string& stamp,
                std::string* error) {
  fs::path partial = path;
  partial += ".writing";
  {
    std::ofstream out(partial, std::ios::binary | std::ios::trunc);
    out << stamp << '\n';
    out.flush();
    if (!out) {
      *error = fmt::format("Could not write {}", partial.string());
      return false;
    }
  }
  std::error_code ec;
  fs::rename(partial, path, ec);
  if (ec) {
    *error = fmt::format("Could not rename {} to {}: {}", partial.string(),
                         path.string(), ec.message());
    fs::remove(partial, ec);
    return false;
  }
  return true;
}

// Whether another process holds `lock_path` (flock is advisory, so this sees
// exactly the instances that take it: our own).
bool LockHeld(const fs::path& lock_path) {
  int fd = open(lock_path.c_str(), O_RDONLY);
  if (fd < 0) {
    return false;
  }
  const bool held = flock(fd, LOCK_EX | LOCK_NB) != 0;
  if (!held) {
    flock(fd, LOCK_UN);
  }
  close(fd);
  return held;
}

// metal/<title>/.lock and metal/dxil/.lock: one level below metal/.
bool MetalCacheInUse(const fs::path& metal_root) {
  std::error_code ec;
  if (!fs::is_directory(metal_root, ec)) {
    return false;
  }
  for (fs::directory_iterator it(metal_root, ec), end; !ec && it != end;
       it.increment(ec)) {
    if (it->is_directory(ec) && LockHeld(it->path() / kLockName)) {
      return true;
    }
  }
  return false;
}

uint64_t FolderBytes(const fs::path& root) {
  uint64_t bytes = 0;
  std::error_code ec;
  for (fs::recursive_directory_iterator
           it(root, fs::directory_options::skip_permission_denied, ec),
       end;
       !ec && it != end; it.increment(ec)) {
    std::error_code size_ec;
    if (it->is_regular_file(size_ec)) {
      const uintmax_t size = it->file_size(size_ec);
      if (!size_ec) {
        bytes += size;
      }
    }
  }
  return bytes;
}

}  // namespace

std::string HostCacheVersionStamp(const char* version, const char* commit) {
  return fmt::format("{} {}", version ? version : "",
                     commit ? commit : "");
}

HostCacheVersionResult ReconcileHostCacheVersion(const fs::path& cache_root,
                                                 const std::string& stamp) {
  using Action = HostCacheVersionResult::Action;
  HostCacheVersionResult result;
  if (cache_root.empty() || stamp.empty()) {
    result.action = Action::kFailed;
    result.failures.push_back("No cache folder or build stamp");
    return result;
  }
  const fs::path stamp_path = cache_root / kHostCacheVersionFileName;
  result.previous_stamp = ReadStamp(stamp_path);
  if (result.previous_stamp == stamp) {
    result.action = Action::kCurrent;
    return result;
  }

  const fs::path metal_root = cache_root / kMetalFolder;
  const fs::path shader_local_root = cache_root / kShaderLocalFolder;
  std::error_code ec;
  const bool has_metal = fs::exists(metal_root, ec);
  const bool has_shader_local = fs::exists(shader_local_root, ec);

  if (has_metal && MetalCacheInUse(metal_root)) {
    result.action = Action::kDeferredInUse;
    return result;
  }

  for (const fs::path& folder : {metal_root, shader_local_root}) {
    if (!fs::exists(folder, ec)) {
      continue;
    }
    const uint64_t bytes = FolderBytes(folder);
    std::error_code remove_ec;
    fs::remove_all(folder, remove_ec);
    if (remove_ec) {
      result.failures.push_back(fmt::format("Could not delete {}: {}",
                                            folder.string(),
                                            remove_ec.message()));
    } else {
      result.bytes_removed += bytes;
    }
  }
  if (!result.failures.empty()) {
    result.action = Action::kFailed;
    return result;
  }

  fs::create_directories(cache_root, ec);
  std::string error;
  if (!WriteStamp(stamp_path, stamp, &error)) {
    result.failures.push_back(error);
    result.action = Action::kFailed;
    return result;
  }
  result.action =
      (has_metal || has_shader_local) ? Action::kCleared : Action::kStamped;
  return result;
}

}  // namespace app
}  // namespace xe
