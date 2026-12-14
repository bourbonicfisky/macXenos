/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/app/achievement_view.h"

#include "third_party/catch/include/catch.hpp"

namespace xe {
namespace app {
namespace {

TEST_CASE("FiletimeToUnixSeconds handles valid, epoch, and unset timestamps",
          "[achievements]") {
  REQUIRE(FiletimeToUnixSeconds(0) == 0);
  REQUIRE(FiletimeToUnixSeconds(116444735999999999ULL) == 0);
  REQUIRE(FiletimeToUnixSeconds(116444736000000000ULL) == 0);
  // 2026-01-01T00:00:00Z = 1767225600
  constexpr uint64_t k2026Filetime =
      116444736000000000ULL + 1767225600ULL * 10000000ULL;
  REQUIRE(FiletimeToUnixSeconds(k2026Filetime) == 1767225600);
}

TEST_CASE("SanitizeAchievementString strips stray NUL bytes",
          "[achievements]") {
  std::string raw("Landfall");
  raw.push_back('\0');
  raw.append("!");
  raw.push_back('\0');
  REQUIRE(SanitizeAchievementString(raw) == "Landfall!");
  REQUIRE(SanitizeAchievementString("") == "");
}

TEST_CASE("AchievementIconFilename formats uppercase 8-hex IDs",
          "[achievements]") {
  REQUIRE(AchievementIconFilename(0x4D5307E6, 0x0000000B) ==
          "ach_4D5307E6_0000000B.png");
}

TEST_CASE("SortAchievementViewItems orders unlocked, visible locked, secret",
          "[achievements]") {
  std::vector<AchievementViewItem> items;

  AchievementViewItem secret_locked;
  secret_locked.id = 1;
  secret_locked.secret = true;
  items.push_back(secret_locked);

  AchievementViewItem visible_locked_b;
  visible_locked_b.id = 5;
  items.push_back(visible_locked_b);

  AchievementViewItem unlocked_older;
  unlocked_older.id = 3;
  unlocked_older.unlocked = true;
  unlocked_older.unlock_time = 1000;
  items.push_back(unlocked_older);

  AchievementViewItem visible_locked_a;
  visible_locked_a.id = 2;
  items.push_back(visible_locked_a);

  AchievementViewItem unlocked_newer;
  unlocked_newer.id = 4;
  unlocked_newer.unlocked = true;
  unlocked_newer.unlock_time = 2000;
  items.push_back(unlocked_newer);

  SortAchievementViewItems(items);

  REQUIRE(items.size() == 5);
  REQUIRE(items[0].id == 4);  // unlocked newest
  REQUIRE(items[1].id == 3);  // unlocked older
  REQUIRE(items[2].id == 2);  // locked visible lower id
  REQUIRE(items[3].id == 5);  // locked visible higher id
  REQUIRE(items[4].id == 1);  // locked secret last
}

}  // namespace
}  // namespace app
}  // namespace xe
