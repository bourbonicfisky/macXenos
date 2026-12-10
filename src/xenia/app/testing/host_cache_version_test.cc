/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>

#include "third_party/catch/include/catch.hpp"
#include "xenia/app/host_cache_version.h"

namespace xe {
namespace app {
namespace test {

namespace fs = std::filesystem;
using Action = HostCacheVersionResult::Action;

namespace {

struct Scratch {
  fs::path root;
  Scratch() {
    static int counter = 0;
    root = fs::temp_directory_path() /
           ("xe_host_cache_version_test_" + std::to_string(getpid()) + "_" +
            std::to_string(counter++));
    fs::remove_all(root);
    fs::create_directories(root);
  }
  ~Scratch() {
    std::error_code ec;
    fs::remove_all(root, ec);
  }
};

void Write(const fs::path& path, const std::string& contents) {
  fs::create_directories(path.parent_path());
  std::ofstream(path, std::ios::binary) << contents;
}

std::string Read(const fs::path& path) {
  std::ifstream in(path, std::ios::binary);
  std::stringstream buffer;
  buffer << in.rdbuf();
  return buffer.str();
}

// A cache_host as a previous build left it.
void PopulateCache(const fs::path& root) {
  Write(root / "metal" / "545408A7" / "metallib" / "09A9998CE541DFE4.metallib",
        std::string(100, 'm'));
  Write(root / "metal" / "545408A7" / ".lock", "");
  Write(root / "metal" / "dxil" / "AB.dxil", std::string(10, 'd'));
  Write(root / "shaders" / "local" / "545408A7.metal.bin", "local");
  Write(root / "shaders" / "shareable" / "545408A7.xsh", "ucode");
  Write(root / "modules" / "sha" / "executable_addr_flags.bin", "flags");
  Write(root / "kinect_depth_frame_00300.raw", "raw");
}

const std::string kOld = HostCacheVersionStamp("1.2", "aaaa");
const std::string kNew = HostCacheVersionStamp("1.2.1", "bbbb");

}  // namespace

TEST_CASE("The stamp names the version and the commit", "[host_cache]") {
  CHECK(HostCacheVersionStamp("1.2.1", "e70e9105") == "1.2.1 e70e9105");
  CHECK(HostCacheVersionStamp("1.2.1", "a") !=
        HostCacheVersionStamp("1.2.1", "b"));
}

TEST_CASE("An upgrade deletes only the build-specific caches",
          "[host_cache]") {
  Scratch s;
  PopulateCache(s.root);
  Write(s.root / kHostCacheVersionFileName, kOld + "\n");

  const HostCacheVersionResult result =
      ReconcileHostCacheVersion(s.root, kNew);
  CHECK(result.action == Action::kCleared);
  CHECK(result.previous_stamp == kOld);
  CHECK(result.bytes_removed == 100 + 10 + 5);
  CHECK_FALSE(fs::exists(s.root / "metal"));
  CHECK_FALSE(fs::exists(s.root / "shaders" / "local"));
  // The recompile source and everything unrelated stay.
  CHECK(Read(s.root / "shaders" / "shareable" / "545408A7.xsh") == "ucode");
  CHECK(fs::exists(s.root / "modules" / "sha" / "executable_addr_flags.bin"));
  CHECK(fs::exists(s.root / "kinect_depth_frame_00300.raw"));
  CHECK(Read(s.root / kHostCacheVersionFileName) == kNew + "\n");
}

TEST_CASE("Caches from before stamps existed are treated as another build",
          "[host_cache]") {
  Scratch s;
  PopulateCache(s.root);
  const HostCacheVersionResult result =
      ReconcileHostCacheVersion(s.root, kNew);
  CHECK(result.action == Action::kCleared);
  CHECK(result.previous_stamp.empty());
  CHECK_FALSE(fs::exists(s.root / "metal"));
}

TEST_CASE("The same build keeps its caches", "[host_cache]") {
  Scratch s;
  PopulateCache(s.root);
  Write(s.root / kHostCacheVersionFileName, kNew + "\n");
  const HostCacheVersionResult result =
      ReconcileHostCacheVersion(s.root, kNew);
  CHECK(result.action == Action::kCurrent);
  CHECK(fs::exists(s.root / "metal" / "545408A7" / "metallib"));
  CHECK(result.bytes_removed == 0);
}

TEST_CASE("A fresh cache folder is stamped", "[host_cache]") {
  Scratch s;
  const fs::path root = s.root / "cache_host";
  const HostCacheVersionResult result = ReconcileHostCacheVersion(root, kNew);
  CHECK(result.action == Action::kStamped);
  CHECK(Read(root / kHostCacheVersionFileName) == kNew + "\n");
}

TEST_CASE("A cache another instance holds is left alone", "[host_cache]") {
  Scratch s;
  PopulateCache(s.root);
  Write(s.root / kHostCacheVersionFileName, kOld + "\n");
  const fs::path lock = s.root / "metal" / "545408A7" / ".lock";
  // flock locks belong to the open file description, so a second open in
  // this process contends with it just as another process would.
  int fd = open(lock.c_str(), O_RDWR);
  REQUIRE(fd >= 0);
  REQUIRE(flock(fd, LOCK_EX | LOCK_NB) == 0);

  HostCacheVersionResult result = ReconcileHostCacheVersion(s.root, kNew);
  CHECK(result.action == Action::kDeferredInUse);
  CHECK(fs::exists(s.root / "metal" / "545408A7" / "metallib"));
  CHECK(fs::exists(s.root / "shaders" / "local"));
  CHECK(Read(s.root / kHostCacheVersionFileName) == kOld + "\n");

  flock(fd, LOCK_UN);
  close(fd);
  // Once the other instance is gone, the next launch clears.
  result = ReconcileHostCacheVersion(s.root, kNew);
  CHECK(result.action == Action::kCleared);
  CHECK_FALSE(fs::exists(s.root / "metal"));
}

}  // namespace test
}  // namespace app
}  // namespace xe
