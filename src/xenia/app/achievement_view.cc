/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/app/achievement_view.h"

#include <algorithm>

#include "third_party/fmt/include/fmt/format.h"

namespace xe {
namespace app {

namespace {
// 100-nanosecond intervals between 1601-01-01 and 1970-01-01 UTC.
constexpr uint64_t kFiletimeUnixEpochTicks = 116444736000000000ULL;
constexpr uint64_t kFiletimeTicksPerSecond = 10000000ULL;
}  // namespace

int64_t FiletimeToUnixSeconds(uint64_t filetime) {
  if (filetime < kFiletimeUnixEpochTicks) {
    return 0;
  }
  return static_cast<int64_t>((filetime - kFiletimeUnixEpochTicks) /
                              kFiletimeTicksPerSecond);
}

std::string SanitizeAchievementString(std::string_view text) {
  std::string out;
  out.reserve(text.size());
  for (char c : text) {
    if (c != '\0') {
      out.push_back(c);
    }
  }
  return out;
}

std::string AchievementIconFilename(uint32_t title_id, uint32_t image_id) {
  return fmt::format("ach_{:08X}_{:08X}.png", title_id, image_id);
}

void SortAchievementViewItems(std::vector<AchievementViewItem>& items) {
  std::stable_sort(
      items.begin(), items.end(),
      [](const AchievementViewItem& a, const AchievementViewItem& b) {
        if (a.unlocked != b.unlocked) {
          return a.unlocked;
        }
        if (a.unlocked) {
          if (a.unlock_time != b.unlock_time) {
            return a.unlock_time > b.unlock_time;
          }
          return a.id < b.id;
        }
        if (a.secret != b.secret) {
          return !a.secret;
        }
        return a.id < b.id;
      });
}

}  // namespace app
}  // namespace xe
