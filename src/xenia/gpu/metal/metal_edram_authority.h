/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_EDRAM_AUTHORITY_H_
#define XENIA_GPU_METAL_METAL_EDRAM_AUTHORITY_H_

#include <algorithm>
#include <array>
#include <cstdint>
#include <vector>

#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace metal {

// Parses the strict 0/1 environment contract used by Metal pipeline gates.
// Unset inherits the caller's default; exact 1 enables, while exact 0 and
// malformed values disable so unsupported configuration never turns on by
// accident.
inline bool ParseMetalEnvironmentFlag(const char* value,
                                      bool default_enabled) {
  if (!value) {
    return default_enabled;
  }
  return value[0] == '1' && value[1] == '\0';
}

// A user-facing Metal switch: the config option (cvar) decides, unless the
// matching XE_METAL_* environment variable is set, which then overrides it with
// the strict contract above (exact 1 on, exact 0 / malformed off). Keeps the
// developer rollbacks and test harnesses working unchanged.
inline bool MetalSwitchEnabled(bool config_value, const char* env_value) {
  return ParseMetalEnvironmentFlag(env_value, config_value);
}

// Returns the smallest top-aligned texture height containing every pixel whose
// physical tile may be below end_tiles. Range shaders retain their exact
// start/end guards; this only avoids dispatching rows that are guaranteed to be
// beyond the operation. The result is clamped to the allocated texture.
// `scale_y` is the vertical draw resolution scale: texture rows are host rows.
inline uint32_t ComputeCanonicalRangeTextureHeight(
    uint32_t base_tiles, uint32_t pitch_tiles, uint32_t msaa_y_shift,
    uint32_t end_tiles, uint32_t texture_height, uint32_t scale_y = 1) {
  if (!pitch_tiles || end_tiles <= base_tiles || !texture_height) {
    return 0u;
  }
  uint64_t local_end_tiles = uint64_t(end_tiles) - base_tiles;
  uint64_t tile_rows =
      (local_end_tiles + pitch_tiles - 1u) / pitch_tiles;
  uint64_t pixel_rows =
      ((uint64_t(tile_rows) * xenos::kEdramTileHeightSamples) >> msaa_y_shift) *
      scale_y;
  return uint32_t(std::min<uint64_t>(pixel_rows, texture_height));
}

// Returns the top-aligned texture height every pixel of which lies in a
// physical tile row strictly above the row holding start_tiles: rows a range
// operation can skip from the top. Pairs with
// ComputeCanonicalRangeTextureHeight to bound a range operation to the rows
// [start, end) can touch. The range shaders keep their exact start/end guards.
inline uint32_t ComputeCanonicalRangeTextureRowStart(
    uint32_t base_tiles, uint32_t pitch_tiles, uint32_t msaa_y_shift,
    uint32_t start_tiles, uint32_t texture_height, uint32_t scale_y = 1) {
  if (!pitch_tiles || start_tiles <= base_tiles || !texture_height) {
    return 0u;
  }
  uint64_t tile_rows = (uint64_t(start_tiles) - base_tiles) / pitch_tiles;
  uint64_t pixel_rows =
      ((tile_rows * xenos::kEdramTileHeightSamples) >> msaa_y_shift) * scale_y;
  return uint32_t(std::min<uint64_t>(pixel_rows, texture_height));
}

// Submission-ordered authority for the physical EDRAM tile space. This class
// deliberately contains no Metal objects: it decides which exact overlapping
// intervals need attachment->canonical packing or canonical->attachment
// materialization; MetalRenderTargetCache encodes those operations in order.
//
// Only one clean attachment cache is remembered per tile. Forgetting an older
// clean cache may cause an extra materialize, but can never return stale data.
//
// EDRAM addressing is circular (see xenos.h): a render target may extend past
// the last tile and continue at tile 0, as 4D5307F1's 2x MSAA depth buffer
// does. The ranges taken here are therefore of the render target's own tiles,
// up to one EDRAM long, with the part past the last tile wrapping to tile 0;
// the returned operations are always within [0, kEdramTileCount).
class MetalEdramAuthorityTracker {
 public:
  using AttachmentId = uint64_t;

  enum class Location : uint8_t {
    kUnknown,
    kCanonical,
    kAttachment,
  };

