/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/app/theme_cache.h"

#include <algorithm>
#include <atomic>
#include <fstream>

// Standard library only: blades_ui/tests/desktop-pictures-mac.mm builds it
// without the rest of the emulator.

namespace xe {
namespace app {

namespace {

constexpr std::string_view kPicture = ".jpg";
constexpr std::string_view kMissing = ".none";

bool ValidPart(std::string_view part) {
  return !part.empty() && part.size() <= 64 &&
         std::all_of(part.begin(), part.end(), [](char c) {
           return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '-' || c == '_';
         });
}

bool ValidSource(std::string_view source) {
  return source == ThemeCache::kDiscArt || source == ThemeCache::kX360db ||
         source == ThemeCache::kDesktopPictures;
}

}  // namespace

ThemeCache::ThemeCache(const std::filesystem::path& storage_root)
    : root_(storage_root.empty() ? storage_root
                                 : storage_root / "theme_cache") {}

std::filesystem::path ThemeCache::File(std::string_view source,
                                       std::string_view name,
                                       std::string_view extension) const {
  const size_t slash = name.find('/');
  const bool valid = slash == std::string_view::npos
                         ? ValidPart(name)
                         : ValidPart(name.substr(0, slash)) &&
                               ValidPart(name.substr(slash + 1));
  if (root_.empty() || !ValidSource(source) || !valid) {
    return {};
  }
  return root_ / source / (std::string(name) + std::string(extension));
}

std::filesystem::path ThemeCache::Path(std::string_view source,
                                       std::string_view name) const {
  return File(source, name, kPicture);
}

bool ThemeCache::Has(std::string_view source, std::string_view name) const {
  std::error_code ec;
  return std::filesystem::is_regular_file(Path(source, name), ec);
}

std::string ThemeCache::Url(std::string_view source,
                            std::string_view name) const {
  if (!Has(source, name)) {
    return {};
  }
  return "/theme-cache/" + std::string(source) + "/" + std::string(name) +
         std::string(kPicture);
}

std::filesystem::path ThemeCache::FileForUrl(std::string_view rest) const {
  const size_t slash = rest.find('/');
  if (slash == std::string_view::npos || !rest.ends_with(kPicture)) {
    return {};
  }
  rest.remove_suffix(kPicture.size());
  return rest.size() <= slash
             ? std::filesystem::path()
             : Path(rest.substr(0, slash), rest.substr(slash + 1));
}

bool ThemeCache::Store(std::string_view source, std::string_view name,
                       std::span<const uint8_t> jpeg) const {
  const std::filesystem::path target = Path(source, name);
  if (target.empty() || jpeg.size() < 4 || jpeg[0] != 0xFF ||
      jpeg[1] != 0xD8 || jpeg[2] != 0xFF) {
    return false;
  }
  static std::atomic<uint32_t> counter{0};
  std::error_code ec;
  std::filesystem::create_directories(target.parent_path(), ec);
  std::filesystem::path partial = target;
  partial += "." + std::to_string(counter++) + ".part";
  bool written;
  {
    std::ofstream out(partial, std::ios::binary | std::ios::trunc);
    out.write(reinterpret_cast<const char*>(jpeg.data()),
              std::streamsize(jpeg.size()));
    out.close();
    written = !out.fail();
  }
  if (written) {
    std::filesystem::rename(partial, target, ec);
    written = !ec;
  }
  if (!written) {
    std::filesystem::remove(partial, ec);
    return false;
  }
  std::filesystem::remove(File(source, name, kMissing), ec);
  return true;
}

void ThemeCache::MarkMissing(std::string_view source,
                             std::string_view name) const {
  const std::filesystem::path marker = File(source, name, kMissing);
  if (marker.empty()) {
    return;
  }
  std::error_code ec;
  std::filesystem::create_directories(marker.parent_path(), ec);
  // Its date is what counts.
  std::ofstream(marker, std::ios::trunc) << "none\n";
}

bool ThemeCache::IsMissing(std::string_view source,
                           std::string_view name) const {
  std::error_code ec;
  const auto written =
      std::filesystem::last_write_time(File(source, name, kMissing), ec);
  return !ec &&
         std::filesystem::file_time_type::clock::now() - written < kMissingFor;
}

std::vector<std::string> ThemeCache::Names(std::string_view source) const {
  std::vector<std::string> names;
  if (root_.empty() || !ValidSource(source)) {
    return names;
  }
  const std::filesystem::path folder = root_ / source;
  std::error_code ec;
  for (std::filesystem::recursive_directory_iterator it(folder, ec), end;
       !ec && it != end; it.increment(ec)) {
    if (it->path().extension() != kPicture) {
      continue;
    }
    std::string name =
        it->path().lexically_relative(folder).replace_extension().string();
    if (Has(source, name)) {
      names.push_back(std::move(name));
    }
  }
  std::sort(names.begin(), names.end());
  return names;
}

void ThemeCache::Clear(std::string_view source) const {
  if (root_.empty() || !ValidSource(source)) {
    return;
  }
  const std::filesystem::path folder = root_ / source;
  std::error_code ec;
  std::vector<std::filesystem::path> files, folders;
  for (std::filesystem::recursive_directory_iterator it(folder, ec), end;
       !ec && it != end; it.increment(ec)) {
    std::error_code type_ec;
    if (it->is_directory(type_ec)) {
      folders.push_back(it->path());
      continue;
    }
    const auto extension = it->path().extension();
    std::string name =
        it->path().lexically_relative(folder).replace_extension().string();
    if ((extension == kPicture || extension == kMissing) &&
        !File(source, name, kPicture).empty()) {
      files.push_back(it->path());
    }
  }
  for (const auto& file : files) {
    std::filesystem::remove(file, ec);
  }
  // Only the ones left empty go: remove() leaves the others.
  for (auto it = folders.rbegin(); it != folders.rend(); ++it) {
    std::filesystem::remove(*it, ec);
  }
}

}  // namespace app
}  // namespace xe
