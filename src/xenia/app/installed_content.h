/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APP_INSTALLED_CONTENT_H_
#define XENIA_APP_INSTALLED_CONTENT_H_

#include <cstdint>
#include <filesystem>
#include <optional>
#include <string>
#include <vector>

namespace xe {
namespace app {

enum class InstalledContentKind {
  kDlc,          // 00000002 (XContentType::kMarketplaceContent)
  kTitleUpdate,  // 000B0000 (XContentType::kInstaller)
};

// A single installed DLC package or Title Update found under content_root.
struct InstalledContentItem {
  // Normalized uppercase hex folder names (16, 8, and 8 hex digits).
  std::string xuid;
  uint32_t title_id = 0;
  std::string title_id_hex;
  InstalledContentKind kind = InstalledContentKind::kDlc;
  std::string content_type_hex;  // "00000002" or "000B0000"
  // Package directory or file name inside <content_type>/.
  std::string file_name;
  // Display name from the package header, or file_name when absent.
  std::string name;
  // Parent title name from the package header, or empty when absent.
  std::string title_name;
  // Total bytes on disk (installed payload + companion header).
  uint64_t bytes = 0;
  std::filesystem::path data_path;
  std::filesystem::path header_path;
  // Optional PNG bytes from the package header's title thumbnail.
  std::vector<uint8_t> title_icon;
};

// Key identifying one installed package under content_root without accepting
// arbitrary host filesystem paths from UI messages.
struct InstalledContentKey {
  std::string xuid;
  std::string title_id;
  std::string content_type;
  std::string file_name;
};

// Scans content_root for installed DLC (00000002) and Title Updates (000B0000)
// across all 16-hex-digit XUID directories.
std::vector<InstalledContentItem> ScanInstalledContent(
    const std::filesystem::path& content_root);

// Validates `key` and resolves its installed payload path under `content_root`.
// If `out_header_path` is non-null, sets it to the companion header path if one
// exists on disk (or empty otherwise). Returns std::nullopt if the key is
// invalid or the package does not exist.
std::optional<std::filesystem::path> ResolveInstalledContentPath(
    const std::filesystem::path& content_root, const InstalledContentKey& key,
    std::filesystem::path* out_header_path = nullptr);

// Deletes an installed package (its payload and companion header, plus any
// empty parent folders left inside its title folder). Returns false if the key
// is invalid, not found, or removal fails.
bool DeleteInstalledContent(const std::filesystem::path& content_root,
                            const InstalledContentKey& key,
                            std::string* error_out = nullptr);

}  // namespace app
}  // namespace xe

#endif  // XENIA_APP_INSTALLED_CONTENT_H_
