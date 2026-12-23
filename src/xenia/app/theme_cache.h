/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APP_THEME_CACHE_H_
#define XENIA_APP_THEME_CACHE_H_

#include <chrono>
#include <cstdint>
#include <filesystem>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace xe {
namespace app {

// Pictures dashboard themes show that no theme and no build of the app may
// carry: art read from the player's discs, and downloads. One store for all of
// them, in <storage_root>/theme_cache:
//
//   disc-art/4D5307F2/tile.jpg       from the game's own disc (game_art.h)
//   x360db/4D5307E6/box.jpg          downloaded, when the player allows it
//   desktop-pictures/zebra.jpg       downloaded when picked
//
// The first folder says where a picture came from, so everything from one
// source can be removed by itself. All of it can be made again, so deleting
// the folder is always safe. The page reads it at /theme-cache/<same path>.
//
// Adding a source: a constant here, and something that calls Store.
class ThemeCache {
 public:
  static constexpr std::string_view kDiscArt = "disc-art";
  static constexpr std::string_view kX360db = "x360db";
  static constexpr std::string_view kDesktopPictures = "desktop-pictures";

  // How long "looked, and there is nothing" is believed.
  static constexpr std::chrono::hours kMissingFor{24 * 30};

  explicit ThemeCache(const std::filesystem::path& storage_root);

  // `name` is "zebra" or "4D5307F2/tile": letters, digits, - and _ in at most
  // two parts, without an extension. Anything else is not found and not kept.
  std::filesystem::path Path(std::string_view source,
                             std::string_view name) const;
  bool Has(std::string_view source, std::string_view name) const;
  // Where the page finds it, or "" if it is not here.
  std::string Url(std::string_view source, std::string_view name) const;
  // The file for the part of a page address after /theme-cache/, or empty.
  std::filesystem::path FileForUrl(std::string_view rest) const;

  // Keeps a JPEG, replacing an older one in a single step, so the page never
  // reads half a file.
  bool Store(std::string_view source, std::string_view name,
             std::span<const uint8_t> jpeg) const;
  // Remembers that a source has nothing under `name`, so that a slow disk or
  // a server is not asked again every time the app starts.
  void MarkMissing(std::string_view source, std::string_view name) const;
  bool IsMissing(std::string_view source, std::string_view name) const;

  std::vector<std::string> Names(std::string_view source) const;
  // Removes what this class wrote for a source; any other file stays.
  void Clear(std::string_view source) const;

 private:
  std::filesystem::path File(std::string_view source, std::string_view name,
                             std::string_view extension) const;

  std::filesystem::path root_;
};

}  // namespace app
}  // namespace xe

#endif  // XENIA_APP_THEME_CACHE_H_