  enum class SyncKind : uint8_t {
    kPackToCanonical,
    kMaterializeFromCanonical,
  };

  struct TileState {
    Location location = Location::kUnknown;
    AttachmentId authority_attachment = 0;
    AttachmentId clean_attachment = 0;
    uint64_t submission_order = 0;
    // If not 0, the authority attachment only holds the tile's pixels to the
    // left of this column of the attachment, and canonical has the newest value
    // of the others: a surface narrower than its pitch ends within the last
    // tile of each row, and clearing it leaves the rest of that tile alone.
    uint16_t split_x = 0;
    uint16_t split_pitch = 0;
    uint16_t split_column = 0;  // of the tile in the attachment, in tiles

    // The attachment holding the newest value of the whole tile, if any.
    AttachmentId newest_attachment() const {
      return newest_attachment(UINT32_MAX);
    }
    // The same, for the pixels to the left of column `right` of the attachment.
    AttachmentId newest_attachment(uint32_t right) const {
      return split_x && right > split_x ? 0 : any_newest_attachment();
    }
    // The attachment holding the newest value of any pixel of the tile.
    AttachmentId any_newest_attachment() const {
      return location == Location::kAttachment  ? authority_attachment
             : location == Location::kCanonical ? clean_attachment
                                                : 0;
    }
  };

  struct SyncOperation {
    SyncKind kind;
    AttachmentId attachment;
    uint32_t start_tiles;
    uint32_t end_tiles;
    uint64_t producer_order;
    uint64_t consumer_order;
    // For a pack, the column of the attachment it ends at, 0 for all.
    uint32_t split_x = 0;
  };

  void ResetUnknown() {
    tiles_.fill(TileState{});
    has_split_tiles_ = false;
    ++version_;
  }

  // Bumped by every change to tile state EXCEPT an attachment re-stamping the
  // submission order of tiles it already holds as authority and clean cache
  // (every ordinary draw into an unchanged render target). With order stamps
  // drawn from one strictly increasing counter, SynchronizeAttachment(A, r)
  // is a no-op -- no operations, no state change -- whenever the version
  // still equals its value right after the previous SynchronizeAttachment(A,
  // r): that sync left every tile of r either A's authority or canonical and
  // clean for A, and a re-stamp by A keeps it so.
  uint64_t version() const { return version_; }

  // Drops every cached reference to a replaced or retired working view. The
  // caller should synchronize canonical first; if an attachment is still the
  // authority, conservatively make those tiles unknown rather than retain a
  // pointer to content that no longer exists.
  void InvalidateAttachment(AttachmentId attachment) {
    if (!attachment) {
      return;
    }
    bool changed = false;
    for (TileState& state : tiles_) {
      if (state.location == Location::kAttachment &&
          state.authority_attachment == attachment) {
        state.location = Location::kUnknown;
        state.authority_attachment = 0;
        state.clean_attachment = 0;
        state.split_x = 0;
        changed = true;
      } else if (state.clean_attachment == attachment) {
        state.clean_attachment = 0;
        changed = true;
      }
    }
    if (changed) {
      ++version_;
    }
  }

  void MarkCanonical(uint32_t start_tiles, uint32_t end_tiles,
                     uint64_t submission_order) {
    bool changed = false;
    auto mark = [&](uint32_t start, uint32_t end) {
      for (uint32_t tile = start; tile < end; ++tile) {
        TileState& state = tiles_[tile];
        if (submission_order < state.submission_order) {
          continue;
        }
        state.location = Location::kCanonical;
        state.authority_attachment = 0;
        // A canonical write invalidates every previously materialized view.
        state.clean_attachment = 0;
        state.split_x = 0;
        state.submission_order = submission_order;
        changed = true;
      }
    };
    ForEachPhysicalRange(start_tiles, end_tiles, mark);
    if (changed) {
      ++version_;
    }
  }

