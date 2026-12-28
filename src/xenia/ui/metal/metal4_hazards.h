/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_UI_METAL_METAL4_HAZARDS_H_
#define XENIA_UI_METAL_METAL4_HAZARDS_H_

#include <algorithm>
#include <atomic>
#include <bitset>
#include <cstdint>
#include <mutex>
#include <set>
#include <unordered_map>
#include <vector>

namespace xe {
namespace ui {
namespace metal {

// Which earlier work an encoder has to wait for, which Metal 4 leaves to the
// application. A queue barrier makes one kind of stage wait for all work of
// another kind in earlier encoders, for the rest of the queue; so for every
// resource it is enough to know the last encoder that wrote and that read it
// in each kind of stage, and for every pair of kinds the last barrier.
//
// Pixels take the longest, and a barrier waits for those of every earlier pass.
// So each render encoder also updates a fence when its pixels are done, and
// what depends on them waits for the fences of the passes in question.

enum Metal4Stage : uint32_t {
  kMetal4Geometry,  // Vertex, object, mesh.
  kMetal4Pixels,    // Fragment, tile, attachments.
  kMetal4Compute,   // Dispatches, copies and all others.
  kMetal4Stages,
};

// Pairs of an earlier and a waiting stage, a bit each.
constexpr uint32_t Metal4Wait(uint32_t after, uint32_t before) {
  return uint32_t(1) << (before * kMetal4Stages + after);
}
constexpr uint32_t Metal4WaitsOf(uint32_t waits, uint32_t before) {
  return (waits >> (before * kMetal4Stages)) & ((1u << kMetal4Stages) - 1);
}
constexpr uint32_t kMetal4AllWaits =
    (1u << (kMetal4Stages * kMetal4Stages)) - 1;
// For what is before in the joined encoders (Metal4Hazards::BeginEncoder): a
// barrier inside the encoder, as a queue barrier is not for those.
constexpr uint32_t kMetal4InnerWait = kMetal4AllWaits + 1;

// Fences are used again after this many render encoders. A wait is for all
// earlier updates of a fence, so that is never too early.
constexpr uint32_t kMetal4FenceCount = 256;
using Metal4FenceSet = std::bitset<kMetal4FenceCount>;
// More are replaced with a barrier.
constexpr size_t kMetal4MaxFenceWaits = 8;

// Of large buffers, uses of a range are known by blocks of this size. (All of
// guest memory is one buffer: resolves write it and all vertices read it.)
constexpr uint64_t kMetal4BlockBytes = 256 * 1024;
constexpr uint64_t kMetal4RangedBufferBytes = 64 * 1024 * 1024;
// Longer ranges count as the whole buffer.
constexpr uint64_t kMetal4MaxRangeBlocks = 64;

// The last encoders to write and to read. Zero for none.
struct Metal4LastUse {
  uint64_t write[kMetal4Stages] = {};
  uint64_t read[kMetal4Stages] = {};
  // Of the passes whose pixels wrote it last, and read it since.
  Metal4FenceSet pixel_writes, pixel_reads;

  // Pixels or a dispatch write it, after all before: what waits for those
  // waits for the earlier pixels too. (Not so for geometry, which can be
  // declared without a draw.)
  void Overwrite() {
    write[kMetal4Pixels] = read[kMetal4Pixels] = 0;
    pixel_writes.reset();
    pixel_reads.reset();
  }

  // Of the pixels a use has to wait for, those after `barrier`.
  Metal4FenceSet PixelFences(bool for_write, uint64_t barrier) const {
    Metal4FenceSet fences;
    if (write[kMetal4Pixels] >= barrier) {
      fences |= pixel_writes;
    }
    if (for_write && read[kMetal4Pixels] >= barrier) {
      fences |= pixel_reads;
    }
    return fences;
  }
};

class Metal4Hazards;

// Of the committed command buffers. Encoders count up in the order of the
// queue.
class Metal4QueueHazards {
 public:
  // What a use after all that is committed has to wait for. `fences`, by the
  // waiting stage, gets those to wait for instead of the pixels' barriers.
  uint32_t Waits(const void* resource, uint32_t stages, bool write,
                 Metal4FenceSet* fences, uint64_t* commits_out,
                 uint64_t* next_out) {
    std::lock_guard<std::mutex> lock(mutex_);
    *commits_out = commits_;
    *next_out = next_;
    return WaitsLocked(resource, stages, write, fences, 0);
  }

