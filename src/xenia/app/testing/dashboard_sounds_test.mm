/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include <cstdint>
#include <cstring>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/app/dashboard_sounds_mac.h"
#include "xenia/ui/imgui_notification.h"

namespace xe {
namespace app {
namespace dashboard_sounds {
namespace {

uint32_t ReadLE32(const uint8_t* p) {
  return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

TEST_CASE("BuildFallbackAchievementChimeWav produces a valid NSSound WAV",
          "[dashboard_sounds]") {
  const std::vector<uint8_t> wav = BuildFallbackAchievementChimeWav();
  REQUIRE(wav.size() > 44);
  REQUIRE(std::memcmp(wav.data(), "RIFF", 4) == 0);
  REQUIRE(std::memcmp(wav.data() + 8, "WAVE", 4) == 0);
  REQUIRE(ReadLE32(wav.data() + 24) == 48000u);

  @autoreleasepool {
    NSData* data = [NSData dataWithBytes:wav.data() length:wav.size()];
    NSSound* sound = [[NSSound alloc] initWithData:data];
    REQUIRE(sound != nil);
    REQUIRE(sound.duration == Approx(0.58).margin(0.03));
  }
}

TEST_CASE("ResamplePcmWavHeader pitch-shifts WAV sample rate for NSSound",
          "[dashboard_sounds]") {
  const std::vector<uint8_t> base = BuildFallbackAchievementChimeWav();
  const double rates[] = {0.90, 1.00, 1.10, 1.21, 1.33, 1.46, 1.58};
  double prev_duration = 10.0;

  @autoreleasepool {
    for (double rate : rates) {
      const std::vector<uint8_t> shifted =
          ResamplePcmWavHeader(base.data(), base.size(), rate);
      REQUIRE(shifted.size() == base.size());
      const uint32_t expected_sr =
          static_cast<uint32_t>(std::llround(48000.0 * rate));
      REQUIRE(ReadLE32(shifted.data() + 24) == expected_sr);
      REQUIRE(ReadLE32(shifted.data() + 28) == expected_sr * 2u);

      NSData* data = [NSData dataWithBytes:shifted.data() length:shifted.size()];
      NSSound* sound = [[NSSound alloc] initWithData:data];
      REQUIRE(sound != nil);
      REQUIRE(sound.duration < prev_duration);
      prev_duration = sound.duration;
    }
  }

  // Reject invalid / truncated buffers safely.
  const uint8_t bogus[16] = {'N', 'O', 'P', 'E'};
  REQUIRE(ResamplePcmWavHeader(bogus, sizeof(bogus), 1.2).empty());
  REQUIRE(ResamplePcmWavHeader(nullptr, 0, 1.2).empty());
}

TEST_CASE("Notification size and background style cvars map cleanly",
          "[notifications]") {
  const std::string prev_size = cvars::notification_size;
  const std::string prev_bg = cvars::notification_background;

  cvars::notification_size = "small";
  REQUIRE(xe::ui::NotificationSizeScale() == Approx(0.80f));
  cvars::notification_size = "medium";
  REQUIRE(xe::ui::NotificationSizeScale() == Approx(1.00f));
  cvars::notification_size = "large";
  REQUIRE(xe::ui::NotificationSizeScale() == Approx(1.25f));
  cvars::notification_size = "unknown";
  REQUIRE(xe::ui::NotificationSizeScale() == Approx(1.00f));

  cvars::notification_background = "solid";
  auto solid = xe::ui::NotificationBackgroundOpacity();
  REQUIRE(solid.bg == Approx(1.0f));
  REQUIRE(solid.border == Approx(1.0f));

  cvars::notification_background = "translucent";
  auto trans = xe::ui::NotificationBackgroundOpacity();
  REQUIRE(trans.bg > 0.4f);
  REQUIRE(trans.bg < 0.8f);
  REQUIRE(trans.border > 0.3f);
  REQUIRE(trans.border < 0.8f);

  cvars::notification_background = "transparent";
  auto clear = xe::ui::NotificationBackgroundOpacity();
  REQUIRE(clear.bg == Approx(0.0f));
  REQUIRE(clear.border == Approx(0.0f));

  cvars::notification_size = prev_size;
  cvars::notification_background = prev_bg;
}

}  // namespace
}  // namespace dashboard_sounds
}  // namespace app
}  // namespace xe
