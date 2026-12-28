/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Saved upscaled textures: what the storage limit deletes, and what it never
// may.

#include <unistd.h>

#include <chrono>
#include <filesystem>
#include <fstream>
#include <string>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/metal/metal_texture_store.h"

namespace xe::gpu::metal {
namespace {

namespace fs = std::filesystem;

struct Store {
  fs::path root;
  Store() {
    char path[] = "/tmp/xe_texture_store_XXXXXX";
    root = mkdtemp(path);
  }
  ~Store() {
    std::error_code ec;
    fs::remove_all(root, ec);
  }
  static std::string File(char digit) {
    return "bcv1-" + std::string(32, digit) + ".png";
  }
  void Write(const fs::path& file, size_t bytes) {
    fs::create_directories((root / file).parent_path());
    std::ofstream(root / file) << std::string(bytes, 'x');
  }
  // A set of `files` textures of 1000 bytes, last used `days` ago.
  fs::path Set(const std::string& title, const std::string& name, int files,
               int days) {
    const fs::path folder = root / title / "generated" / name;
    for (int i = 0; i < files; ++i) {
      Write(fs::relative(folder, root) / File(char('0' + i)), 1000);
    }
    MarkTextureSetUsed(folder);
    fs::last_write_time(
        folder / ".last-used",
        fs::file_time_type::clock::now() - std::chrono::hours(24 * days));
    return folder;
  }
};

constexpr char kA[] = "Game A [00000001]";
constexpr char kB[] = "Game B [00000002]";
constexpr char kC[] = "Game C [00000003]";

}  // namespace

TEST_CASE("The storage limit deletes the longest unused textures first",
          "[texture_store]") {
  Store store;
  const auto a = store.Set(kA, "metalfx-2x", 4, 1);
  const auto b = store.Set(kB, "metalfx-2x", 4, 30);
  const auto c = store.Set(kC, "metalfx-2x", 1, 0);
  TextureStoreBudget budget(store.root, kC, "metalfx-2x", 8000, 0);
  CHECK(budget.MaySave());
  CHECK(fs::exists(a));
  CHECK_FALSE(fs::exists(b));
  CHECK_FALSE(fs::exists(store.root / kB));
  // Room again: nothing more goes.
  budget.Saved(1000);
  CHECK(budget.MaySave());
  CHECK(fs::exists(a));
  CHECK(fs::exists(c));
}

TEST_CASE("The storage limit spares kept textures and those in use",
          "[texture_store]") {
  Store store;
  const auto kept = store.Set(kA, "metalfx-2x", 4, 90);
  const auto playing = store.Set(kB, "metalfx-2x", 4, 60);
  REQUIRE(SetTextureSetKeep(store.root, kA, "metalfx-2x", true));
  // Marking a set does not make it recently used.
  for (const auto& set : ScanTextureSets(store.root)) {
    if (set.title_folder == kA) {
      CHECK(set.last_used < time(nullptr) - 80 * 86400);
    }
  }
  store.Write(fs::path(kC) / "dumps" / Store::File('a'), 5000);
  store.Write(fs::path(kC) / "packs/HD" / Store::File('a'), 5000);
  TextureStoreBudget budget(store.root, kB, "metalfx-2x", 5000, 0);
  CHECK_FALSE(budget.MaySave());
  CHECK(CurrentTextureSaving() == TextureSaving::kStoppedAtLimit);
  CHECK(fs::exists(kept / Store::File('3')));
  CHECK(fs::exists(playing / Store::File('3')));
  CHECK(fs::exists(store.root / kC / "dumps" / Store::File('a')));
  CHECK(fs::exists(store.root / kC / "packs/HD" / Store::File('a')));

  // No longer kept: it makes room.
  REQUIRE(SetTextureSetKeep(store.root, kA, "metalfx-2x", false));
  TextureStoreBudget next(store.root, kB, "metalfx-2x", 5000, 0);
  CHECK(next.MaySave());
  CHECK(CurrentTextureSaving() == TextureSaving::kOn);
  CHECK_FALSE(fs::exists(kept));
}

TEST_CASE("Saving stops when the disk is almost full", "[texture_store]") {
  Store store;
  store.Set(kA, "metalfx-2x", 1, 0);
  TextureStoreBudget none(store.root, kA, "metalfx-2x", 0, 0);
  CHECK(none.MaySave());
  TextureStoreBudget full(store.root, kA, "metalfx-2x", 0, uint64_t(1) << 60);
  CHECK_FALSE(full.MaySave());
  CHECK(CurrentTextureSaving() == TextureSaving::kStoppedLowDisk);
}

TEST_CASE("Deleting textures leaves every other file", "[texture_store]") {
  Store store;
  const auto a = store.Set(kA, "metalfx-2x", 2, 0);
  store.Write(fs::path(kA) / "generated/metalfx-2x/holiday.png", 10);
  store.Write(fs::path(kA) / "generated/metalfx-2x/mine" / Store::File('a'),
              10);
  const auto b = store.Set(kB, "sharp-2x", 2, 0);
  bool ok = false;
  CHECK(RemoveTextureSet(store.root, kA, "metalfx-2x", &ok) == 2000);
  CHECK(ok);
  CHECK(fs::exists(a / "holiday.png"));
  CHECK(fs::exists(a / "mine" / Store::File('a')));
  CHECK_FALSE(fs::exists(a / Store::File('0')));

  // Names from the dashboard can't lead out of the folder, nor can a link.
  for (const char* name : {"../..", "..", "", "a/b"}) {
    CAPTURE(name);
    CHECK(RemoveTextureSet(store.root, kB, name, &ok) == 0);
    CHECK_FALSE(ok);
  }
  fs::create_directory_symlink(b, store.root / kA / "generated" / "linked");
  CHECK(RemoveTextureSet(store.root, kA, "linked", &ok) == 0);
  CHECK(fs::exists(b / Store::File('0')));
}

TEST_CASE("Folders without a title ID are never cleared by themselves",
          "[texture_store]") {
  Store store;
  const auto other = store.Set("My pictures", "metalfx-2x", 4, 900);
  TextureStoreBudget budget(store.root, kA, "metalfx-2x", 1000, 0);
  CHECK_FALSE(budget.MaySave());
  CHECK(fs::exists(other / Store::File('3')));
}

TEST_CASE("Each AI model keeps textures of its own", "[texture_store]") {
  CHECK(GeneratedSetName("metalfx-2x", "/m/PiperSR_2x.mlmodelc") ==
        "metalfx-2x");
  CHECK(GeneratedSetName("coreml-2x", {}) == "coreml-2x");
  const auto piper = GeneratedSetName("coreml-2x", "/m/PiperSR_2x.mlmodelc");
  CHECK(piper == "coreml-2x-PiperSR_2x");
  CHECK(piper == GeneratedSetName("coreml-2x", "/m/PiperSR_2x.mlmodelc/"));
  const auto plk = GeneratedSetName("coreml-2x", "/m/RealPLKSR_2x.mlmodelc");
  CHECK(plk != piper);

  // The folder all models shared goes to the first one used, once.
  Store store;
  const auto shared = store.Set(kA, "coreml-2x", 2, 0);
  AdoptSharedModelSet(store.root / kA, "metalfx-2x");
  CHECK(fs::exists(shared));
  AdoptSharedModelSet(store.root / kA, piper);
  CHECK_FALSE(fs::exists(shared));
  CHECK(fs::exists(shared.parent_path() / piper / Store::File('1')));
  store.Set(kA, "coreml-2x", 1, 0);
  AdoptSharedModelSet(store.root / kA, piper);
  CHECK(fs::exists(shared / Store::File('0')));
}

}  // namespace xe::gpu::metal

TEST_CASE("Upscaled textures leave memory the longest unused first",
          "[texture_pack]") {
  using xe::gpu::metal::PlanReplacementRelease;
  const std::vector<xe::gpu::metal::ReplacementUse> uses = {
      {"seen", 40, 95'000},
      {"old", 10, 20'000},
      {"older", 10, 10'000},
      {"recent", 40, 80'000}};
  using Ids = std::vector<std::string>;
  CHECK(PlanReplacementRelease(uses, 5, 100'000, 10'000) == Ids{"older"});
  CHECK(PlanReplacementRelease(uses, 20, 100'000, 10'000) ==
        Ids{"older", "old"});
  CHECK(PlanReplacementRelease(uses, 21, 100'000, 10'000) ==
        Ids{"older", "old", "recent"});
  // What was drawn moments ago stays, and nothing goes for no gain.
  CHECK(PlanReplacementRelease(uses, 61, 100'000, 10'000).empty());
  CHECK(PlanReplacementRelease({}, 1, 100'000, 10'000).empty());
}