  // For the next render encoder.
  uint32_t NextFence() { return next_fence_++ % kMetal4FenceCount; }

  // In the order of the queue. Returns the number to give End, and whether the
  // command buffer has to start with a barrier for everything, as another one
  // came in between that it did not know of when it was encoded. `opaque`:
  // later work waits for all of it.
  uint64_t Commit(const Metal4Hazards& command_buffer, bool opaque,
                  bool* barrier_out);

  // The GPU is done with it.
  void End(uint64_t first) {
    std::lock_guard<std::mutex> lock(mutex_);
    live_.erase(first);
  }

  size_t tracked() {
    std::lock_guard<std::mutex> lock(mutex_);
    return last_.size();
  }

 private:
  uint64_t OldestLive() const { return live_.empty() ? next_ : *live_.begin(); }

  // Pixels of encoders before `known_pixels` are waited for already.
  uint32_t WaitsLocked(const void* resource, uint32_t stages, bool write,
                       Metal4FenceSet* fences, uint64_t known_pixels) const {
    const auto it = last_.find(resource);
    const uint64_t oldest = OldestLive();
    uint32_t waits = 0;
    for (uint32_t after = 0; after < kMetal4Stages; ++after) {
      uint64_t last = opaque_;
      if (it != last_.end()) {
        last = std::max(last, it->second.write[after]);
        if (write) {
          last = std::max(last, it->second.read[after]);
        }
      }
      if (last < oldest || (after == kMetal4Pixels && last < known_pixels)) {
        continue;
      }
      for (uint32_t before = 0; before < kMetal4Stages; ++before) {
        const uint64_t barrier = barrier_[after][before];
        if (!(stages >> before & 1) || barrier > last) {
          continue;
        }
        if (fences && after == kMetal4Pixels &&
            (!opaque_ || barrier > opaque_ || opaque_ < oldest)) {
          fences[before] |=
              it->second.PixelFences(write, std::max(barrier, oldest));
        } else {
          waits |= Metal4Wait(after, before);
        }
      }
    }
    return waits;
  }

  std::atomic<uint32_t> next_fence_{0};
  std::mutex mutex_;
  std::unordered_map<const void*, Metal4LastUse> last_;
  // The encoder of the last barrier: work of `before` from it on waits for
  // work of `after` earlier than it.
  uint64_t barrier_[kMetal4Stages][kMetal4Stages] = {};
  uint64_t opaque_ = 0;
  uint64_t next_ = 1;
  uint64_t commits_ = 0;
  // The first encoder of each command buffer not finished.
  std::set<uint64_t> live_;
};

// Of a command buffer while it is encoded. The encoders count from 1.
class Metal4Hazards {
 public:
  struct Resource {
    const void* key = nullptr;
    Metal4LastUse last;
    // Before `encoder`, whose uses so far are looked up and noted below
    // (stages that read, then that write).
    Metal4LastUse before;
    uint64_t encoder = 0;
    uint32_t checked = 0, recorded = 0;
    // Uses whose waits for earlier command buffers are known.
    uint32_t known = 0;
    // Fences of earlier command buffers. Unlike a barrier, a wait for one is
    // only good for its encoder: later ones wait too, until it is overwritten.
    Metal4FenceSet outside;
    // Metal4LastUse::Overwrite, for earlier command buffers.
    bool overwritten = false;
    // Of a buffer that UseRange is for, its GPU address, otherwise 0. Then this
    // has the uses of all of it, and `ranges` those of any part.
    uint64_t start = 0;
    Resource* ranges = nullptr;
    // One of the latter.
    bool is_ranges = false;
  };

