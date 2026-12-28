/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// MetalEdramAuthorityTracker with tiles split between an attachment and
// canonical, against a model that has every pixel: random clears of a part of
// the width, draws and copies are done as the tracker's operations tell, and
// nothing that is read may be old.

#include <cstdint>
#include <random>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/metal/metal_edram_authority.h"

namespace xe {
namespace gpu {
namespace test {

namespace {

using Tracker = metal::MetalEdramAuthorityTracker;
constexpr uint32_t kWindow = 48;
constexpr uint32_t kTileWidth = 4;  // pixels, of one row

using Pixels = std::vector<uint32_t>;

struct Target {
  uint64_t id;
  uint32_t base, pitch, rows;
  Pixels pixels = Pixels(kWindow * kTileWidth);
  uint32_t end() const { return base + pitch * rows; }
  uint32_t column(uint32_t pixel) const {
    return (pixel / kTileWidth - base) % pitch * kTileWidth +
           pixel % kTileWidth;
  }
};

class Model {
 public:
  Tracker tracker;
  Pixels canonical = Pixels(kWindow * kTileWidth);
  Pixels newest = Pixels(kWindow * kTileWidth);
  std::vector<Target> targets = {
      {1, 0, 4, 10}, {2, 4, 5, 8}, {3, 20, 7, 4}, {4, 0, 12, 4}};
  uint64_t order = 0;
  uint32_t value = 0;
  uint32_t split_packs = 0;

  void Apply(const std::vector<Tracker::SyncOperation>& operations) {
    for (const auto& operation : operations) {
      Target& target = targets[operation.attachment - 1];
      const bool pack = operation.kind == Tracker::SyncKind::kPackToCanonical;
      split_packs += operation.split_x != 0;
      for (uint32_t i = operation.start_tiles * kTileWidth;
           i < operation.end_tiles * kTileWidth; ++i) {
        if (!pack) {
          target.pixels[i] = canonical[i];
        } else if (!operation.split_x || target.column(i) < operation.split_x) {
          canonical[i] = target.pixels[i];
        }
      }
    }
  }
  void Write(Target& target, uint32_t tile, uint32_t right) {
    for (uint32_t i = tile * kTileWidth; i < (tile + 1) * kTileWidth; ++i) {
      if (target.column(i) < right) {
        target.pixels[i] = newest[i] = ++value;
      }
    }
  }
  // Replaces what is to the left of a column, without a load.
  void Clear(Target& target, uint32_t right) {
    for (uint32_t tile = target.base; tile < target.end(); ++tile) {
      const uint32_t left = target.column(tile * kTileWidth);
      if (left + kTileWidth <= right) {
        Write(target, tile, right);
        tracker.MarkAttachment(target.id, tile, tile + 1, ++order);
      } else if (left < right) {
        Apply(tracker.SynchronizeCanonical(tile, tile + 1, ++order));
        Write(target, tile, right);
        tracker.MarkAttachmentSplit(target.id, tile, right, target.base,
                                    target.pitch, ++order);
      }
    }
  }
  // Loads what is to the left of a column, and changes it.
  void Draw(Target& target, uint32_t right) {
    uint32_t limit = UINT32_MAX;
    Apply(tracker.SynchronizeAttachment(target.id, target.base, target.end(),
                                        ++order, right, &limit));
    const uint64_t version = tracker.version();
    REQUIRE(tracker
                .SynchronizeAttachment(target.id, target.base, target.end(),
                                       ++order, right)
                .empty());
    REQUIRE(tracker.version() == version);
    REQUIRE(limit >= right);
    for (uint32_t i = target.base * kTileWidth; i < target.end() * kTileWidth;
         ++i) {
      if (target.column(i) < limit) {
        REQUIRE(target.pixels[i] == newest[i]);
      }
    }
    for (uint32_t tile = target.base; tile < target.end(); ++tile) {
      Write(target, tile, right);
    }
    tracker.MarkAttachment(target.id, target.base, target.end(), ++order,
                           /*keep_split=*/right != UINT32_MAX);
  }
  void ReadCanonical(uint32_t start, uint32_t end) {
    Apply(tracker.SynchronizeCanonical(start, end, ++order));
    for (uint32_t i = start * kTileWidth; i < end * kTileWidth; ++i) {
      REQUIRE(canonical[i] == newest[i]);
    }
  }
};

}  // namespace

TEST_CASE("EDRAM authority: split tiles never lose or bring back a pixel",
          "[metal][edram-authority][split]") {
  uint32_t split_packs = 0;
  for (uint32_t seed = 1; seed <= 300; ++seed) {
    std::mt19937 rng(seed);
    Model model;
    for (uint32_t step = 0; step < 200; ++step) {
      INFO("seed " << seed << " step " << step);
      Target& target = model.targets[rng() % model.targets.size()];
      const uint32_t right = 1 + rng() % (target.pitch * kTileWidth);
      const uint32_t start = rng() % kWindow;
      const uint32_t end = start + 1 + rng() % (kWindow - start);
      switch (rng() % 6) {
        case 0:
        case 1:
          model.Clear(target, right);
          break;
        case 2:
          model.Draw(target, UINT32_MAX);
          break;
        case 3:
          model.Draw(target, right);
          break;
        case 4:
          model.ReadCanonical(start, end);
          break;
        default:
          for (uint32_t i = start * kTileWidth; i < end * kTileWidth; ++i) {
            model.canonical[i] = model.newest[i] = ++model.value;
          }
          model.tracker.MarkCanonical(start, end, ++model.order);
      }
    }
    split_packs += model.split_packs;
  }
  REQUIRE(split_packs > 1000);
}

}  // namespace test
}  // namespace gpu
}  // namespace xe
