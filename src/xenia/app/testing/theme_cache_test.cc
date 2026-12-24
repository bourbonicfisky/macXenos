/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <unistd.h>
#include <atomic>
#include <chrono>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/app/game_art.h"
#include "xenia/app/theme_cache.h"

namespace xe {
namespace app {
namespace test {

namespace fs = std::filesystem;

namespace {

const std::vector<uint8_t> kJpeg = {0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3};

struct Scratch {
  fs::path root;
  Scratch() {
    static int counter = 0;
    root = fs::temp_directory_path() /
           ("xe_theme_cache_test_" + std::to_string(getpid()) + "_" +
            std::to_string(counter++));
    fs::remove_all(root);
    fs::create_directories(root);
  }
  ~Scratch() {
    std::error_code ec;
    fs::remove_all(root, ec);
  }
  fs::path Write(const std::string& name, const std::string& text) const {
    fs::create_directories((root / name).parent_path());
    std::ofstream(root / name, std::ios::binary) << text;
    return root / name;
  }
};

template <typename T>
bool Eventually(T done) {
  for (int i = 0; i < 1000 && !done(); ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(5));
  }
  return done();
}

}  // namespace

TEST_CASE("the theme cache keeps JPEGs by source", "[app][theme_cache]") {
  Scratch scratch;
  const ThemeCache cache(scratch.root);
  REQUIRE(cache.Url(ThemeCache::kX360db, "4D5307E6/box").empty());
  REQUIRE(cache.Store(ThemeCache::kX360db, "4D5307E6/box", kJpeg));
  REQUIRE(cache.Store(ThemeCache::kDiscArt, "4D5307E6/tile", kJpeg));
  REQUIRE(cache.Url(ThemeCache::kX360db, "4D5307E6/box") ==
          "/theme-cache/x360db/4D5307E6/box.jpg");
  REQUIRE(cache.FileForUrl("x360db/4D5307E6/box.jpg") ==
          scratch.root / "theme_cache/x360db/4D5307E6/box.jpg");
  // Nothing but a JPEG.
  REQUIRE_FALSE(cache.Store(ThemeCache::kX360db, "a", {}));
  REQUIRE_FALSE(cache.Store(ThemeCache::kX360db, "a",
                            std::vector<uint8_t>{0x89, 'P', 'N', 'G'}));

  // One source is cleared by itself, and other people's files stay.
  const fs::path other =
      scratch.Write("theme_cache/x360db/notes.txt", "mine");
  cache.Clear(ThemeCache::kX360db);
  REQUIRE(cache.Names(ThemeCache::kX360db).empty());
  REQUIRE(cache.Names(ThemeCache::kDiscArt) ==
          std::vector<std::string>{"4D5307E6/tile"});
  REQUIRE(fs::exists(other));
}

TEST_CASE("the theme cache never leaves its folder", "[app][theme_cache]") {
  Scratch scratch;
  const ThemeCache cache(scratch.root);
  scratch.Write("secret.jpg", "x");
  for (const char* name : {"../../secret", "..", "", "/etc/x", "a/b/c", "a//b",
                           "a/", "a.b", "a\\b"}) {
    REQUIRE(cache.Path(ThemeCache::kDiscArt, name).empty());
    REQUIRE_FALSE(cache.Store(ThemeCache::kDiscArt, name, kJpeg));
  }
  for (const char* url :
       {"disc-art/../../secret.jpg", "../secret.jpg", "other/a.jpg",
        "disc-art/a.png", "disc-art/.jpg", "disc-art.jpg", ".jpg", ""}) {
    REQUIRE(cache.FileForUrl(url).empty());
  }
  REQUIRE(ThemeCache({}).Path(ThemeCache::kDiscArt, "a").empty());
}

TEST_CASE("a missing picture is asked for again after a while",
          "[app][theme_cache]") {
  Scratch scratch;
  const ThemeCache cache(scratch.root);
  REQUIRE_FALSE(cache.IsMissing(ThemeCache::kX360db, "1/box"));
  cache.MarkMissing(ThemeCache::kX360db, "1/box");
  REQUIRE(cache.IsMissing(ThemeCache::kX360db, "1/box"));
  REQUIRE_FALSE(cache.Has(ThemeCache::kX360db, "1/box"));
  fs::last_write_time(
      scratch.root / "theme_cache/x360db/1/box.none",
      fs::file_time_type::clock::now() - ThemeCache::kMissingFor -
          std::chrono::hours(1));
  REQUIRE_FALSE(cache.IsMissing(ThemeCache::kX360db, "1/box"));
}

TEST_CASE("a game without readable pictures keeps none", "[app][game_art]") {
  Scratch scratch;
  const ThemeCache cache(scratch.root);
  const auto read = [&](const fs::path& game, uint32_t id = 0x4D5307E6) {
    return GameArt::ReadDisc(game, cache, id);
  };
  const fs::path xex = scratch.Write("Unpacked/default.xex", "XEX2");
  REQUIRE(read(xex) == GameArt::Result::kNone);
  scratch.Write("Unpacked/nxeart", std::string(0x10000, 'x'));
  REQUIRE(read(xex) == GameArt::Result::kNone);
  // These say nothing about the game: another try later.
  REQUIRE(read(scratch.root / "missing.iso") == GameArt::Result::kFailed);
  REQUIRE(read(scratch.Write("Broken.iso", "x")) == GameArt::Result::kFailed);
  REQUIRE(read(scratch.Write("Broken.zar", "x")) == GameArt::Result::kFailed);
  REQUIRE(read(xex, 0) == GameArt::Result::kFailed);
  REQUIRE(cache.Names(ThemeCache::kDiscArt).empty());
}

// A disc image with one file, nxeart, whose list and data lie where told. A
// real one is gigabytes; sector 32 and the root folder are all that is read.
fs::path WriteDisc(const Scratch& scratch, const char* name, size_t size,
                   uint32_t root_sector, uint32_t art_sector) {
  constexpr size_t kSector = 2048;
  std::string image(size, '\0');
  auto put = [&](size_t at, uint32_t value) {
    if (at + 4 <= image.size()) std::memcpy(&image[at], &value, 4);
  };
  std::memcpy(&image[32 * kSector], "MICROSOFT*XBOX*MEDIA", 20);
  put(32 * kSector + 20, root_sector);
  put(32 * kSector + 24, kSector);
  const size_t entry = root_sector * kSector;
  put(entry + 4, art_sector);
  put(entry + 8, 0x10000);
  if (entry + 20 <= image.size()) {
    image[entry + 13] = 6;
    std::memcpy(&image[entry + 14], "nxeart", 6);
  }
  return scratch.Write(name, image);
}

TEST_CASE("a cut-off disc image is left alone", "[app][game_art]") {
  Scratch scratch;
  const ThemeCache cache(scratch.root);
  const auto read = [&](const fs::path& game) {
    return GameArt::ReadDisc(game, cache, 0x4D5307E6);
  };
  constexpr size_t kSector = 2048;
  // Whole, though its nxeart is no package.
  REQUIRE(read(WriteDisc(scratch, "Whole.iso", 100 * kSector, 40, 50)) ==
          GameArt::Result::kNone);
  // The picture begins past the end, or runs past it.
  REQUIRE(read(WriteDisc(scratch, "Late.iso", 60 * kSector, 40, 5000)) ==
          GameArt::Result::kFailed);
  REQUIRE(read(WriteDisc(scratch, "Short.iso", 60 * kSector, 40, 50)) ==
          GameArt::Result::kFailed);
  // So does the list of files.
  REQUIRE(read(WriteDisc(scratch, "NoList.iso", 60 * kSector, 900000, 50)) ==
          GameArt::Result::kFailed);
  REQUIRE(read(WriteDisc(scratch, "CutList.iso", 40 * kSector + 10, 40, 50)) ==
          GameArt::Result::kFailed);
  REQUIRE(cache.Names(ThemeCache::kDiscArt).empty());
}

TEST_CASE("game art downloads only when allowed", "[app][game_art]") {
  Scratch scratch;
  const fs::path xex = scratch.Write("Unpacked/default.xex", "XEX2");
  std::atomic<int> asked{0}, changed{0};
  auto download = [&](uint32_t id, const char* kind,
                      std::vector<uint8_t>* jpeg) {
    ++asked;
    if (id == 3) return GameArt::Result::kFailed;
    if (std::string(kind) == "background") return GameArt::Result::kNone;
    *jpeg = kJpeg;
    return GameArt::Result::kKept;
  };
  const ThemeCache cache(scratch.root);
  {
    GameArt art(cache, download, [&]() { ++changed; });
    art.Request(1, xex, false);
    REQUIRE(Eventually(
        [&]() { return cache.IsMissing(ThemeCache::kDiscArt, "00000001/tile"); }));
    REQUIRE(asked == 0);

    // Turned on later in the same session.
    art.Request(1, xex, true);
    REQUIRE(Eventually([&]() { return changed == 1; }));
    REQUIRE(asked == 2);
    REQUIRE(art.Find(1).box == "/theme-cache/x360db/00000001/box.jpg");
    REQUIRE(art.Find(1).back.empty());

    // A failure is not remembered as "none".
    art.Request(3, xex, true);
    REQUIRE(Eventually([&]() { return asked == 4; }));
  }
  REQUIRE_FALSE(cache.IsMissing(ThemeCache::kX360db, "00000003/box"));
  {
    // The next start asks for neither the picture it has nor the one there
    // is not.
    GameArt art(cache, download, nullptr);
    art.Request(1, xex, true);
    art.Request(3, xex, true);
    REQUIRE(Eventually([&]() { return asked == 6; }));
    // A disc's own picture comes first.
    REQUIRE(cache.Store(ThemeCache::kDiscArt, "00000001/tile", kJpeg));
    REQUIRE(art.Find(1).box.empty());
    art.ClearDownloads();
    REQUIRE(cache.Names(ThemeCache::kX360db).empty());
    REQUIRE_FALSE(art.Find(1).tile.empty());
  }
}

}  // namespace test
}  // namespace app
}  // namespace xe
