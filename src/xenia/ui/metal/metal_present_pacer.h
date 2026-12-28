/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_UI_METAL_METAL_PRESENT_PACER_H_
#define XENIA_UI_METAL_METAL_PRESENT_PACER_H_

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <string>

namespace xe {
namespace ui {
namespace metal {

// How long each guest frame should stay on a display faster than the game.
//
// A frame goes up at the first refresh after it is ready. At 60 Hz a 30 fps
// game's frames nearly always last two refreshes; at 120 Hz a few milliseconds
// more or less make it three, four or five, which looks like stutter. Holding
// each for its whole share keeps them at four.
class PresentPacer {
 public:
  void Reset() { count_ = 0; }

  // Called once for each new guest frame. `blocked` is how long the previous
  // one waited for a drawable. Returns the least time the frame is to stay up,
  // 0 to leave it alone.
  double Hold(double now, double display_hz, double blocked) {
    if (count_ && (now <= last_ || now - last_ > kLongestGap)) {
      Reset();
    }
    last_ = now;
    arrivals_[count_++ % kWindow] = now;
    if (display_hz < kLeastHz || count_ < kWindow) {
      return 0.0;
    }
    // The mean over the window: single frames are early and late by design.
    const double interval =
        (now - arrivals_[count_ % kWindow]) / double(kWindow - 1);
    for (const double fps : {30.0, 60.0}) {
      if (std::abs(interval * fps - 1.0) > kTolerance) {
        continue;
      }
      const double share = display_hz / fps;
      double refreshes = std::round(share);
      if (std::abs(share - refreshes) > 0.02 * refreshes) {
        return 0.0;
      }
      // Frames are queuing up, so one goes by sooner to catch up rather than
      // hold the game back.
      if (blocked > kBlocked) {
        refreshes -= 1.0;
      }
      // Short of the last refresh, so that it is not missed by a hair.
      return (refreshes - 0.25) / display_hz;
    }
    return 0.0;
  }

 private:
  static constexpr size_t kWindow = 16;
  static constexpr double kLeastHz = 90.0;
  static constexpr double kLongestGap = 0.1;
  static constexpr double kTolerance = 0.06;
  static constexpr double kBlocked = 0.004;

  std::array<double, kWindow> arrivals_{};
  size_t count_ = 0;
  double last_ = 0.0;
};

// Counts how many refreshes each frame was really on screen.
class PresentPacingStats {
 public:
  static constexpr uint32_t kFrames = 300;

  // `presented` is when a new guest frame appeared. Returns true when a report
  // is due.
  bool Add(double presented, double display_hz) {
    if (last_ > 0.0 && presented > last_ && presented - last_ < 0.25) {
      const long refreshes =
          std::lround((presented - last_) * std::max(display_hz, 1.0));
      ++shown_[std::clamp<long>(refreshes, 0, long(shown_.size()) - 1)];
      ++frames_;
    }
    last_ = presented;
    return frames_ >= kFrames;
  }

  // Share of frames not shown for the most common number of refreshes.
  double uneven() const {
    return frames_ ? 1.0 - double(*std::max_element(shown_.begin(),
                                                    shown_.end())) /
                               double(frames_)
                   : 0.0;
  }

  // "3:12 4:270 5:18", and starts over.
  std::string Take() {
    std::string text;
    for (size_t i = 0; i < shown_.size(); ++i) {
      if (shown_[i]) {
        text += (text.empty() ? "" : " ") + std::to_string(i) +
                (i + 1 == shown_.size() ? "+:" : ":") +
                std::to_string(shown_[i]);
      }
    }
    shown_.fill(0);
    frames_ = 0;
    return text;
  }

 private:
  std::array<uint32_t, 13> shown_{};
  uint32_t frames_ = 0;
  double last_ = 0.0;
};

}  // namespace metal
}  // namespace ui
}  // namespace xe

#endif  // XENIA_UI_METAL_METAL_PRESENT_PACER_H_
