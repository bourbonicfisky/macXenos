/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/app/game_art.h"

#include <algorithm>
#include <cctype>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "third_party/fmt/include/fmt/format.h"
#include "xenia/base/logging.h"
#include "xenia/base/string.h"
#include "xenia/vfs/devices/disc_image_device.h"
#include "xenia/vfs/devices/disc_zarchive_device.h"
#include "xenia/vfs/devices/xcontent_container_device.h"
#include "xenia/vfs/entry.h"
#include "xenia/vfs/file.h"

namespace xe {
namespace app {

namespace {

constexpr std::string_view kArtFile = "nxeart";
// The largest seen is under 1 MB; anything far past that is not a picture.
constexpr size_t kMaxPictureSize = 8 * 1024 * 1024;

std::string Name(uint32_t title_id, const char* picture) {
  return fmt::format("{:08X}/{}", title_id, picture);
}

// Keeps the JPEG `file_name` from the art package as disc-art/<name>.
bool Keep(vfs::Device& package, std::string_view file_name,
          const ThemeCache& cache, const std::string& name) {
  vfs::Entry* entry = package.ResolvePath(file_name);
  if (!entry || !entry->size() || entry->size() > kMaxPictureSize) {
    return false;
  }
  vfs::File* file = nullptr;
  if (entry->Open(xe::filesystem::FileAccess::kGenericRead, &file) != 0 ||
      !file) {
    return false;
  }
  std::vector<uint8_t> data(entry->size());
  size_t read = 0;
  const auto status = file->ReadSync(data, 0, &read);
  file->Destroy();
  return status == 0 && read == data.size() &&
         cache.Store(ThemeCache::kDiscArt, name, data);
}

GameArt::Result KeepAll(std::unique_ptr<vfs::XContentContainerDevice> package,
                        const ThemeCache& cache, uint32_t title_id) {
  if (!package || !package->Initialize()) {
    return GameArt::Result::kNone;
  }
  const bool tile = Keep(*package, "nxeslot.jpg", cache, Name(title_id, "tile"));
  const bool back = Keep(*package, "nxebg.jpg", cache, Name(title_id, "back"));
  return tile || back ? GameArt::Result::kKept : GameArt::Result::kNone;
}

GameArt::Result FromDevice(std::unique_ptr<vfs::Device> device,
                           const ThemeCache& cache, uint32_t title_id) {
  if (!device || !device->Initialize()) {
    return GameArt::Result::kFailed;
  }
  vfs::Entry* art = device->ResolvePath(kArtFile);
  return art ? KeepAll(vfs::XContentContainerDevice::CreateContentDevice(
                           "\\Device\\Art", art),
                       cache, title_id)
             : GameArt::Result::kNone;
}

}  // namespace

GameArt::Result GameArt::ReadDisc(const std::filesystem::path& game,
                                  const ThemeCache& cache, uint32_t title_id) {
  std::error_code ec;
  if (!title_id || !std::filesystem::is_regular_file(game, ec)) {
    return Result::kFailed;
  }
  std::string ext = xe::path_to_utf8(game.extension());
  std::transform(ext.begin(), ext.end(), ext.begin(),
                 [](unsigned char c) { return char(std::tolower(c)); });
  if (ext == ".iso") {
    return FromDevice(
        std::make_unique<vfs::DiscImageDevice>("\\Device\\Game", game), cache,
        title_id);
  }
  if (ext == ".zar") {
    return FromDevice(
        std::make_unique<vfs::DiscZarchiveDevice>("\\Device\\Game", game),
        cache, title_id);
  }
  if (ext == ".xex") {
    // An unpacked game: the package lies beside default.xex.
    const std::filesystem::path art = game.parent_path() / kArtFile;
    if (!std::filesystem::is_regular_file(art, ec)) {
      return Result::kNone;
    }
    return KeepAll(vfs::XContentContainerDevice::CreateContentDevice(
                       "\\Device\\Art", art),
                   cache, title_id);
  }
  // A downloaded game (Games on Demand carry the whole disc).
  return FromDevice(vfs::XContentContainerDevice::CreateContentDevice(
                        "\\Device\\Game", game),
                    cache, title_id);
}

GameArt::GameArt(ThemeCache cache, Download download,
                 std::function<void()> on_changed)
    : cache_(std::move(cache)),
      download_(std::move(download)),
      on_changed_(std::move(on_changed)) {}

GameArt::~GameArt() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    stop_ = true;
  }
  wake_.notify_all();
  if (thread_.joinable()) {
    thread_.join();
  }
}

