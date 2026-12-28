/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <algorithm>
#include <cmath>
#include <deque>
#include <random>

#include "third_party/catch/include/catch.hpp"
#include "xenia/ui/metal/metal_present_pacer.h"

namespace xe {
namespace ui {
namespace metal {
namespace test {

namespace {

struct Shown {
  double uneven, fps;
};

// A display with three drawables, showing frames that are ready up to `jitter`
// seconds late. The game's clock is not the display's: `phase` is how far into
// a refresh its frames fall, and it drifts by 50 millionths.
Shown Play(double fps, double hz, double jitter, double phase, bool paced) {
  std::mt19937 random(7);
  std::uniform_real_distribution<double> late(0.0, jitter);
  PresentPacer pacer;
  PresentPacingStats stats;
  std::deque<double> queued;
  double clock = phase / hz, last = 0.0, hold_before = 0.0, blocked = 0.0;
  double first = 0.0;
  constexpr int kFrames = 1500;
  for (int i = 0; i < kFrames; ++i) {
    clock += 1.00005 / fps;
    double ready = clock + late(random);
    const double hold = paced ? pacer.Hold(ready, hz, blocked) : 0.0;
    while (!queued.empty() && queued.front() <= ready) queued.pop_front();
    blocked = 0.0;
    if (queued.size() >= 2) {
      blocked = queued.front() - ready;
      ready = queued.front();
      queued.pop_front();
      clock = std::max(clock, ready - jitter);
    }
    const double earliest = std::max({ready, last + hold_before, last + 1e-6});
    const double shown = std::ceil(earliest * hz - 1e-6) / hz;
    hold_before = hold;
    queued.push_back(shown);
    if (i == 100) first = shown;
    if (i >= 100) stats.Add(shown, hz);
    last = shown;
  }
  return {stats.uneven(), (kFrames - 101) / (last - first)};
}

}  // namespace

TEST_CASE("frames share a fast display evenly", "[ui][present_pacer]") {
  double worst = 0.0;
  for (const double fps : {30.0, 60.0}) {
    double before = 0.0, after = 0.0;
    for (int i = 0; i < 10; ++i) {
      const double phase = i / 10.0;
      const Shown plain = Play(fps, 120.0, 0.006, phase, false);
      const Shown paced = Play(fps, 120.0, 0.006, phase, true);
      CAPTURE(fps, phase, plain.uneven, paced.uneven, plain.fps, paced.fps);
      // The game never runs slower for it.
      REQUIRE(paced.fps > plain.fps * 0.997);
      before += plain.uneven / 10;
      after += paced.uneven / 10;
      worst = std::max(worst, paced.uneven);
    }
    CAPTURE(fps, before, after, worst);
    REQUIRE(before > 0.2);
    REQUIRE(after < before / 5);
    WARN(fps << " fps: uneven " << before << " before, " << after
             << " after, worst " << worst);
  }
}

TEST_CASE("frames are left alone where holding would not help",
          "[ui][present_pacer]") {
  auto hold = [](double fps, double hz, double blocked = 0.0) {
    PresentPacer pacer;
    double held = 0.0;
    for (int i = 1; i <= 40; ++i) held = pacer.Hold(i / fps, hz, blocked);
    return held;
  };
  REQUIRE(hold(30, 120) == Approx(3.75 / 120));
  REQUIRE(hold(60, 120) == Approx(1.75 / 120));
  REQUIRE(hold(30, 120, 0.010) == Approx(2.75 / 120));
  // A 60 Hz display, one the frame rate does not divide, a game between rates.
  REQUIRE(hold(30, 60) == 0.0);
  REQUIRE(hold(60, 144) == 0.0);
  REQUIRE(hold(45, 120) == 0.0);
  REQUIRE(hold(120, 120) == 0.0);
  // After a pause it starts over.
  PresentPacer pacer;
  for (int i = 1; i <= 40; ++i) pacer.Hold(i / 30.0, 120, 0);
  REQUIRE(pacer.Hold(10.0, 120, 0) == 0.0);
}

}  // namespace test
}  // namespace metal
}  // namespace ui
}  // namespace xe
