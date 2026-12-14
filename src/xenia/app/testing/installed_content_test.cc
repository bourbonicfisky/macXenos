/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/app/installed_content.h"

#include <atomic>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/vfs/devices/stfs_xbox.h"

namespace xe {
namespace app {
namespace {

namespace fs = std::filesystem;

struct TempDir {
  fs::path path;
  TempDir() {
    static std::atomic<uint32_t> counter{0};
    path = fs::temp_directory_path() /
           ("xe_installed_content_test_" + std::to_string(counter++));
    fs::remove_all(path);
    fs::create_directories(path);
  }
  ~TempDir() {
    std::error_code ec;
    fs::remove_all(path, ec);
  }
};

void WriteBytes(const fs::path& file_path, const std::string& data) {
  fs::create_directories(file_path.parent_path());
  std::ofstream out(file_path, std::ios::binary | std::ios::trunc);
  out.write(data.data(), std::streamsize(data.size()));
}

void WriteFakeHeader(const fs::path& header_path,
                     XContentType content_type,
                     uint32_t title_id,
                     const std::u16string& display_name,
                     const std::u16string& title_name,
                     bool include_png_icon = false) {
  vfs::XContentContainerHeader header{};
  header.content_header.magic = vfs::XContentPackageType::kLive;
  header.content_header.header_size = sizeof(vfs::XContentContainerHeader);
  header.content_metadata.content_type = content_type;
  header.content_metadata.metadata_version = 2;
  header.content_metadata.execution_info.title_id = title_id;
  header.content_metadata.set_display_name(XLanguage::kEnglish, display_name);
  header.content_metadata.set_title_name(title_name);
  if (include_png_icon) {
    static constexpr uint8_t kPng[8] = {0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A};
    std::memcpy(header.content_metadata.title_thumbnail, kPng, sizeof(kPng));
    header.content_metadata.title_thumbnail_size = sizeof(kPng);
  }
  fs::create_directories(header_path.parent_path());
  std::ofstream out(header_path, std::ios::binary | std::ios::trunc);
  out.write(reinterpret_cast<const char*>(&header), sizeof(header));
}

TEST_CASE("ScanInstalledContent finds DLC and Title Updates and reads headers",
          "[installed_content]") {
  TempDir tmp;
  const fs::path root = tmp.path / "content";

  // Extracted DLC with companion header and PNG icon.
  WriteBytes(root / "0000000000000000" / "4d5309c9" / "00000002" /
                 "DLC_RALLY_PACK" / "data.bin",
             std::string(2048, 'A'));
  WriteFakeHeader(root / "0000000000000000" / "4d5309c9" / "Headers" /
                      "00000002" / "DLC_RALLY_PACK",
                  XContentType::kMarketplaceContent, 0x4D5309C9,
                  u"Rally Expansion Pack", u"Forza Horizon",
                  /*include_png_icon=*/true);

  // Extracted Title Update without header (falls back to folder name).
  WriteBytes(root / "0000000000000000" / "4D5309C9" / "000B0000" /
                 "TU_4D5309C9_04" / "default.xexp",
             std::string(512, 'B'));

  // Raw single-file DLC package (header embedded in the file itself).
  WriteFakeHeader(root / "0000000000000000" / "45410912" / "00000002" /
                      "RAW_DLC_FILE",
                  XContentType::kMarketplaceContent, 0x45410912,
                  u"Peer Review", u"Portal 2");

  // Saved game (00000001) and hidden files must be ignored.
  WriteBytes(root / "E030000012345678" / "4D5309C9" / "00000001" /
                 "save0" / "save.dat",
             "ignored");
  WriteBytes(root / "0000000000000000" / "4D5309C9" / "00000002" / ".DS_Store",
             "ignored");

  const auto items = ScanInstalledContent(root);
  REQUIRE(items.size() == 3u);

  // Sorted by title_id (45410912 before 4D5309C9), then DLC before TU.
  CHECK(items[0].title_id == 0x45410912u);
  CHECK(items[0].title_id_hex == "45410912");
  CHECK(items[0].kind == InstalledContentKind::kDlc);
  CHECK(items[0].name == "Peer Review");
  CHECK(items[0].title_name == "Portal 2");
  CHECK(items[0].bytes == sizeof(vfs::XContentContainerHeader));
  CHECK(items[0].header_path.empty());

  CHECK(items[1].title_id == 0x4D5309C9u);
  CHECK(items[1].kind == InstalledContentKind::kDlc);
  CHECK(items[1].content_type_hex == "00000002");
  CHECK(items[1].name == "Rally Expansion Pack");
  CHECK(items[1].title_name == "Forza Horizon");
  CHECK(items[1].bytes == 2048u + sizeof(vfs::XContentContainerHeader));
  CHECK(items[1].title_icon.size() == 8u);

  CHECK(items[2].title_id == 0x4D5309C9u);
  CHECK(items[2].kind == InstalledContentKind::kTitleUpdate);
  CHECK(items[2].content_type_hex == "000B0000");
  CHECK(items[2].name == "TU_4D5309C9_04");
  CHECK(items[2].bytes == 512u);
}

TEST_CASE("ResolveInstalledContentPath rejects traversal and non-DLC types",
          "[installed_content]") {
  TempDir tmp;
  const fs::path root = tmp.path / "content";
  WriteBytes(root / "0000000000000000" / "4D5309C9" / "00000001" / "save0",
             "save");
  WriteBytes(root / "0000000000000000" / "4D5309C9" / "00000002" / "pack1" /
                 "a.bin",
             "dlc");

  CHECK(!ResolveInstalledContentPath(
             root, {"0000000000000000", "4D5309C9", "00000001", "save0"})
             .has_value());
  CHECK(!ResolveInstalledContentPath(
             root, {"0000000000000000", "4D5309C9", "00000002", "../00000001"})
             .has_value());
  CHECK(!ResolveInstalledContentPath(
             root, {"0000000000000000", "4D5309C9", "00000002", "pack1/a.bin"})
             .has_value());
  CHECK(!ResolveInstalledContentPath(
             root, {"../etc", "4D5309C9", "00000002", "pack1"})
             .has_value());

  const auto resolved = ResolveInstalledContentPath(
      root, {"0000000000000000", "4D5309C9", "00000002", "pack1"});
  REQUIRE(resolved.has_value());
  CHECK(*resolved == root / "0000000000000000" / "4D5309C9" / "00000002" /
                         "pack1");
}

TEST_CASE("DeleteInstalledContent removes payload, header, and empty parents",
          "[installed_content]") {
  TempDir tmp;
  const fs::path root = tmp.path / "content";
  const fs::path data_dir =
      root / "0000000000000000" / "4D5309C9" / "00000002" / "PACK_A";
  const fs::path header_file =
      root / "0000000000000000" / "4D5309C9" / "Headers" / "00000002" / "PACK_A";
  WriteBytes(data_dir / "file.bin", "payload");
  WriteFakeHeader(header_file, XContentType::kMarketplaceContent, 0x4D5309C9,
                  u"Pack A", u"Forza Horizon");

  std::string err;
  REQUIRE(DeleteInstalledContent(
      root, {"0000000000000000", "4D5309C9", "00000002", "PACK_A"}, &err));
  CHECK(err.empty());
  CHECK(!fs::exists(data_dir));
  CHECK(!fs::exists(header_file));
  // Empty parent directories inside the title folder were cleaned up, while
  // the XUID folder stays intact.
  CHECK(!fs::exists(root / "0000000000000000" / "4D5309C9"));
  CHECK(fs::exists(root / "0000000000000000"));
  CHECK(ScanInstalledContent(root).empty());
}

}  // namespace
}  // namespace app
}  // namespace xe
