/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/app/installed_content.h"

#include <algorithm>
#include <cctype>
#include <cstring>
#include <system_error>

#include "third_party/fmt/include/fmt/format.h"
#include "xenia/base/string_util.h"
#include "xenia/vfs/devices/xcontent_container_device.h"

namespace xe {
namespace app {

namespace {

namespace fs = std::filesystem;

constexpr const char* kDlcTypeHex = "00000002";
constexpr const char* kTitleUpdateTypeHex = "000B0000";

bool IsHexString(const std::string& value, size_t expected_length) {
  if (value.size() != expected_length) {
    return false;
  }
  for (unsigned char c : value) {
    if (!std::isxdigit(c)) {
      return false;
    }
  }
  return true;
}

std::string ToUpperAscii(std::string value) {
  for (char& c : value) {
    c = char(std::toupper(static_cast<unsigned char>(c)));
  }
  return value;
}

bool IsSafeFileName(const std::string& name) {
  if (name.empty() || name == "." || name == "..") {
    return false;
  }
  for (char c : name) {
    if (c == '/' || c == '\\' || c == '\0') {
      return false;
    }
  }
  return true;
}

std::optional<InstalledContentKind> ParseContentTypeHex(
    const std::string& hex, std::string* normalized_out = nullptr) {
  if (!IsHexString(hex, 8)) {
    return std::nullopt;
  }
  const std::string upper = ToUpperAscii(hex);
  if (upper == kDlcTypeHex) {
    if (normalized_out) *normalized_out = kDlcTypeHex;
    return InstalledContentKind::kDlc;
  }
  if (upper == kTitleUpdateTypeHex) {
    if (normalized_out) *normalized_out = kTitleUpdateTypeHex;
    return InstalledContentKind::kTitleUpdate;
  }
  return std::nullopt;
}

// Finds a child directory entry matching `target_upper` case-insensitively.
std::optional<fs::path> FindChildCaseInsensitive(
    const fs::path& dir, const std::string& target_upper,
    bool require_directory) {
  std::error_code ec;
  if (!fs::is_directory(dir, ec)) {
    return std::nullopt;
  }
  for (const auto& entry :
       fs::directory_iterator(dir, fs::directory_options::skip_permission_denied,
                              ec)) {
    if (ec) break;
    if (require_directory && !entry.is_directory(ec)) {
      continue;
    }
    const std::string name = xe::path_to_utf8(entry.path().filename());
    if (ToUpperAscii(name) == target_upper) {
      return entry.path();
    }
  }
  return std::nullopt;
}

uint64_t MeasurePathBytes(const fs::path& path) {
  std::error_code ec;
  if (fs::is_regular_file(path, ec)) {
    const auto sz = fs::file_size(path, ec);
    return ec ? 0u : uint64_t(sz);
  }
  if (!fs::is_directory(path, ec)) {
    return 0u;
  }
  uint64_t total = 0;
  for (const auto& entry : fs::recursive_directory_iterator(
           path, fs::directory_options::skip_permission_denied, ec)) {
    if (ec) {
      ec.clear();
      continue;
    }
    std::error_code file_ec;
    if (entry.is_regular_file(file_ec)) {
      const auto sz = entry.file_size(file_ec);
      if (!file_ec) {
        total += uint64_t(sz);
      }
    }
  }
  return total;
}

void ReadHeaderMetadata(const fs::path& header_or_package,
                        InstalledContentItem& item) {
  const auto header =
      vfs::XContentContainerDevice::ReadContainerHeader(header_or_package);
  if (!header || !header->content_header.is_magic_valid()) {
    return;
  }
  const auto& meta = header->content_metadata;
  std::u16string display = meta.display_name(XLanguage::kEnglish);
  if (display.empty()) {
    for (uint32_t lang = 1; lang <= uint32_t(XLanguage::kMaxLanguages);
         ++lang) {
      display = meta.display_name(static_cast<XLanguage>(lang));
      if (!display.empty()) break;
    }
  }
  const std::string display_utf8 = xe::string_util::trim(xe::to_utf8(display));
  if (!display_utf8.empty()) {
    item.name = display_utf8;
  }
  const std::string title_utf8 =
      xe::string_util::trim(xe::to_utf8(meta.title_name()));
  if (!title_utf8.empty()) {
    item.title_name = title_utf8;
  }

  static constexpr uint8_t kPngMagic[4] = {0x89, 'P', 'N', 'G'};
  const uint32_t thumb_size = meta.title_thumbnail_size.get();
  if (thumb_size >= sizeof(kPngMagic) &&
      thumb_size <= sizeof(meta.title_thumbnail) &&
      std::memcmp(meta.title_thumbnail, kPngMagic, sizeof(kPngMagic)) == 0) {
    item.title_icon.assign(meta.title_thumbnail,
                           meta.title_thumbnail + thumb_size);
  }
}

void RemoveDirectoryIfEmpty(const fs::path& dir) {
  std::error_code ec;
  if (fs::is_directory(dir, ec) && fs::is_empty(dir, ec) && !ec) {
    fs::remove(dir, ec);
  }
}

}  // namespace

std::vector<InstalledContentItem> ScanInstalledContent(
    const fs::path& content_root) {
  std::vector<InstalledContentItem> items;
  std::error_code ec;
  if (content_root.empty() || !fs::is_directory(content_root, ec)) {
    return items;
  }

  for (const auto& xuid_entry : fs::directory_iterator(
           content_root, fs::directory_options::skip_permission_denied, ec)) {
    if (ec) break;
    if (!xuid_entry.is_directory(ec)) continue;
    const std::string xuid_name = xe::path_to_utf8(xuid_entry.path().filename());
    if (!IsHexString(xuid_name, 16)) continue;
    const std::string xuid_upper = ToUpperAscii(xuid_name);

    for (const auto& title_entry : fs::directory_iterator(
             xuid_entry.path(), fs::directory_options::skip_permission_denied,
             ec)) {
      if (ec) {
        ec.clear();
        break;
      }
      if (!title_entry.is_directory(ec)) continue;
      const std::string title_name =
          xe::path_to_utf8(title_entry.path().filename());
      if (!IsHexString(title_name, 8)) continue;
      const std::string title_upper = ToUpperAscii(title_name);
      const uint32_t title_id =
          uint32_t(std::strtoul(title_upper.c_str(), nullptr, 16));
      if (!title_id) continue;

      const auto headers_dir =
          FindChildCaseInsensitive(title_entry.path(), "HEADERS", true);

      for (const auto& type_entry : fs::directory_iterator(
               title_entry.path(),
               fs::directory_options::skip_permission_denied, ec)) {
        if (ec) {
          ec.clear();
          break;
        }
        if (!type_entry.is_directory(ec)) continue;
        const std::string type_name =
            xe::path_to_utf8(type_entry.path().filename());
        std::string type_upper;
        const auto kind = ParseContentTypeHex(type_name, &type_upper);
        if (!kind) continue;

        std::optional<fs::path> header_type_dir;
        if (headers_dir) {
          header_type_dir =
              FindChildCaseInsensitive(*headers_dir, type_upper, true);
        }

        for (const auto& pkg_entry : fs::directory_iterator(
                 type_entry.path(),
                 fs::directory_options::skip_permission_denied, ec)) {
          if (ec) {
            ec.clear();
            break;
          }
          const std::string pkg_name =
              xe::path_to_utf8(pkg_entry.path().filename());
          if (!IsSafeFileName(pkg_name) || pkg_name[0] == '.') continue;
          const bool is_dir = pkg_entry.is_directory(ec);
          const bool is_file = !is_dir && pkg_entry.is_regular_file(ec);
          if (!is_dir && !is_file) continue;

          InstalledContentItem item;
          item.xuid = xuid_upper;
          item.title_id = title_id;
          item.title_id_hex = title_upper;
          item.kind = *kind;
          item.content_type_hex = type_upper;
          item.file_name = pkg_name;
          item.name = pkg_name;
          item.data_path = pkg_entry.path();

          if (header_type_dir) {
            const fs::path candidate_header = *header_type_dir / pkg_entry.path().filename();
            if (fs::is_regular_file(candidate_header, ec)) {
              item.header_path = candidate_header;
            }
          }

          if (!item.header_path.empty()) {
            ReadHeaderMetadata(item.header_path, item);
          } else if (is_file) {
            ReadHeaderMetadata(item.data_path, item);
          }

          item.bytes = MeasurePathBytes(item.data_path);
          if (!item.header_path.empty()) {
            item.bytes += MeasurePathBytes(item.header_path);
          }
          items.push_back(std::move(item));
        }
      }
    }
  }

  std::sort(items.begin(), items.end(),
            [](const InstalledContentItem& a, const InstalledContentItem& b) {
              if (a.title_id != b.title_id) return a.title_id < b.title_id;
              if (a.kind != b.kind) return a.kind < b.kind;
              const std::string a_name = xe::utf8::lower_ascii(a.name);
              const std::string b_name = xe::utf8::lower_ascii(b.name);
              if (a_name != b_name) return a_name < b_name;
              if (a.file_name != b.file_name) return a.file_name < b.file_name;
              return a.xuid < b.xuid;
            });
  return items;
}

std::optional<fs::path> ResolveInstalledContentPath(
    const fs::path& content_root, const InstalledContentKey& key,
    fs::path* out_header_path) {
  if (out_header_path) out_header_path->clear();
  if (content_root.empty() || !IsHexString(key.xuid, 16) ||
      !IsHexString(key.title_id, 8) || !IsSafeFileName(key.file_name)) {
    return std::nullopt;
  }
  std::string type_upper;
  if (!ParseContentTypeHex(key.content_type, &type_upper)) {
    return std::nullopt;
  }

  const auto xuid_dir =
      FindChildCaseInsensitive(content_root, ToUpperAscii(key.xuid), true);
  if (!xuid_dir) return std::nullopt;
  const auto title_dir =
      FindChildCaseInsensitive(*xuid_dir, ToUpperAscii(key.title_id), true);
  if (!title_dir) return std::nullopt;
  const auto type_dir =
      FindChildCaseInsensitive(*title_dir, type_upper, true);
  if (!type_dir) return std::nullopt;

  const fs::path data_path = *type_dir / xe::to_path(key.file_name);
  std::error_code ec;
  if (!fs::exists(data_path, ec) ||
      (!fs::is_directory(data_path, ec) &&
       !fs::is_regular_file(data_path, ec))) {
    return std::nullopt;
  }

  if (out_header_path) {
    if (const auto headers_dir =
            FindChildCaseInsensitive(*title_dir, "HEADERS", true)) {
      if (const auto header_type_dir =
              FindChildCaseInsensitive(*headers_dir, type_upper, true)) {
        const fs::path candidate = *header_type_dir / xe::to_path(key.file_name);
        if (fs::is_regular_file(candidate, ec)) {
          *out_header_path = candidate;
        }
      }
    }
  }
  return data_path;
}

bool DeleteInstalledContent(const fs::path& content_root,
                            const InstalledContentKey& key,
                            std::string* error_out) {
  fs::path header_path;
  const auto data_path =
      ResolveInstalledContentPath(content_root, key, &header_path);
  if (!data_path) {
    if (error_out) *error_out = "Installed content item not found";
    return false;
  }

  std::error_code ec;
  fs::remove_all(*data_path, ec);
  if (ec) {
    if (error_out) *error_out = ec.message();
    return false;
  }
  if (!header_path.empty()) {
    std::error_code header_ec;
    fs::remove(header_path, header_ec);
    const fs::path header_type_dir = header_path.parent_path();
    const fs::path headers_dir = header_type_dir.parent_path();
    RemoveDirectoryIfEmpty(header_type_dir);
    RemoveDirectoryIfEmpty(headers_dir);
  }

  const fs::path type_dir = data_path->parent_path();
  const fs::path title_dir = type_dir.parent_path();
  RemoveDirectoryIfEmpty(type_dir);
  RemoveDirectoryIfEmpty(title_dir);
  return true;
}

}  // namespace app
}  // namespace xe