  void Reset(Metal4QueueHazards* queue) {
    queue_ = queue;
    resources_.clear();
    outside_.clear();
    std::fill_n(&barrier_[0][0], kMetal4Stages * kMetal4Stages, 0);
    for (Metal4FenceSet& waited : waited_) {
      waited.reset();
    }
    opaque_ = 0;
    encoder_ = 0;
    joined_from_ = 0;
    inner_ = 0;
    commits_ = UINT64_MAX;
  }

  // Lives until Reset.
  Resource* Find(const void* key) {
    Resource& resource = resources_[key];
    resource.key = key;
    return &resource;
  }

  // Returns the fence that a render encoder has to update after its pixels.
  // `joined`: goes on in the encoder of the one before, both for compute.
  uint32_t BeginEncoder(bool render = false, bool joined = false) {
    ++encoder_;
    if (!joined) {
      joined_from_ = encoder_;
      for (Metal4FenceSet& waited : waited_) {
        waited.reset();
      }
    }
    fence_ = render ? queue_->NextFence() : 0;
    return fence_;
  }

  // Something that waits for all before it and that all after it wait for.
  void Opaque() { opaque_ = ++encoder_; }

  // All before is done before anything after starts, without barriers.
  void Finished() {
    ++encoder_;
    std::fill_n(&barrier_[0][0], kMetal4Stages * kMetal4Stages, encoder_);
  }

  // The current encoder uses the resource in `stages` (bits). Returns the
  // waits that are missing, for which the caller encodes barriers. What uses
  // of one encoder need of each other is not looked at. With `fences`, one set
  // for each waiting stage: gets those to wait for as well, and fewer barriers
  // are needed.
  uint32_t Use(Resource* resource, uint32_t stages, bool write,
               Metal4FenceSet* fences = nullptr) {
    uint32_t waits = Check(*resource, stages, write, fences);
    if (resource->start) {
      waits |= Check(*Ranges(resource), stages, write, fences);
    }
    Record(*resource, stages, write, true);
    return waits;
  }

  // Of a buffer with `start` set, only `length` bytes from `offset`.
  uint32_t UseRange(Resource* buffer, uint64_t offset, uint64_t length,
                    uint32_t stages, bool write,
                    Metal4FenceSet* fences = nullptr) {
    if (!length) {
      return 0;
    }
    const uint64_t first = offset / kMetal4BlockBytes;
    const uint64_t last = (offset + length - 1) / kMetal4BlockBytes;
    if (last - first >= kMetal4MaxRangeBlocks) {
      return Use(buffer, stages, write, fences);
    }
    uint32_t waits = Check(*buffer, stages, write, fences);
    for (uint64_t block = first; block <= last; ++block) {
      // No object has an odd address.
      Resource& r = *Find(
          reinterpret_cast<const void*>(buffer->start +
                                        block * kMetal4BlockBytes + 1));
      waits |= Check(r, stages, write, fences);
      Record(r, stages, write, true);
    }
    // One part written says nothing about the others.
    Record(*Ranges(buffer), stages, write, false);
    return waits;
  }

 private:
  friend class Metal4QueueHazards;

  Resource* Ranges(Resource* buffer) {
    if (!buffer->ranges) {
      buffer->ranges =
          Find(static_cast<const char*>(buffer->key) + 2);
      buffer->ranges->is_ranges = true;
    }
    return buffer->ranges;
  }

  // The first use by the current encoder.
  void Enter(Resource& r) {
    if (r.encoder == encoder_) {
      return;
    }
    r.encoder = encoder_;
    r.checked = r.recorded = 0;
    r.before = r.last;
    if (r.overwritten) {
      r.outside.reset();
    }
  }

