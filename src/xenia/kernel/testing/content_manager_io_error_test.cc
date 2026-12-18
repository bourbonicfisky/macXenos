/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/xam/content_manager.h"

#include <sys/stat.h>
#include <unistd.h>

#include <cstdint>
#include <filesystem>

#include "third_party/catch/include/catch.hpp"
#include "xenia/base/filesystem.h"

namespace xe::kernel::xam {

namespace {

struct TempDirGuard {
  std::filesystem::path root;
  explicit TempDirGuard(const char* tag) {
    root = std::filesystem::temp_directory_path() /
           ("xenia_cm_test_" + std::string(tag) + "_" +
            std::to_string(getpid()));
    std::error_code ec;
    std::filesystem::remove_all(root, ec);
    std::filesystem::create_directories(root, ec);
  }
  ~TempDirGuard() {
    std::error_code ec;
    for (auto& entry :
         std::filesystem::recursive_directory_iterator(root, ec)) {
      chmod(entry.path().c_str(), 0700);
    }
    chmod(root.c_str(), 0700);
    std::filesystem::remove_all(root, ec);
  }
};

XCONTENT_AGGREGATE_DATA MakeSaveData(uint64_t xuid, uint32_t title_id,
                                     const char* name) {
  XCONTENT_AGGREGATE_DATA data = {};
  data.device_id = 1;
  data.content_type = XContentType::kSavedGame;
  data.title_id = title_id;
  data.xuid = xuid;
  data.set_file_name(name);
  data.set_display_name(u"Test Save");
  return data;
}

}  // namespace

TEST_CASE("ContentManager handles unwritable and unreadable header files safely",
          "[kernel][content_manager]") {
  TempDirGuard tmp("header_io");
  const std::filesystem::path content_root = tmp.root / "content";
  const std::filesystem::path save_root = tmp.root / "saves";
  std::filesystem::create_directories(content_root);
  std::filesystem::create_directories(save_root);

  ContentManager cm(nullptr, content_root, save_root);
  const uint64_t xuid = 0xE0300000463AB953ULL;
  const uint32_t title_id = 0x5553083Bu;
  XCONTENT_AGGREGATE_DATA data = MakeSaveData(xuid, title_id, "SAVEGAME1");

  SECTION("Writable save directory round-trips header cleanly") {
    REQUIRE(cm.WriteContentHeaderFile(xuid, data) == X_STATUS_SUCCESS);

    XCONTENT_AGGREGATE_DATA read_back = {};
    REQUIRE(cm.ReadContentHeaderFile("SAVEGAME1", xuid, title_id,
                                     XContentType::kSavedGame,
                                     read_back) == X_STATUS_SUCCESS);
    REQUIRE(read_back.file_name() == "SAVEGAME1");
    REQUIRE(read_back.title_id == title_id);
  }

  SECTION("Read-only existing header file returns access denied instead of null deref") {
    REQUIRE(cm.WriteContentHeaderFile(xuid, data) == X_STATUS_SUCCESS);
    const auto header_path = save_root / "E0300000463AB953" / "5553083B" /
                             "Headers" / "00000001" / "SAVEGAME1.header";
    REQUIRE(std::filesystem::exists(header_path));
    REQUIRE(chmod(header_path.c_str(), 0444) == 0);

    // Must return an error cleanly rather than crashing on fwrite(nullptr).
    REQUIRE(cm.WriteContentHeaderFile(xuid, data) == X_STATUS_ACCESS_DENIED);

    // Unreadable header file must also fail cleanly on read.
    REQUIRE(chmod(header_path.c_str(), 0000) == 0);
    XCONTENT_AGGREGATE_DATA read_back = {};
    REQUIRE(cm.ReadContentHeaderFile("SAVEGAME1", xuid, title_id,
                                     XContentType::kSavedGame,
                                     read_back) == X_STATUS_ACCESS_DENIED);
    chmod(header_path.c_str(), 0644);
  }

  SECTION("Blocked parent path returns access denied without throwing") {
    // Create a regular file where the XUID directory would go so
    // create_directories fails with ENOTDIR/EEXIST.
    const auto blocker = save_root / "E0300000463AB953";
    REQUIRE(xe::filesystem::CreateEmptyFile(blocker));

    REQUIRE(cm.WriteContentHeaderFile(xuid, data) == X_STATUS_ACCESS_DENIED);
  }
}

}  // namespace xe::kernel::xam
