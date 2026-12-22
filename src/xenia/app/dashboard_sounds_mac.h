/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APP_DASHBOARD_SOUNDS_MAC_H_
#define XENIA_APP_DASHBOARD_SOUNDS_MAC_H_

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <string>
#include <vector>

namespace xe {
namespace app {

// The Blades dashboard's sounds are not shipped with the app. On request they
// are downloaded from a community sound pack ("Xbox 360 Blades" by squabbled,
// published on DeckThemes), checked against a pinned SHA-256, and unpacked
// into `folder` under the names the page asks for (focus.wav, select.wav...).
namespace dashboard_sounds {

// Where the pack comes from, for the page to credit.
extern const char* const kPackName;
extern const char* const kPackAuthor;
extern const char* const kPackSite;

// True when every sound the dashboard plays is in `folder`.
bool Present(const std::filesystem::path& folder);

// Downloads and installs the pack into `folder` in the background. `done` is
// called once, on a background thread, with an empty string on success or a
// short reason for the failure.
void Download(const std::filesystem::path& folder,
              std::function<void(std::string error)> done);

// Returns a copy of a PCM/IEEE-float RIFF WAVE buffer whose fmt chunk
// sampleRate and byteRate are scaled by |rate| (clamped to [0.5, 2.0]) for
// clean varispeed pitch shifting via CoreAudio/NSSound. Returns an empty vector
// if |data| is not a valid PCM/float WAV.
std::vector<uint8_t> ResamplePcmWavHeader(const uint8_t* data, size_t size,
                                          double rate);

// Synthesizes a clean 2-note crystalline achievement unlock chime as a 48 kHz
// 16-bit mono PCM WAV buffer, used as an offline fallback when neither a
// custom notification_sound_path nor the downloaded dashboard_sounds pack is
// present.
std::vector<uint8_t> BuildFallbackAchievementChimeWav();

// Plays the achievement / guest notification chime on macOS.
// Resolution order:
//   1. |custom_path| (cvars::notification_sound_path) if non-empty & exists;
//      passing "none" or "off" silences the chime explicitly.
//   2. |sounds_folder|/achievement.wav or |sounds_folder|/notify.wav from the
//      downloaded Xbox 360 Blades pack.
//   3. Synthesized fallback chime if the pack has not been downloaded yet.
// Safe to call from any thread; dispatches NSSound playback to the main queue.
void PlayAchievementSound(const std::filesystem::path& sounds_folder,
                          const std::string& custom_path, float gain);

}  // namespace dashboard_sounds
}  // namespace app
}  // namespace xe

#endif  // XENIA_APP_DASHBOARD_SOUNDS_MAC_H_