  uint32_t Check(Resource& r, uint32_t stages, bool write,
                 Metal4FenceSet* all_fences) {
    const uint32_t bits = stages | (write ? stages << kMetal4Stages : 0);
    Enter(r);
    if ((r.checked & bits) == bits) {
      return 0;
    }
    r.checked |= bits;
    // Of this use alone.
    Metal4FenceSet own_fences[kMetal4Stages];
    Metal4FenceSet* const fences = all_fences ? own_fences : nullptr;
    uint32_t waits = 0;
    uint64_t known_pixels = 0;
    for (uint32_t after = 0; after < kMetal4Stages; ++after) {
      uint64_t last = std::max(opaque_, r.before.write[after]);
      if (write) {
        last = std::max(last, r.before.read[after]);
      }
      if (!last) {
        continue;
      }
      for (uint32_t before = 0; before < kMetal4Stages; ++before) {
        const uint64_t barrier = barrier_[after][before];
        if (!(stages >> before & 1) || barrier > last) {
          continue;
        }
        if (last >= joined_from_) {
          if (inner_ <= last) {
            waits |= kMetal4InnerWait;
          }
          // The last write waited for all uses before it. What only read, or
          // wrote another range, did not.
          if (barrier < joined_from_ &&
              (r.is_ranges ||
               (write && r.before.write[after] < joined_from_))) {
            waits |= Metal4Wait(after, before);
          }
          continue;
        }
        if (fences && after == kMetal4Pixels &&
            (!opaque_ || barrier > opaque_)) {
          fences[before] |= r.before.PixelFences(write, barrier);
        } else {
          waits |= Metal4Wait(after, before);
        }
      }
    }
    const bool outside = (r.known & bits) != bits;
    if (outside) {
      r.known |= bits;
      Metal4FenceSet outside_fences[kMetal4Stages];
      uint64_t commits;
      const uint32_t earlier =
          queue_->Waits(r.key, stages, write, fences ? outside_fences : nullptr,
                        &commits, &known_pixels);
      commits_ = std::min(commits_, commits);
      waits |= earlier & ~Barriers();
      for (const Metal4FenceSet& set : outside_fences) {
        r.outside |= set;
      }
      if (!fences) {
        known_pixels = 0;
      }
    }
    if (fences) {
      for (uint32_t before = 0; before < kMetal4Stages; ++before) {
        const uint32_t wait = Metal4Wait(kMetal4Pixels, before);
        if ((stages >> before & 1) && !barrier_[kMetal4Pixels][before]) {
          fences[before] |= r.outside;
        }
        fences[before] &= ~waited_[before];
        if (fences[before].count() > kMetal4MaxFenceWaits) {
          waits |= wait;
        }
        if (waits & wait) {
          fences[before].reset();
        }
        waited_[before] |= fences[before];
        all_fences[before] |= fences[before];
      }
    }
    for (uint32_t after = 0; after < kMetal4Stages; ++after) {
      for (uint32_t before = 0; before < kMetal4Stages; ++before) {
        if (waits & Metal4Wait(after, before)) {
          barrier_[after][before] = joined_from_;
        }
      }
    }
    if (waits & kMetal4InnerWait) {
      inner_ = encoder_;
    }
    if (outside) {
      outside_.push_back({r.key, stages, write, Barriers(), known_pixels});
    }
    return waits;
  }

  // `whole`: all of it is written, after what Check said.
  void Record(Resource& r, uint32_t stages, bool write, bool whole) {
    const uint32_t bits = stages | (write ? stages << kMetal4Stages : 0);
    Enter(r);
    if ((r.recorded & bits) == bits) {
      return;
    }
    r.recorded |= bits;
    const bool pixels = (stages >> kMetal4Pixels & 1) != 0;
    if (whole && write && (pixels || (stages >> kMetal4Compute & 1))) {
      r.last.Overwrite();
      r.overwritten = true;
    }
    for (uint32_t stage = 0; stage < kMetal4Stages; ++stage) {
      if (stages >> stage & 1) {
        (write ? r.last.write : r.last.read)[stage] = encoder_;
      }
    }
    if (pixels) {
      (write ? r.last.pixel_writes : r.last.pixel_reads).set(fence_);
    }
  }

