/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APP_ACHIEVEMENT_VIEW_H_
#define XENIA_APP_ACHIEVEMENT_VIEW_H_

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace xe {
namespace app {

// Converts a Windows FILETIME (100ns ticks since 1601-01-01 UTC) to Unix
// seconds. Returns 0 for unset or pre-1970 timestamps.
int64_t FiletimeToUnixSeconds(uint64_t filetime);

// Removes stray NUL characters sometimes present in GPD UTF-16 strings.
std::string SanitizeAchievementString(std::string_view text);

// Deterministic icon filename inside title_icons/ for an achievement icon.
std::string AchievementIconFilename(uint32_t title_id, uint32_t image_id);

struct AchievementViewItem {
  uint32_t id = 0;
  uint32_t image_id = 0;
  uint32_t gamerscore = 0;
  bool unlocked = false;
  bool unlocked_online = false;
  bool secret = false;
  int64_t unlock_time = 0;  // Unix seconds, 0 if locked or unknown.
  std::string name;
  std::string description;  // Shown once unlocked (or when secrets revealed).
  std::string unachieved;   // Shown while locked for non-secret achievements.
  std::string icon;         // /title-icons/...png or empty.
};

struct AchievementTitleSummary {
  uint32_t title_id = 0;
  std::string name;
  std::string icon;
  uint64_t xuid = 0;
  std::string gamertag;
  uint32_t unlocked = 0;
  uint32_t total = 0;
  uint32_t score = 0;
  uint32_t max_score = 0;
  int64_t last_played = 0;
  std::vector<AchievementViewItem> items;
};

// Sorts achievements for display: unlocked first (most recently unlocked first,
// then ascending ID), then locked visible (ascending ID), then locked secret
// (ascending ID).
void SortAchievementViewItems(std::vector<AchievementViewItem>& items);

}  // namespace app
}  // namespace xe

#endif  // XENIA_APP_ACHIEVEMENT_VIEW_H_
