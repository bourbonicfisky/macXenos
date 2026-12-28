/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APP_BLADES_MODEL_H_
#define XENIA_APP_BLADES_MODEL_H_

#include <chrono>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <map>
#include <set>
#include <string>
#include <vector>

#include "xenia/app/installed_content.h"

namespace xe {
namespace app {

class EmulatorWindow;
class StateWriter;

// The Preferences blades' view of the emulator (src/xenia/app/blades_ui).
//
// The page shows whatever BuildStateJson() describes and sends every change
// back as a small JSON message, which HandleMessage() applies: config
// settings (cvars) are overridden and saved at once, the console's own
// settings (XConfig) are written while no title holds them, and controller
// slots, bindings and hotkeys go to the input system and the emulator window.
// Nothing about the page's layout lives here; this is only state and actions.
class BladesModel {
 public:
  explicit BladesModel(EmulatorWindow& window);

  // Everything the page reads, as one JSON object (see native.ts).
  std::string BuildStateJson();

  enum class Result {
    kNone,      // Nothing changed that the page doesn't already show.
    kPush,      // Send the page the new state.
    kClose,     // The page asked to close Preferences.
    kRelaunch,  // Restart the running title (after the page has closed).
    kCloseThen,  // Close, then run TakeDeferred() (launching a game, a picker).
  };
  Result HandleMessage(const std::string& json);

  // Called a few times a second while the page is open. True when a
  // controller came or went, or a button capture finished, so the page needs
  // the new state.
  bool Poll();

  // Ends a button capture left running when the page closes.
  void CancelCapture();

  // The action a kCloseThen result runs once Preferences has closed.
  std::function<void()> TakeDeferred() { return std::move(deferred_); }

  // True when a startup-only setting (e.g. draw_resolution_scale_x/y, gpu,
  // hid, apu) has changed since the first Preferences snapshot of this process,
  // so launching a title needs a process re-exec to pick it up.
  bool HasRestartRequiredSettingChanges() const;

  // Drops the cached scan of content_root so the next BuildStateJson rescans
  // installed DLC and title updates.
  void InvalidateInstalledContent() { installed_content_loaded_ = false; }

 private:
  // The games the signed-in profiles have played: their title IDs by
  // lower-case name (for history recorded before IDs were kept) and the first
  // player's achievements and gamerscore in each.
  struct PlayedTitles {
    struct Progress {
      uint32_t unlocked, total, score, max_score;
    };
    std::map<std::string, uint32_t> ids_by_name;
    std::map<uint32_t, Progress> progress;
  };

  // BuildStateJson's sections, each writing its own keys.
  void WriteRenderer(StateWriter& w);
  void WriteSettings(StateWriter& w);
  void WriteControllers(StateWriter& w);
  void WriteConsole(StateWriter& w);
  PlayedTitles CollectPlayedTitles();
  void WriteTitles(StateWriter& w, const PlayedTitles& played);
  void WriteAchievements(StateWriter& w);
  void WriteMusicPlayer(StateWriter& w);
  void WriteAudioOutputs(StateWriter& w);
  void WriteAudioInputs(StateWriter& w);
  void WriteKinect(StateWriter& w);
  void WriteProfiles(StateWriter& w);
  void WriteApp(StateWriter& w);

  std::string ControllersFingerprint();
  std::string AudioOutputsFingerprint();
  std::string AudioInputsFingerprint();
  std::string KinectFingerprint();

  // A profile's games, gamerscore and achievements, as its gamercard shows
  // them. Read from the profile while it is signed in, and remembered
  // (profile_stats.toml in the storage root) so a signed-out profile still
  // shows its last ones.
  struct ProfileStats {
    uint32_t games = 0;
    uint32_t gamerscore = 0;
    uint32_t achievements = 0;
    bool operator==(const ProfileStats&) const = default;
  };
  const ProfileStats* StatsFor(uint64_t xuid);
  // A profile's folder, and setting its gamer picture (both sizes) from one
  // the page names.
  std::filesystem::path ProfileFolder(uint64_t xuid);
  void SetProfilePicture(uint64_t xuid, const std::string& picture);
  void LoadProfileStats();
  void SaveProfileStats();
  const std::vector<InstalledContentItem>& EnsureInstalledContent();
  std::filesystem::path ResolveFolderSettingPath(const std::string& name) const;

  std::map<uint64_t, ProfileStats> profile_stats_;
  std::set<uint64_t> saved_achievement_icons_;
  // The gamer-picture download's progress last sent to the page, in tenths
  // of a percent, so Poll pushes as it moves.
  int gamer_pictures_progress_sent_ = -1;
  bool profile_stats_loaded_ = false;
  bool installed_content_loaded_ = false;
  std::vector<InstalledContentItem> installed_content_;

  EmulatorWindow& window_;
  // Each setting's saved form when Preferences first opened, so the page can
  // tell which next-launch settings have changed since (native.ts `changed`).
  std::map<std::string, std::string> baseline_;
  std::string capturing_output_;
  int capturing_slot_ = -1;
  std::string last_controllers_;
  std::string texture_job_sent_;
  std::string last_audio_outputs_;
  std::string last_audio_inputs_;
  std::string last_kinect_;
  bool last_speaker_test_running_ = false;
  int last_speaker_test_channel_ = -1;
  int last_speaker_test_mode_ = 0;
  bool last_speaker_test_requested_ac3_ = false;
  std::chrono::steady_clock::time_point last_kinect_probe_{};
  std::function<void()> deferred_;
};

}  // namespace app
}  // namespace xe

#endif  // XENIA_APP_BLADES_MODEL_H_