  struct OutsideUse {
    const void* key;
    uint32_t stages;
    bool write;
    // Those that this command buffer had by then.
    uint32_t barriers;
    // Of Metal4QueueHazards::WaitsLocked.
    uint64_t known_pixels;
  };

  uint32_t Barriers() const {
    uint32_t waits = 0;
    for (uint32_t after = 0; after < kMetal4Stages; ++after) {
      for (uint32_t before = 0; before < kMetal4Stages; ++before) {
        if (barrier_[after][before]) {
          waits |= Metal4Wait(after, before);
        }
      }
    }
    return waits;
  }

  Metal4QueueHazards* queue_ = nullptr;
  std::unordered_map<const void*, Resource> resources_;
  std::vector<OutsideUse> outside_;
  uint64_t barrier_[kMetal4Stages][kMetal4Stages] = {};
  uint64_t opaque_ = 0;
  uint64_t encoder_ = 0;
  // The first of those joined to the current one, and the last with a barrier
  // inside.
  uint64_t joined_from_ = 0;
  uint64_t inner_ = 0;
  // Of the current encoder: its own, and those each stage has waited for.
  uint32_t fence_ = 0;
  Metal4FenceSet waited_[kMetal4Stages];
  // Of the queue when the first of outside_ was looked up.
  uint64_t commits_ = UINT64_MAX;
};

inline uint64_t Metal4QueueHazards::Commit(const Metal4Hazards& command_buffer,
                                           bool opaque, bool* barrier_out) {
  std::lock_guard<std::mutex> lock(mutex_);
  bool barrier = false;
  if (command_buffer.commits_ < commits_) {
    for (const auto& use : command_buffer.outside_) {
      if (WaitsLocked(use.key, use.stages, use.write, nullptr,
                      use.known_pixels) &
          ~use.barriers) {
        barrier = true;
        break;
      }
    }
  }
  *barrier_out = barrier;
  // The encoder of that barrier, if any.
  const uint64_t first = next_;
  next_ += command_buffer.encoder_ + 1;
  live_.insert(first);
  for (uint32_t after = 0; after < kMetal4Stages; ++after) {
    for (uint32_t before = 0; before < kMetal4Stages; ++before) {
      uint64_t& last = barrier_[after][before];
      if (command_buffer.barrier_[after][before]) {
        last = first + command_buffer.barrier_[after][before];
      } else if (barrier) {
        last = first;
      }
    }
  }
  if (opaque) {
    opaque_ = next_ - 1;
  } else if (command_buffer.opaque_) {
    opaque_ = first + command_buffer.opaque_;
  }
  for (const auto& entry : command_buffer.resources_) {
    const Metal4LastUse& from = entry.second.last;
    Metal4LastUse* to = nullptr;
    if (entry.second.overwritten) {
      to = &last_[entry.first];
      to->Overwrite();
    }
    for (uint32_t stage = 0; stage < kMetal4Stages; ++stage) {
      if (from.write[stage] || from.read[stage]) {
        if (!to) {
          to = &last_[entry.first];
        }
        if (from.write[stage]) {
          to->write[stage] = first + from.write[stage];
        }
        if (from.read[stage]) {
          to->read[stage] = first + from.read[stage];
        }
      }
    }
    if (to) {
      // Without an overwrite there is no write of pixels in `from`.
      to->pixel_writes |= from.pixel_writes;
      to->pixel_reads |= from.pixel_reads;
    }
  }
  if (++commits_ % 256 == 0) {
    const uint64_t oldest = OldestLive();
    for (auto it = last_.begin(); it != last_.end();) {
      uint64_t last = 0;
      for (uint32_t stage = 0; stage < kMetal4Stages; ++stage) {
        last = std::max(
            {last, it->second.write[stage], it->second.read[stage]});
      }
      it = last < oldest ? last_.erase(it) : std::next(it);
    }
  }
  return first;
}

}  // namespace metal
}  // namespace ui
}  // namespace xe

#endif  // XENIA_UI_METAL_METAL4_HAZARDS_H_
