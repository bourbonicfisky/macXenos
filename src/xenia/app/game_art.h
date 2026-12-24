/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APP_GAME_ART_H_
#define XENIA_APP_GAME_ART_H_

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <filesystem>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "xenia/app/theme_cache.h"

namespace xe {
namespace app {

// The pictures the console's own dashboard showed for a game. Most discs from
// late 2008 on carry them in a small package named "nxeart": a 420x320 tile
// (nxeslot.jpg) and a 1920x1080 background (nxebg.jpg). They are read from the
// player's copy of the game and kept in the theme cache as
// disc-art/TITLEID/tile and /back.
//
// Older discs have none: the console got their art from Xbox LIVE. If the
// player allows it, those come from x360db (github.com/xenia-manager/x360db),
// an archive of that art by title ID, as x360db/TITLEID/back and /box.
//
// All of it runs on one thread of its own: a game may be on a slow network
// volume, and at most one picture downloads at a time.
class GameArt {
 public:
  enum class Result { kKept, kNone, kFailed };
  // Downloads x360db's `kind` ("background" or "boxart") for a title, waiting
  // for it. kNone when it has none; kFailed is worth another try some day.
  using Download = std::function<Result(
      uint32_t title_id, const char* kind, std::vector<uint8_t>* jpeg)>;

  // `on_changed` is called on the reading thread when new pictures are kept.
  // Without `download` only discs are read.
  GameArt(ThemeCache cache, Download download,
          std::function<void()> on_changed);
  ~GameArt();

  GameArt(const GameArt&) = delete;
  GameArt& operator=(const GameArt&) = delete;

  // Finds the game's pictures unless they are kept already or were looked for
  // since the app started; after a failure it looks again a minute later. `path` is what RunTitle launches. `online` allows
  // the download of what the disc does not have.
  void Request(uint32_t title_id, const std::filesystem::path& path,
               bool online);

  // Where the page finds a game's pictures; "" for those not here. The disc's
  // come before downloaded ones.
  struct Urls {
    std::string tile, back, box;
  };
  Urls Find(uint32_t title_id) const;
  // Removes the downloaded pictures. The ones from discs stay.
  void ClearDownloads();

  // Reads one game's disc now. kFailed when the game cannot be reached.
  static Result ReadDisc(const std::filesystem::path& game,
                         const ThemeCache& cache, uint32_t title_id);

 private:
  using Clock = std::chrono::steady_clock;
  struct Job {
    uint32_t title_id;
    std::filesystem::path path;
    bool online;
  };
  void Run();
  void TryLater(std::map<uint32_t, Clock::time_point>& asked,
                uint32_t title_id);
  bool Work(const Job& job);

  ThemeCache cache_;
  Download download_;
  std::function<void()> on_changed_;

  std::mutex mutex_;
  std::condition_variable wake_;
  std::deque<Job> queue_;
  // Title IDs looked for since the app started, on discs and online, and when
  // to look again.
  std::map<uint32_t, Clock::time_point> asked_, asked_online_;
  uint32_t clears_ = 0;
  bool stop_ = false;
  std::thread thread_;
};

}  // namespace app
}  // namespace xe

#endif  // XENIA_APP_GAME_ART_H_