void GameArt::Request(uint32_t title_id, const std::filesystem::path& path,
                      bool online) {
  if (!title_id) {
    return;
  }
  {
    std::lock_guard<std::mutex> lock(mutex_);
    const bool disc = asked_.insert(title_id).second;
    const bool more =
        online && download_ && asked_online_.insert(title_id).second;
    if (!disc && !more) {
      return;
    }
    queue_.push_back({title_id, path, more});
    if (!thread_.joinable()) {
      thread_ = std::thread([this]() { Run(); });
    }
  }
  wake_.notify_one();
}

GameArt::Urls GameArt::Find(uint32_t title_id) const {
  Urls urls;
  const std::string tile = Name(title_id, "tile");
  const std::string back = Name(title_id, "back");
  urls.tile = cache_.Url(ThemeCache::kDiscArt, tile);
  urls.back = cache_.Url(ThemeCache::kDiscArt, back);
  if (urls.back.empty()) {
    urls.back = cache_.Url(ThemeCache::kX360db, back);
  }
  if (urls.tile.empty()) {
    urls.box = cache_.Url(ThemeCache::kX360db, Name(title_id, "box"));
  }
  return urls;
}

void GameArt::ClearDownloads() {
  std::lock_guard<std::mutex> lock(mutex_);
  for (Job& job : queue_) {
    job.online = false;
  }
  asked_online_.clear();
  ++clears_;
  cache_.Clear(ThemeCache::kX360db);
}

// True if anything new was kept.
bool GameArt::Work(const Job& job) {
  bool changed = false;
  const std::string tile = Name(job.title_id, "tile");
  const std::string back = Name(job.title_id, "back");
  auto on_disc = [&]() {
    return cache_.Has(ThemeCache::kDiscArt, tile) ||
           cache_.Has(ThemeCache::kDiscArt, back);
  };
  if (!on_disc() && !cache_.IsMissing(ThemeCache::kDiscArt, tile)) {
    const Result result = ReadDisc(job.path, cache_, job.title_id);
    changed = result == Result::kKept;
    // A drive that is not connected says nothing about the game.
    if (result == Result::kNone) {
      cache_.MarkMissing(ThemeCache::kDiscArt, tile);
    }
  }
  if (!job.online || on_disc()) {
    return changed;
  }
  const std::pair<const char*, const char*> pictures[] = {
      {"background", "back"}, {"boxart", "box"}};
  for (const auto& [kind, picture] : pictures) {
    const std::string name = Name(job.title_id, picture);
    uint32_t clears;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (stop_) {
        return changed;
      }
      clears = clears_;
    }
    if (cache_.Has(ThemeCache::kX360db, name) ||
        cache_.IsMissing(ThemeCache::kX360db, name)) {
      continue;
    }
    std::vector<uint8_t> jpeg;
    const Result result = download_(job.title_id, kind, &jpeg);
    std::lock_guard<std::mutex> lock(mutex_);
    // Removed while this was on its way: it must not come back.
    if (clears != clears_) {
      return changed;
    }
    if (result == Result::kKept) {
      changed |= cache_.Store(ThemeCache::kX360db, name, jpeg);
    } else if (result == Result::kNone) {
      cache_.MarkMissing(ThemeCache::kX360db, name);
    }
  }
  return changed;
}

void GameArt::Run() {
  std::unique_lock<std::mutex> lock(mutex_);
  for (;;) {
    wake_.wait(lock, [this]() { return stop_ || !queue_.empty(); });
    if (stop_) {
      return;
    }
    const Job job = std::move(queue_.front());
    queue_.pop_front();
    lock.unlock();
    const bool changed = Work(job);
    if (changed) {
      XELOGI("Game art: kept pictures for {:08X}", job.title_id);
      if (on_changed_) {
        on_changed_();
      }
    }
    lock.lock();
  }
}

}  // namespace app
}  // namespace xe
