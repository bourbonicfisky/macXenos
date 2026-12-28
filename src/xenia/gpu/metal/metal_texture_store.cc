/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_texture_store.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <fstream>
#include <system_error>
#include <utility>

#include "xenia/base/logging.h"
#include "xenia/gpu/metal/metal_texture_pack.h"

namespace xe::gpu::metal {

namespace fs = std::filesystem;

namespace {

constexpr char kUsedMarker[] = ".last-used";
constexpr char kKeepMarker[] = ".keep";
constexpr char kSharedModelSet[] = "coreml-2x";

std::atomic<TextureSaving> saving{TextureSaving::kOn};

bool IsExportSet(const std::string& name) {
  return name == "dumps" || name == "captures";
}

fs::path SetFolder(const fs::path& root, const std::string& title_folder,
                   const std::string& name) {
  if (root.empty() || !PackComponent(title_folder) || !PackComponent(name)) {
    return {};
  }
  return IsExportSet(name) ? root / title_folder / name
                           : root / title_folder / "generated" / name;
}

// "bcv1-<32 hex>.png", "<32 hex>.xet1" and such, and a write cut short.
bool IsOwnFile(const std::string& file) {
  if (file == kUsedMarker || file == kKeepMarker) {
    return true;
  }
  std::string stem = file;
  if (stem.ends_with(".tmp")) {
    stem.resize(stem.size() - 4);
  }
  if (stem.ends_with(".png")) {
    stem.resize(stem.size() - 4);
  } else if (stem.ends_with(".xet1")) {
    stem.resize(stem.size() - 5);
  } else {
    return false;
  }
  for (const char* prefix : {"bcv1-", "bctop1-"}) {
    if (stem.starts_with(prefix)) {
      stem.erase(0, std::char_traits<char>::length(prefix));
      break;
    }
  }
  return stem.size() == 32 &&
         stem.find_first_not_of("0123456789abcdef") == std::string::npos;
}

int64_t UnixSeconds(fs::file_time_type time) {
  // file_clock's epoch differs between libraries: go by the age.
  const auto age = fs::file_time_type::clock::now() - time;
  const auto at = std::chrono::system_clock::now() -
                  std::chrono::duration_cast<std::chrono::seconds>(age);
  return std::chrono::duration_cast<std::chrono::seconds>(at.time_since_epoch())
      .count();
}

bool Touch(const fs::path& file) {
  {
    std::ofstream out(file, std::ios::app);
  }
  std::error_code ec;
  fs::last_write_time(file, fs::file_time_type::clock::now(), ec);
  return !ec;
}

bool ReadSet(const fs::path& folder, TextureSet& set) {
  std::error_code ec;
  if (!fs::is_directory(folder, ec)) {
    return false;
  }
  for (fs::directory_iterator it(folder, ec), end; !ec && it != end;
       it.increment(ec)) {
    std::error_code file_ec;
    const std::string file = it->path().filename().string();
    if (file.starts_with('.') || !it->is_regular_file(file_ec)) {
      continue;
    }
    const uint64_t size = it->file_size(file_ec);
    if (file_ec) {
      continue;
    }
    set.bytes += size;
    ++set.files;
  }
  if (!set.files) {
    return false;
  }
  auto used = fs::last_write_time(folder / kUsedMarker, ec);
  if (ec) {
    used = fs::last_write_time(folder, ec);
  }
  if (!ec) {
    set.last_used = UnixSeconds(used);
  }
  set.keep = fs::exists(folder / kKeepMarker, ec);
  return true;
}

}  // namespace

TextureSaving CurrentTextureSaving() { return saving.load(); }

std::string GeneratedSetName(const std::string& canonical_filter,
                             const fs::path& coreml_model) {
  if (canonical_filter != kSharedModelSet || coreml_model.empty()) {
    return canonical_filter;
  }
  fs::path model = coreml_model;
  if (!model.has_filename()) {
    model = model.parent_path();
  }
  const std::string clean = SanitizePackTitleName(model.stem().string());
  return clean.empty() ? canonical_filter : canonical_filter + "-" + clean;
}

void AdoptSharedModelSet(const fs::path& title_folder,
                         const std::string& set_name) {
  if (title_folder.empty() || set_name == kSharedModelSet ||
      !set_name.starts_with(kSharedModelSet) || !PackComponent(set_name)) {
    return;
  }
  const fs::path generated = title_folder / "generated";
  std::error_code ec;
  if (fs::is_directory(generated / kSharedModelSet, ec) &&
      !fs::exists(generated / set_name, ec)) {
    fs::rename(generated / kSharedModelSet, generated / set_name, ec);
  }
}

std::vector<TextureSet> ScanTextureSets(const fs::path& root) {
  std::vector<TextureSet> sets;
  std::error_code ec;
  if (root.empty()) {
    return sets;
  }
  for (fs::directory_iterator title(root, ec), end; !ec && title != end;
       title.increment(ec)) {
    std::error_code title_ec;
    const std::string folder = title->path().filename().string();
    if (folder.starts_with('.') || !title->is_directory(title_ec)) {
      continue;
    }
    TextureSet base;
    base.title_folder = base.title_name = folder;
    if (const uint32_t id = PackTitle(folder)) {
      base.title_id = FormatPackTitleHex(id);
      base.title_name =
          SanitizePackTitleName(folder.substr(0, folder.find('[')));
      if (base.title_name.empty()) {
        base.title_name = base.title_id;
      }
    }
    for (const char* name : {"dumps", "captures"}) {
      TextureSet set = base;
      set.name = name;
      if (ReadSet(title->path() / name, set)) {
        sets.push_back(std::move(set));
      }
    }
    for (fs::directory_iterator it(title->path() / "generated", title_ec), last;
         !title_ec && it != last; it.increment(title_ec)) {
      TextureSet set = base;
      set.name = it->path().filename().string();
      set.generated = true;
      if (set.name.starts_with('.') || IsExportSet(set.name)) {
        continue;
      }
      if (ReadSet(it->path(), set)) {
        sets.push_back(std::move(set));
      }
    }
  }
  return sets;
}

void MarkTextureSetUsed(const fs::path& set_folder) {
  std::error_code ec;
  if (fs::is_directory(set_folder, ec)) {
    Touch(set_folder / kUsedMarker);
  }
}

bool SetTextureSetKeep(const fs::path& root, const std::string& title_folder,
                       const std::string& name, bool keep) {
  const fs::path folder = SetFolder(root, title_folder, name);
  std::error_code ec;
  if (folder.empty() || !fs::is_directory(folder, ec)) {
    return false;
  }
  // Marking it is not using it, and either changes the folder's own time.
  if (!fs::exists(folder / kUsedMarker, ec)) {
    const auto used = fs::last_write_time(folder, ec);
    if (Touch(folder / kUsedMarker) && !ec) {
      fs::last_write_time(folder / kUsedMarker, used, ec);
    }
  }
  if (keep) {
    return Touch(folder / kKeepMarker);
  }
  fs::remove(folder / kKeepMarker, ec);
  return !ec;
}

uint64_t RemoveTextureSet(const fs::path& root, const std::string& title_folder,
                          const std::string& name, bool* ok) {
  if (ok) {
    *ok = false;
  }
  const fs::path folder = SetFolder(root, title_folder, name);
  std::error_code ec;
  // A link could lead anywhere.
  if (folder.empty() || fs::is_symlink(folder, ec) ||
      !fs::is_directory(folder, ec)) {
    return 0;
  }
  std::vector<fs::path> own;
  for (fs::directory_iterator it(folder, ec), end; !ec && it != end;
       it.increment(ec)) {
    std::error_code file_ec;
    const std::string file = it->path().filename().string();
    if ((IsOwnFile(file) || file == ".DS_Store") &&
        !it->is_directory(file_ec)) {
      own.push_back(it->path());
    }
  }
  uint64_t freed = 0;
  bool all = !ec;
  for (const auto& file : own) {
    std::error_code file_ec;
    const uint64_t size = fs::file_size(file, file_ec);
    if (fs::remove(file, file_ec)) {
      if (size != uint64_t(-1)) {
        freed += size;
      }
    } else if (file_ec) {
      all = false;
    }
  }
  // Only ever removes empty folders.
  for (fs::path empty = folder; empty != root; empty = empty.parent_path()) {
    std::error_code folder_ec;
    if (fs::is_symlink(empty, folder_ec)) {
      break;
    }
    if (!fs::remove(empty, folder_ec) || folder_ec) {
      break;
    }
  }
  if (ok) {
    *ok = all;
  }
  return freed;
}

std::vector<std::string> PlanReplacementRelease(
    std::vector<ReplacementUse> uses, uint64_t bytes, int64_t now_ms,
    int64_t min_age_ms) {
  std::sort(uses.begin(), uses.end(),
            [](const ReplacementUse& a, const ReplacementUse& b) {
              return a.last_used_ms < b.last_used_ms;
            });
  std::vector<std::string> out;
  uint64_t freed = 0;
  for (auto& use : uses) {
    if (freed >= bytes || now_ms - use.last_used_ms < min_age_ms) {
      break;
    }
    freed += use.bytes;
    out.push_back(std::move(use.id));
  }
  if (freed < bytes) {
    out.clear();
  }
  return out;
}

std::vector<TextureSet> PlanTextureRemoval(std::vector<TextureSet> sets,
                                           uint64_t bytes,
                                           const std::string& title_folder,
                                           const std::string& name) {
  std::erase_if(sets, [&](const TextureSet& set) {
    return !set.generated || set.keep || !PackTitle(set.title_folder) ||
           (set.title_folder == title_folder && set.name == name);
  });
  std::stable_sort(sets.begin(), sets.end(),
                   [](const TextureSet& a, const TextureSet& b) {
                     return a.last_used < b.last_used;
                   });
  uint64_t freed = 0;
  size_t count = 0;
  while (count < sets.size() && freed < bytes) {
    freed += sets[count++].bytes;
  }
  sets.resize(count);
  return sets;
}

TextureStoreBudget::TextureStoreBudget(fs::path root, std::string title_folder,
                                       std::string name, uint64_t limit_bytes,
                                       uint64_t disk_reserve)
    : root_(std::move(root)),
      title_folder_(std::move(title_folder)),
      name_(std::move(name)),
      limit_(limit_bytes),
      disk_reserve_(disk_reserve) {
  saving.store(TextureSaving::kOn);
}

uint64_t TextureStoreBudget::Excess() const {
  uint64_t excess = 0;
  // Down to 90%, or the next texture would be over again.
  if (limit_ && used_ >= limit_) {
    excess = used_ - limit_ / 10 * 9;
  }
  std::error_code ec;
  const fs::space_info disk = fs::space(root_, ec);
  if (!ec && disk.available < disk_reserve_) {
    excess = std::max<uint64_t>(excess, disk_reserve_ - disk.available);
  }
  return excess;
}

bool TextureStoreBudget::MaySave() {
  if (skip_) {
    --skip_;
    return false;
  }
  auto count = [&](const std::vector<TextureSet>& sets) {
    used_ = 0;
    // Exports are the user's to delete, and don't count against the limit.
    for (const auto& set : sets) {
      used_ += set.generated ? set.bytes : 0;
    }
  };
  if (!scanned_) {
    scanned_ = true;
    count(ScanTextureSets(root_));
  }
  if (uint64_t excess = Excess()) {
    // The user may have deleted some meanwhile.
    auto sets = ScanTextureSets(root_);
    count(sets);
    if ((excess = Excess())) {
      for (const auto& set :
           PlanTextureRemoval(std::move(sets), excess, title_folder_, name_)) {
        const uint64_t freed =
            RemoveTextureSet(root_, set.title_folder, set.name);
        used_ -= std::min(used_, freed);
        XELOGI("TextureStore: removed {} of {} to make room ({} MB)", set.name,
               set.title_folder, freed >> 20);
      }
    }
    std::error_code ec;
    const fs::space_info disk = fs::space(root_, ec);
    const bool low_disk = !ec && disk.available < disk_reserve_;
    if (low_disk || (limit_ && used_ >= limit_)) {
      skip_ = 255;
      const auto now = low_disk ? TextureSaving::kStoppedLowDisk
                                : TextureSaving::kStoppedAtLimit;
      if (saving.exchange(now) != now) {
        XELOGW("TextureStore: {}; new textures stay in memory",
               low_disk ? "the disk is almost full" : "at the storage limit");
      }
      return false;
    }
  }
  saving.store(TextureSaving::kOn);
  return true;
}

}  // namespace xe::gpu::metal
