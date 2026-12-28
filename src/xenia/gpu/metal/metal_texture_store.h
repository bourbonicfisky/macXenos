/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_TEXTURE_STORE_H_
#define XENIA_GPU_METAL_METAL_TEXTURE_STORE_H_

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

namespace xe::gpu::metal {

// The textures macXenos makes and saves, in sets:
//   <root>/<Game> [<TITLEID>]/generated/<upscaler>/   upscaled textures
//   <root>/<Game> [<TITLEID>]/dumps/, captures/       exported originals
// Imported packs (<Game>/packs/) are the user's and are never listed here.
//
// Two empty marker files in a set's folder carry its state, so it moves with
// the folder: ".last-used" (its time stamp) and ".keep".

// What saving may do at the moment, for the dashboard.
enum class TextureSaving {
  kOn,
  kStoppedAtLimit,  // Everything else is in use or kept.
  kStoppedLowDisk,
};
TextureSaving CurrentTextureSaving();

struct TextureSet {
  std::string title_folder;
  std::string title_name;
  std::string title_id;  // Eight hex digits, or empty.
  // The upscaler's folder under generated/, or "dumps" or "captures".
  std::string name;
  bool generated = false;
  bool keep = false;
  uint64_t bytes = 0;
  uint32_t files = 0;
  int64_t last_used = 0;  // Seconds since 1970.
};

// Free space that saving leaves on the disk.
constexpr uint64_t kTextureStoreDiskReserve = uint64_t(5) << 30;

// The folder under generated/ for a built-in upscaler. Each AI model has one
// of its own, so changing models never shows the earlier model's textures.
std::string GeneratedSetName(const std::string& canonical_filter,
                             const std::filesystem::path& coreml_model);
// Before 1.5 every AI model saved to "coreml-2x". Gives such a folder to the
// model in use, unless that has one already.
void AdoptSharedModelSet(const std::filesystem::path& title_folder,
                         const std::string& set_name);

std::vector<TextureSet> ScanTextureSets(const std::filesystem::path& root);

void MarkTextureSetUsed(const std::filesystem::path& set_folder);
bool SetTextureSetKeep(const std::filesystem::path& root,
                       const std::string& title_folder, const std::string& name,
                       bool keep);

// Deletes the files macXenos wrote to a set, and the folders this leaves
// empty. Returns the bytes freed; false in `ok` when files remain.
uint64_t RemoveTextureSet(const std::filesystem::path& root,
                          const std::string& title_folder,
                          const std::string& name, bool* ok = nullptr);

// The sets to delete to free `bytes`, the longest unused first: upscaled
// textures only, never one that is kept or the one in use.
std::vector<TextureSet> PlanTextureRemoval(std::vector<TextureSet> sets,
                                           uint64_t bytes,
                                           const std::string& title_folder,
                                           const std::string& name);

// Upscaled textures in memory, by when a draw last took them.
struct ReplacementUse {
  std::string id;
  uint64_t bytes = 0;
  int64_t last_used_ms = 0;
};
// Which to release for `bytes` more, the longest unused first. None that was
// used in the last `min_age_ms`; and none at all if that is not enough.
std::vector<std::string> PlanReplacementRelease(
    std::vector<ReplacementUse> uses, uint64_t bytes, int64_t now_ms,
    int64_t min_age_ms);

// Decides, for the one thread that saves a running game's textures, whether
// the next one may be saved, making room first if it can.
class TextureStoreBudget {
 public:
  // limit_bytes 0: no limit but the disk.
  TextureStoreBudget(std::filesystem::path root, std::string title_folder,
                     std::string name, uint64_t limit_bytes,
                     uint64_t disk_reserve = kTextureStoreDiskReserve);

  bool MaySave();
  void Saved(uint64_t bytes) { used_ += bytes; }

 private:
  uint64_t Excess() const;

  const std::filesystem::path root_;
  const std::string title_folder_, name_;
  const uint64_t limit_, disk_reserve_;
  uint64_t used_ = 0;
  bool scanned_ = false;
  // After running out, how many textures to pass over before looking again.
  uint32_t skip_ = 0;
};

}  // namespace xe::gpu::metal

#endif  // XENIA_GPU_METAL_METAL_TEXTURE_STORE_H_