  // `keep_split` for a write to the pixels the attachment already holds.
  void MarkAttachment(AttachmentId attachment, uint32_t start_tiles,
                      uint32_t end_tiles, uint64_t submission_order,
                      bool keep_split = false) {
    if (!attachment) {
      return;
    }
    bool changed = false;
    auto mark = [&](uint32_t start, uint32_t end) {
      for (uint32_t tile = start; tile < end; ++tile) {
        TileState& state = tiles_[tile];
        if (submission_order < state.submission_order) {
          continue;
        }
        if (state.location != Location::kAttachment ||
            state.authority_attachment != attachment ||
            state.clean_attachment != attachment) {
          changed = true;
          state.split_x = 0;
        }
        if (state.split_x && !keep_split) {
          changed = true;
          state.split_x = 0;
        }
        state.location = Location::kAttachment;
        state.authority_attachment = attachment;
        state.clean_attachment = attachment;
        state.submission_order = submission_order;
      }
    };
    ForEachPhysicalRange(start_tiles, end_tiles, mark);
    if (changed) {
      ++version_;
    }
  }

  // Makes the attachment, `pitch` tiles wide from tile `base`, hold only the
  // pixels of the tile to the left of column `split_x`. Canonical must be
  // current for the others.
  void MarkAttachmentSplit(AttachmentId attachment, uint32_t tile,
                           uint32_t split_x, uint32_t base, uint32_t pitch,
                           uint64_t submission_order) {
    MarkAttachment(attachment, tile, tile + 1, submission_order,
                   /*keep_split=*/true);
    TileState& state = tiles_[tile];
    if (state.split_x != split_x) {
      state.split_x = uint16_t(split_x);
      state.split_pitch = uint16_t(pitch);
      state.split_column = uint16_t((tile - base) % pitch);
      has_split_tiles_ = true;
      ++version_;
    }
  }

  // Whether tiles may have been split, until everything is forgotten.
  bool has_split_tiles() const { return has_split_tiles_; }

  // Makes canonical current for the requested interval. Only tiles whose
  // newest value resides in an attachment generate pack operations; unknown
  // and already-canonical tiles are untouched.
  std::vector<SyncOperation> SynchronizeCanonical(
      uint32_t start_tiles, uint32_t end_tiles, uint64_t consumer_order) {
    std::vector<SyncOperation> operations;
    auto pack = [&](uint32_t start, uint32_t end) {
      SynchronizeCanonicalImpl(start, end, consumer_order,
                               /*compatible_attachment=*/0, 0, nullptr,
                               operations);
    };
    ForEachPhysicalRange(start_tiles, end_tiles, pack);
    return operations;
  }

  // Makes `attachment` a clean working view for the requested interval. Dirty
  // values in any other attachment are packed first, then only canonical tiles
  // not already cached by this attachment are materialized. Returned operation
  // order is therefore directly encodable in one Metal command stream.
  //
  // Only the pixels to the left of column `right` of the attachment are needed.
  // If that leaves tiles split, `right_limit` is lowered to the first column
  // that isn't synchronized.
  std::vector<SyncOperation> SynchronizeAttachment(
      AttachmentId attachment, uint32_t start_tiles, uint32_t end_tiles,
      uint64_t consumer_order, uint32_t right = UINT32_MAX,
      uint32_t* right_limit = nullptr) {
    if (!attachment) {
      return {};
    }
    // Every pack first, then every materialize, also across the wrap.
    std::vector<SyncOperation> operations;
    auto pack = [&](uint32_t start, uint32_t end) {
      SynchronizeCanonicalImpl(start, end, consumer_order, attachment, right,
                               right_limit, operations);
    };
    ForEachPhysicalRange(start_tiles, end_tiles, pack);
    bool materialized_any = false;
    auto materialize = [&](uint32_t start, uint32_t end) {
      for (uint32_t tile = start; tile < end;) {
        TileState& state = tiles_[tile];
        if (state.location != Location::kCanonical ||
            state.clean_attachment == attachment ||
            state.submission_order > consumer_order) {
          ++tile;
          continue;
        }
        uint64_t producer_order = state.submission_order;
        uint32_t operation_end = tile + 1;
        while (operation_end < end) {
          const TileState& next = tiles_[operation_end];
          if (next.location != Location::kCanonical ||
              next.clean_attachment == attachment ||
              next.submission_order > consumer_order) {
            break;
          }
          producer_order = producer_order > next.submission_order
                               ? producer_order
                               : next.submission_order;
          ++operation_end;
        }
        operations.push_back({SyncKind::kMaterializeFromCanonical, attachment,
                              tile, operation_end, producer_order,
                              consumer_order});
        for (uint32_t materialized = tile; materialized < operation_end;
             ++materialized) {
          TileState& materialized_state = tiles_[materialized];
          materialized_state.clean_attachment = attachment;
          materialized_state.submission_order = consumer_order;
        }
        materialized_any = true;
        tile = operation_end;
      }
    };
    ForEachPhysicalRange(start_tiles, end_tiles, materialize);
    if (materialized_any) {
      ++version_;
    }
    return operations;
  }

