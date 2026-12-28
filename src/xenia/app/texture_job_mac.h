// App-managed native texture upscaling, one-click CoreML model installation,
// and community texture pack import. BSD license; see LICENSE.
#ifndef XENIA_APP_TEXTURE_JOB_MAC_H_
#define XENIA_APP_TEXTURE_JOB_MAC_H_

#include <filesystem>
#include <string>
#include <utility>
#include <vector>

namespace xe::app {

std::filesystem::path EffectiveTexturePackRoot();
std::string TextureJobState();
bool IsTextureJobRunning();
// Applies any cvar updates queued by completed one-click installs/imports on
// the UI thread. Returns true if any setting changed (caller should save/push).
bool ApplyPendingTextureSettings();
void StartTextureJob(const std::string& mode,
                     const std::filesystem::path& iso = {});
void CancelTextureJob();
void InstallUpscalerModel(const std::string& model_id);
void SelectUpscalerModel(const std::string& model_id);
void RemoveUpscalerModel(const std::string& model_id);
void PickAndImportTexturePack();
void ImportTexturePack(const std::filesystem::path& source_path);
void PickAndScanGameForTextures(bool upscale);
void ScanGameForTextures(const std::filesystem::path& game_path, bool upscale);
// Whether the storage limit leaves a game's textures alone.
void KeepTextureSet(const std::string& title_folder, const std::string& name,
                    bool keep);
void DeleteTextureCacheEntries(
    const std::vector<std::pair<std::string, std::string>>& entries);

}  // namespace xe::app

#endif  // XENIA_APP_TEXTURE_JOB_MAC_H_