  const TileState& tile(uint32_t index) const { return tiles_[index]; }

 private:
  // Appends the packs for [start_tiles, end_tiles), within one EDRAM, to
  // `operations`.
  void SynchronizeCanonicalImpl(uint32_t start_tiles, uint32_t end_tiles,
                                uint64_t consumer_order,
                                AttachmentId compatible_attachment,
                                uint32_t right, uint32_t* right_limit,
                                std::vector<SyncOperation>& operations) {
    bool packed_any = false;
    for (uint32_t tile = start_tiles; tile < end_tiles;) {
      TileState& state = tiles_[tile];
      if (state.location != Location::kAttachment ||
          (state.authority_attachment == compatible_attachment &&
           (!state.split_x || right <= state.split_x)) ||
          state.submission_order > consumer_order) {
        if (state.split_x && right_limit &&
            state.location == Location::kAttachment &&
            state.authority_attachment == compatible_attachment) {
          *right_limit = std::min(*right_limit, uint32_t(state.split_x));
        }
        ++tile;
        continue;
      }
      const AttachmentId source = state.authority_attachment;
      // One pack ends at one column, so all tiles in the column of a split tile
      // must be split there, and none may be to the right of it.
      uint32_t split_x = state.split_x;
      uint32_t split_tile = tile;
      uint64_t producer_order = state.submission_order;
      uint32_t operation_end = tile + 1;
      while (operation_end < end_tiles) {
        const TileState& next = tiles_[operation_end];
        if (next.location != Location::kAttachment ||
            next.authority_attachment != source ||
            next.submission_order > consumer_order ||
            (source == compatible_attachment && next.split_x == 0)) {
          break;
        }
        if (next.split_x) {
          if (split_x ? next.split_x != split_x ||
                            (operation_end - split_tile) %
                                tiles_[split_tile].split_pitch
                      : operation_end - tile > next.split_column) {
            break;
          }
          split_x = next.split_x;
          split_tile = operation_end;
        } else if (split_x) {
          const TileState& split = tiles_[split_tile];
          if ((split.split_column + operation_end - split_tile) %
                  split.split_pitch >=
              split.split_column) {
            break;
          }
        }
        producer_order =
            producer_order > next.submission_order ? producer_order
                                                   : next.submission_order;
        ++operation_end;
      }
      operations.push_back({SyncKind::kPackToCanonical, source, tile,
                            operation_end, producer_order, consumer_order,
                            split_x});
      for (uint32_t packed = tile; packed < operation_end; ++packed) {
        TileState& packed_state = tiles_[packed];
        packed_state.location = Location::kCanonical;
        packed_state.authority_attachment = 0;
        packed_state.clean_attachment = packed_state.split_x ? 0 : source;
        packed_state.split_x = 0;
        packed_state.submission_order = consumer_order;
      }
      packed_any = true;
      tile = operation_end;
    }
    if (packed_any) {
      ++version_;
    }
  }
  // Calls `function(start, end)` for the parts of [start_tiles, end_tiles) in
  // [0, kEdramTileCount): the range, at most one EDRAM long, from its start
  // wrapped into the EDRAM, continuing at tile 0 past the last tile.
  template <typename Function>
  static void ForEachPhysicalRange(uint32_t start_tiles, uint32_t end_tiles,
                                   Function&& function) {
    if (end_tiles <= start_tiles) {
      return;
    }
    const uint32_t length =
        std::min(end_tiles - start_tiles, xenos::kEdramTileCount);
    const uint32_t start = start_tiles & (xenos::kEdramTileCount - 1);
    const uint32_t first_length =
        std::min(length, xenos::kEdramTileCount - start);
    function(start, start + first_length);
    if (first_length < length) {
      function(uint32_t(0), length - first_length);
    }
  }

  std::array<TileState, xenos::kEdramTileCount> tiles_{};
  uint64_t version_ = 0;
  bool has_split_tiles_ = false;
};

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_EDRAM_AUTHORITY_H_
