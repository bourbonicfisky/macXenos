/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_LAZY_PUBLICATION_H_
#define XENIA_GPU_METAL_METAL_LAZY_PUBLICATION_H_

#include <algorithm>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>

#include "third_party/fmt/include/fmt/format.h"
#include "xenia/base/byte_order.h"
#include "xenia/base/logging.h"
#include "xenia/base/threading.h"
#include "xenia/gpu/command_processor.h"
#include "xenia/gpu/metal/metal_tiled_publish_run.h"
#include "xenia/gpu/texture_address.h"

namespace xe {
namespace gpu {
namespace metal {

// Copies the 32-bit words of [src, src + length) that differ from `pre` into
// dst and returns the bytes copied. A memexport writes whole words, and only
// the elements it exports; the rest of its range in the shared buffer is what
// the buffer held when the export was armed, which RAM may since have
// overwritten with newer CPU data. Battlefield 3 keeps its job queues in the
// block its pixel shader exports into, and whole-page copies rolled the
// queues back (a request completed twice, call through a null callback).
inline uint64_t CopyChangedWords(uint8_t* dst, const uint8_t* src,
                                 const uint8_t* pre, uint32_t length) {
  uint64_t copied = 0;
  uint32_t i = 0;
  for (; i + 8 <= length; i += 8) {
    uint64_t s8, p8;
    std::memcpy(&s8, src + i, 8);
    std::memcpy(&p8, pre + i, 8);
    if (s8 == p8) {
      continue;
    }
    for (uint32_t w = i; w < i + 8; w += 4) {
      if (std::memcmp(src + w, pre + w, 4)) {
        std::memcpy(dst + w, src + w, 4);
        copied += 4;
      }
    }
  }
  for (; i < length; ++i) {
    if (src[i] != pre[i]) {
      dst[i] = src[i];
      ++copied;
    }
  }
  return copied;
}

// Stage 2 of optimize-metal-gpu-resident-resolve-coherence: demand-driven RAM
// publication of GPU-resident resolve output.
//
// A GPU-current PendingWriteback owes guest RAM its bytes. Instead of copying
// them at every swap / fence packet, the command processor ARMS the record
// here: every 4 KiB guest page of the record's tiled extent is mapped to the
// record (page -> owners) and the physical heap protects the pages no-access
// with a read watch. The first CPU touch of a page faults, the physical heap
// calls the read callback, and this table copies the OWNING records' bytes for
// the touched pages from the shared buffer (CPU-visible, already at their
// guest tiled addresses) into guest RAM, on the faulting thread, after those
// records' submissions have completed. Pages the CPU never touches are never
// copied.
//
// A page can have several owners (two resolves sharing a page, an export
// overlapping a resolve). The shared buffer is the single source of the bytes,
// so an owner only contributes COVERAGE (which bytes are GPU-written and may
// be copied); the fault copies the union of the owners' coverage after waiting
// for the newest owning submission. Bytes outside every owner's coverage are
// never copied: the shared buffer may hold stale content there.
//
// Thread model: the GPU thread arms and retires; any guest thread may fault.
// All table state is behind `mutex_`. The copy itself reads the shared
// buffer contents (stable pointer) and writes RAM through the physical alias,
// which the watch does not protect.
class MetalLazyPublication {
 public:
  // A fault touches one host page (four of these on a 16 KB host).
  static constexpr size_t kBulkPages = 16;
  static constexpr uint32_t kPageShift = 12;
  static constexpr uint32_t kPageSize = 1u << kPageShift;

  // Geometry of a GPU-current record, copied so a fault never touches the
  // command processor's pending list.
  struct Owner {
    uint64_t authority_sequence = 0;
    uint64_t submission = 0;  // 0 = untagged, never fault-publishable.
    uint32_t guest_addr = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t bpp = 0;
    uint32_t dest_pitch_aligned = 0;  // texels; 0 = align32(width)
    uint32_t dest_offset_x = 0;
    uint32_t dest_offset_y = 0;
    uint32_t dest_extent_bytes = 0;
    uint32_t range_bytes = 0;
    // Memexport output: a plain linear range in the shared buffer.
    bool linear = false;
    // Linear only: the shared buffer's [guest_addr, guest_addr + range_bytes)
    // before the export ran. When set, a copy moves only the words the GPU
    // changed (CopyChangedWords) instead of the whole covered range.
    std::shared_ptr<const std::vector<uint8_t>> pre_image;
  };

  struct Stats {
    uint64_t armed_records = 0;
    uint64_t armed_pages = 0;
    uint64_t faults = 0;
    uint64_t fault_pages_copied = 0;
    uint64_t fault_bytes_copied = 0;
    uint64_t stale_reads = 0;  // owner not yet committed at fault time
    // Stale pages whose older, completed owners were still published (the
    // read sees the newest finished producer, as on hardware).
    uint64_t stale_partial_pages = 0;
    uint64_t retired_records = 0;
    // Owners that left their page while an access waited for them. Replaced
    // by a newer record that still owns the page: copied (superseded).
    // Published by a drain or another access, no owner left: not copied
    // again (already_published), or, with XE_METAL_LAZY_CLAIM=0, copied a
    // second time (raced).
    uint64_t superseded_copies = 0;
    uint64_t already_published = 0;
    uint64_t raced_copies = 0;
    // Accesses that waited for another access to finish copying their pages.
    uint64_t in_flight_waits = 0;
  };

  // Arms `owner`: records page ownership for [guest_addr, guest_addr +
  // range_bytes) and returns the page range so the caller can enable the read
  // watch. A linear owner that covers a whole page replaces that page's older
  // owners (their coverage is fully superseded); otherwise owners accumulate.
  void Arm(const Owner& owner, uint32_t* out_first_page,
           uint32_t* out_page_count) {
    std::lock_guard<std::mutex> lock(mutex_);
    uint32_t first = owner.guest_addr >> kPageShift;
    uint32_t last = (owner.guest_addr + owner.range_bytes - 1) >> kPageShift;
    const uint64_t seq = owner.authority_sequence;
    OwnerEntry& entry = owners_by_seq_[seq];
    if (entry.ref_pages == 0) {
      entry.owner = owner;
      entry.arm_order = next_arm_order_++;
      entry.first_page = first;
      entry.last_page = last;
      if (last < kFlatPageCount && free_slot_mask_ != 0) {
        const uint8_t s = uint8_t(__builtin_ctzll(free_slot_mask_));
        free_slot_mask_ &= ~(uint64_t(1) << s);
        slot_seq_[s] = seq;
        entry.slot = s;
      } else {
        entry.slot = kOverflowSlot;
      }
    } else {
      entry.owner = owner;
      if (first < entry.first_page) {
        entry.first_page = first;
      }
      if (last > entry.last_page) {
        entry.last_page = last;
      }
      // If a bitmask-slotted owner is re-armed beyond kFlatPageCount, spill it
      // to overflow_pages_ cleanly so one owner never splits storage modes.
      if (entry.slot < 64 && last >= kFlatPageCount) {
        SpillSlotOwnerToOverflow(seq, entry);
      }
    }

    if (entry.slot < 64) {
      if (flat_masks_.empty()) {
        flat_masks_.assign(kFlatPageCount, 0);
      }
      const uint64_t bit = uint64_t(1) << entry.slot;
      uint64_t* masks = flat_masks_.data();
      if (!owner.linear) {
        uint32_t newly_owned = 0;
        size_t newly_armed = 0;
        for (uint32_t page = first; page <= last; ++page) {
          uint64_t m = masks[page];
          if (!(m & bit)) {
            newly_armed += (m == 0);
            masks[page] = m | bit;
            ++newly_owned;
          }
        }
        flat_armed_pages_ += newly_armed;
        entry.ref_pages += newly_owned;
      } else {
        for (uint32_t page = first; page <= last; ++page) {
          const bool full_page =
              owner.guest_addr <= (page << kPageShift) &&
              owner.guest_addr + owner.range_bytes >= ((page + 1) << kPageShift);
          if (full_page) {
            uint64_t m = masks[page];
            uint64_t others = m & ~bit;
            while (others) {
              const uint32_t s = uint32_t(__builtin_ctzll(others));
              others &= others - 1;
              DecrementOwnerRef(slot_seq_[s]);
            }
            if (!overflow_pages_.empty()) {
              auto oit = overflow_pages_.find(page);
              if (oit != overflow_pages_.end()) {
                for (uint32_t i = 0; i < oit->second.size(); ++i) {
                  DecrementOwnerRef(oit->second[i]);
                }
                overflow_pages_.erase(oit);
              }
            }
            if (m == 0) {
              ++flat_armed_pages_;
            }
            if (!(m & bit)) {
              ++entry.ref_pages;
            }
            masks[page] = bit;
          } else {
            uint64_t m = masks[page];
            if (!(m & bit)) {
              flat_armed_pages_ += (m == 0);
              masks[page] = m | bit;
              ++entry.ref_pages;
            }
          }
        }
      }
    } else {
      for (uint32_t page = first; page <= last; ++page) {
        const bool full_page =
            owner.linear && owner.guest_addr <= (page << kPageShift) &&
            owner.guest_addr + owner.range_bytes >= ((page + 1) << kPageShift);
        if (full_page && page < flat_masks_.size() && flat_masks_[page]) {
          uint64_t m = flat_masks_[page];
          while (m) {
            const uint32_t s = uint32_t(__builtin_ctzll(m));
            m &= m - 1;
            DecrementOwnerRef(slot_seq_[s]);
          }
          flat_masks_[page] = 0;
          --flat_armed_pages_;
        }
        SmallSeqList& seqs = overflow_pages_[page];
        if (full_page) {
          for (uint32_t i = 0; i < seqs.size(); ++i) {
            if (seqs[i] == seq) {
              if (entry.ref_pages > 0) {
                --entry.ref_pages;
              }
            } else {
              DecrementOwnerRef(seqs[i]);
            }
          }
          seqs.clear();
        } else if (seqs.contains(seq)) {
          continue;
        }
        seqs.push_back(seq);
        ++entry.ref_pages;
      }
    }
    ++stats_.armed_records;
    stats_.armed_pages += last - first + 1;
    if (out_first_page) {
      *out_first_page = first;
    }
    if (out_page_count) {
      *out_page_count = last - first + 1;
    }
  }

  // Drops every page still owned by `authority_sequence` (the record was
  // published eagerly or superseded). Returns the number of pages dropped.
  uint32_t Retire(uint64_t authority_sequence) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = owners_by_seq_.find(authority_sequence);
    if (it == owners_by_seq_.end()) {
      return 0;
    }
    const uint32_t first = it->second.first_page;
    const uint32_t last = it->second.last_page;
    uint32_t dropped = 0;
    if (it->second.slot < 64) {
      const uint8_t s = it->second.slot;
      const uint64_t bit = uint64_t(1) << s;
      const uint64_t inv = ~bit;
      if (!flat_masks_.empty()) {
        uint64_t* masks = flat_masks_.data();
        size_t unarmed = 0;
        const uint32_t end = std::min<uint32_t>(last, kFlatPageCount - 1);
        for (uint32_t page = first; page <= end; ++page) {
          uint64_t m = masks[page];
          if (m & bit) {
            uint64_t nm = m & inv;
            masks[page] = nm;
            unarmed += (nm == 0);
            ++dropped;
          }
        }
        flat_armed_pages_ -= unarmed;
      }
      free_slot_mask_ |= bit;
      slot_seq_[s] = 0;
    } else {
      for (uint32_t page = first; page <= last; ++page) {
        auto oit = overflow_pages_.find(page);
        if (oit != overflow_pages_.end() &&
            oit->second.remove_all(authority_sequence)) {
          ++dropped;
          if (oit->second.empty()) {
            overflow_pages_.erase(oit);
          }
        }
      }
    }
    owners_by_seq_.erase(it);
    if (dropped) {
      ++stats_.retired_records;
    }
    return dropped;
  }

  // Drops ownership of every page inside [phys_start, phys_start + length):
  // the contents are irrelevant now (allocation, release, host overwrite).
  uint32_t DropRange(uint32_t phys_start, uint32_t length) {
    if (!length) {
      return 0;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    uint32_t first = phys_start >> kPageShift;
    uint32_t last = (phys_start + length - 1) >> kPageShift;
    uint32_t dropped = 0;
    for (uint32_t page = first; page <= last; ++page) {
      bool had_any = false;
      if (page < flat_masks_.size() && flat_masks_[page]) {
        uint64_t m = flat_masks_[page];
        flat_masks_[page] = 0;
        --flat_armed_pages_;
        had_any = true;
        while (m) {
          const uint32_t s = uint32_t(__builtin_ctzll(m));
          m &= m - 1;
          DecrementOwnerRef(slot_seq_[s]);
        }
      }
      if (!overflow_pages_.empty()) {
        auto oit = overflow_pages_.find(page);
        if (oit != overflow_pages_.end()) {
          had_any = true;
          for (uint32_t i = 0; i < oit->second.size(); ++i) {
            DecrementOwnerRef(oit->second[i]);
          }
          overflow_pages_.erase(oit);
        }
      }
      if (had_any) {
        ++dropped;
      }
    }
    return dropped;
  }

  // Appends the page-granular ranges `authority_sequence` still owns
  // (coalesced, ascending). An eager drain of an armed record copies only
  // these: its other pages were published on first touch or discarded by the
  // host, and RAM there may already hold newer CPU data.
  void OwnedRangesOf(uint64_t authority_sequence,
                     std::vector<std::pair<uint32_t, uint32_t>>* out) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = owners_by_seq_.find(authority_sequence);
    if (it == owners_by_seq_.end() || it->second.ref_pages == 0) {
      return;
    }
    const uint32_t first = it->second.first_page;
    const uint32_t last = it->second.last_page;
    const uint8_t s = it->second.slot;
    const uint64_t bit = s < 64 ? (uint64_t(1) << s) : 0;
    for (uint32_t page = first; page <= last; ++page) {
      bool owns = false;
      if (s < 64) {
        owns = page < flat_masks_.size() && (flat_masks_[page] & bit) != 0;
      } else {
        auto oit = overflow_pages_.find(page);
        owns = oit != overflow_pages_.end() &&
               oit->second.contains(authority_sequence);
      }
      if (!owns) {
        continue;
      }
      uint32_t start = page << kPageShift;
      if (!out->empty() && out->back().first + out->back().second == start) {
        out->back().second += kPageSize;
      } else {
        out->emplace_back(start, kPageSize);
      }
    }
  }

  bool Owns(uint64_t authority_sequence) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = owners_by_seq_.find(authority_sequence);
    return it != owners_by_seq_.end() && it->second.ref_pages > 0;
  }

  // Appends the page-granular sub-ranges of [phys_start, phys_start + length)
  // that some armed owner still holds (GPU output not yet published to RAM),
  // coalesced and clipped to the query. Pages the table does not own have
  // been published (RAM holds the GPU bytes) or were never GPU-written.
  void OwnedRanges(uint32_t phys_start, uint32_t length,
                   std::vector<std::pair<uint32_t, uint32_t>>* out) const {
    if (!length) {
      return;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    const uint64_t end = uint64_t(phys_start) + length;
    uint32_t first = phys_start >> kPageShift;
    uint32_t last = uint32_t((end - 1) >> kPageShift);
    uint64_t run_start = 0, run_end = 0;
    for (uint32_t page = first; page <= last; ++page) {
      if (!PageHasAnyOwner(page)) {
        continue;
      }
      uint64_t p0 = std::max<uint64_t>(uint64_t(page) << kPageShift,
                                       phys_start);
      uint64_t p1 = std::min<uint64_t>(uint64_t(page + 1) << kPageShift, end);
      if (run_end && p0 == run_end) {
        run_end = p1;
      } else {
        if (run_end) {
          out->emplace_back(uint32_t(run_start), uint32_t(run_end - run_start));
        }
        run_start = p0;
        run_end = p1;
      }
    }
    if (run_end) {
      out->emplace_back(uint32_t(run_start), uint32_t(run_end - run_start));
    }
  }

  // Whether any page of [phys_start, phys_start + length) still has an owner.
  bool OwnsAny(uint32_t phys_start, uint32_t length) const {
    if (!length) {
      return false;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    uint32_t first = phys_start >> kPageShift;
    uint32_t last =
        uint32_t((uint64_t(phys_start) + length - 1) >> kPageShift);
    for (uint32_t page = first; page <= last; ++page) {
      if (PageHasAnyOwner(page)) {
        return true;
      }
    }
    return false;
  }

  // Returns the oldest armed owner registered before `sequence` whose byte
  // range overlaps [phys_start, phys_start + length), or 0. Such an owner's
  // first-access copy would land over a newer record's bytes published to RAM
  // in that range (memexport/resolve ordering census).
  uint64_t OldestOwnerBefore(uint32_t phys_start, uint32_t length,
                             uint64_t sequence) const {
    if (!length) {
      return 0;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    uint64_t oldest = 0;
    uint64_t end = uint64_t(phys_start) + length;
    uint32_t first = phys_start >> kPageShift;
    uint32_t last = uint32_t((end - 1) >> kPageShift);
    auto check_seq = [&](uint64_t seq) {
      if (seq >= sequence || (oldest && seq >= oldest)) {
        return;
      }
      auto oit = owners_by_seq_.find(seq);
      if (oit == owners_by_seq_.end()) {
        return;
      }
      const Owner& owner = oit->second.owner;
      uint64_t owner_end = uint64_t(owner.guest_addr) + owner.range_bytes;
      if (owner.guest_addr < end && phys_start < owner_end) {
        oldest = seq;
      }
    };
    for (uint32_t page = first; page <= last; ++page) {
      if (page < flat_masks_.size()) {
        uint64_t m = flat_masks_[page];
        while (m) {
          const uint32_t s = uint32_t(__builtin_ctzll(m));
          m &= m - 1;
          check_seq(slot_seq_[s]);
        }
      }
      if (!overflow_pages_.empty()) {
        auto oit = overflow_pages_.find(page);
        if (oit != overflow_pages_.end()) {
          for (uint32_t i = 0; i < oit->second.size(); ++i) {
            check_seq(oit->second[i]);
          }
        }
      }
    }
    return oldest;
  }

  // Fault path. `wait_for_submission(submission)` returns true once the
  // owner's submission has completed on the GPU (false if it cannot be
  // waited for, e.g. not yet committed). `shared_contents` is the shared
  // buffer's CPU pointer (guest physical offset == buffer offset);
  // `translate_physical(addr)` returns the RAM pointer for a guest physical
  // address. Copies only the touched pages, and within them only the owners'
  // coverage. A page whose owners cannot all be waited for stays armed (the
  // caller re-arms the watch) and is counted as a stale read.
  //
  // Returns the number of pages that remain unpublished in the range.
  uint32_t OnAccess(uint32_t phys_start, uint32_t length,
                    const std::function<bool(uint64_t)>& wait_for_submission,
                    const uint8_t* shared_contents,
                    const std::function<uint8_t*(uint32_t)>& translate_physical) {
    if (!length) {
      return 0;
    }
    uint32_t first = phys_start >> kPageShift;
    uint32_t last = (phys_start + length - 1) >> kPageShift;
    // Snapshot the owners under the lock; copy without it.
    std::vector<std::pair<uint32_t, std::vector<Owner>>> touched;
    {
      std::unique_lock<std::mutex> lock(mutex_);
      ++stats_.faults;
      // Pages another access is copying still have their owners, and RAM
      // does not have all their bytes yet. Let it finish: this access then
      // finds them published.
      WaitForInFlight(lock, first, last);
      for (uint32_t page = first; page <= last; ++page) {
        std::vector<Owner> snap;
        CollectPageOwners(page, &snap);
        if (!snap.empty()) {
          touched.emplace_back(page, std::move(snap));
        }
      }
    }
    if (touched.empty()) {
      return 0;
    }
    // One answer per submission for the whole access: a range over many pages
    // of one record waits once, and a submission that cannot be waited for is
    // not waited for again page after page.
    std::vector<std::pair<uint64_t, bool>> waited;
    auto wait_once = [&](uint64_t submission) {
      for (const auto& w : waited) {
        if (w.first == submission) {
          return w.second;
        }
      }
      bool completed = wait_for_submission(submission);
      waited.emplace_back(submission, completed);
      return completed;
    };
    // Owners are in arm (producer) order. Publish the completed prefix:
    // a newer owner that cannot be waited for is still uncommitted, so the
    // GPU has not run it and the shared buffer holds exactly the completed
    // owners' results -- what hardware would show a CPU read issued before
    // the newer producer executes. The page stays armed for the rest.
    std::vector<uint32_t> done_counts(touched.size(), 0);
    uint32_t max_done = 0;
    for (size_t t = 0; t < touched.size(); ++t) {
      const std::vector<Owner>& owners = touched[t].second;
      uint32_t done = 0;
      for (const Owner& owner : owners) {
        if (!owner.submission || !wait_once(owner.submission)) {
          break;
        }
        ++done;
      }
      done_counts[t] = done;
      max_done = std::max(max_done, done);
    }
    // The waits take up to milliseconds. A drain or another access may have
    // published a page meanwhile and let the guest write to it. Look at the
    // table again, drop what is published, and hold the pages that are left
    // until their bytes are in RAM.
    std::vector<uint32_t> snapshot_sizes(touched.size(), 0);
    std::vector<uint32_t> snapshot_done = done_counts;
    std::vector<uint32_t> claimed;
    for (size_t t = 0; t < touched.size(); ++t) {
      snapshot_sizes[t] = uint32_t(touched[t].second.size());
    }
    {
      std::unique_lock<std::mutex> lock(mutex_);
      WaitForInFlight(lock, first, last);
      max_done = 0;
      for (size_t t = 0; t < touched.size(); ++t) {
        const uint32_t page = touched[t].first;
        std::vector<Owner>& owners = touched[t].second;
        const bool any_now = PageHasAnyOwner(page);
        uint32_t kept = 0;
        for (uint32_t i = 0; i < done_counts[t]; ++i) {
          const bool present =
              any_now && PageHasSeq(page, owners[i].authority_sequence);
          if (!present) {
            if (!any_now) {
              const uint64_t n = ++stats_.already_published;
              if (n <= 4 || (n & 16383) == 0) {
                XELOGI("MetalLazyPublication: page {:08X} of seq={} was "
                       "published during the wait, not copied again (#{}, "
                       "{} superseded copies, {} in-flight waits)",
                       page << kPageShift, owners[i].authority_sequence, n,
                       stats_.superseded_copies, stats_.in_flight_waits);
              }
              continue;
            }
            // A newer record replaced this one and still owns the page (a
            // resolve to the same destination every frame: Just Cause 2
            // thousands of times a run, LEGO Indiana Jones' arena at every
            // boot). The page stays armed for it; this access still gets
            // the record it waited for.
            ++stats_.superseded_copies;
          }
          if (kept != i) {
            owners[kept] = owners[i];
          }
          ++kept;
        }
        owners.erase(owners.begin() + kept, owners.end());
        done_counts[t] = kept;
        max_done = std::max(max_done, kept);
        if (kept) {
          claimed.push_back(page);
        }
      }
      if (!claimed.empty()) {
        // A thread parked by a guest suspend in the middle of the copy would
        // keep its pages held, and the suspender may be the next to touch
        // them.
        xe::threading::BeginSuspendDeferral();
        in_flight_.push_back(&claimed);
      }
    }
    std::vector<uint64_t> page_bytes(touched.size(), 0);
    uint64_t bulk_bytes = 0;
    if (touched.size() < kBulkPages) {
      for (size_t t = 0; t < touched.size(); ++t) {
        for (uint32_t i = 0; i < done_counts[t]; ++i) {
          page_bytes[t] += CopyPage(touched[t].second[i], touched[t].first,
                                    shared_contents, translate_physical);
        }
      }
    } else {
      // A range of pages (a guest protection change over an arena, a large
      // host read): CopyPage walks a whole 32-row tile band for every page,
      // ~40 us each for a 1280-wide target -- 70 ms for one 7 MB range of
      // LEGO Indiana Jones' frame targets. Walk every record once instead.
      // Round k copies the k-th owner of each page, so a page's owners still
      // land in producer order.
      struct Group {
        const Owner* owner;
        std::vector<uint32_t> pages;
      };
      for (uint32_t k = 0; k < max_done; ++k) {
        std::vector<Group> groups;
        std::unordered_map<uint64_t, size_t> group_of;
        for (size_t t = 0; t < touched.size(); ++t) {
          if (done_counts[t] <= k) {
            continue;
          }
          const Owner& owner = touched[t].second[k];
          auto found = group_of.find(owner.authority_sequence);
          if (found == group_of.end()) {
            found =
                group_of.emplace(owner.authority_sequence, groups.size()).first;
            groups.push_back({&owner, {}});
          }
          // `touched` is in ascending page order, and so is each group.
          groups[found->second].pages.push_back(touched[t].first);
        }
        std::vector<uint64_t> selected;
        for (const Group& group : groups) {
          uint32_t first_page = group.pages.front();
          uint32_t last_page = group.pages.back();
          selected.assign(((last_page - first_page) >> 6) + 1, 0);
          for (uint32_t page : group.pages) {
            uint32_t bit = page - first_page;
            selected[bit >> 6] |= uint64_t(1) << (bit & 63);
          }
          bulk_bytes += CopyPages(*group.owner, first_page, last_page,
                                  selected.data(), shared_contents,
                                  translate_physical);
        }
      }
    }
    uint32_t remaining = 0;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      stats_.fault_bytes_copied += bulk_bytes;
      for (size_t t = 0; t < touched.size(); ++t) {
        const uint32_t page = touched[t].first;
        const std::vector<Owner>& owners = touched[t].second;
        const uint32_t done = done_counts[t];
        for (uint32_t i = 0; i < done; ++i) {
          if (RemoveOwnerFromPage(page, owners[i].authority_sequence)) {
            DecrementOwnerRef(owners[i].authority_sequence);
          }
        }
        if (done) {
          ++stats_.fault_pages_copied;
          stats_.fault_bytes_copied += page_bytes[t];
        }
        if (snapshot_done[t] != snapshot_sizes[t]) {
          ++stats_.stale_reads;
          if (snapshot_done[t]) {
            ++stats_.stale_partial_pages;
          }
          ++remaining;
        }
      }
      if (!claimed.empty()) {
        in_flight_.erase(
            std::find(in_flight_.begin(), in_flight_.end(), &claimed));
      }
    }
    if (!claimed.empty()) {
      in_flight_done_.notify_all();
      xe::threading::EndSuspendDeferral();
    }
    return remaining;
  }

  Stats stats() const {
    std::lock_guard<std::mutex> lock(mutex_);
    return stats_;
  }

  // The owners of `page` in arm order (diagnostics).
  std::vector<Owner> PageOwners(uint32_t page) const {
    std::lock_guard<std::mutex> lock(mutex_);
    std::vector<Owner> result;
    CollectPageOwners(page, &result);
    return result;
  }

  size_t armed_page_count() const {
    std::lock_guard<std::mutex> lock(mutex_);
    size_t count = flat_armed_pages_;
    if (!overflow_pages_.empty()) {
      for (const auto& kv : overflow_pages_) {
        if (kv.first >= flat_masks_.size() || flat_masks_[kv.first] == 0) {
          ++count;
        }
      }
    }
    return count;
  }

 private:
  // Compact inline owner-sequence list per 4 KiB page: avoids copying 80-byte
  // Owner structs (and atomic shared_ptr refcounts) on every page of a
  // multi-megabyte resolve. Up to 4 concurrent owners fit inline with zero
  // heap allocation.
  struct SmallSeqList {
    static constexpr uint32_t kInlineCap = 4;
    uint64_t inline_buf[kInlineCap] = {};
    uint32_t count = 0;
    std::unique_ptr<std::vector<uint64_t>> overflow;

    bool empty() const { return count == 0; }
    uint32_t size() const { return count; }
    uint64_t operator[](uint32_t i) const {
      return overflow ? (*overflow)[i] : inline_buf[i];
    }
    bool contains(uint64_t seq) const {
      if (overflow) {
        for (uint64_t v : *overflow) {
          if (v == seq) return true;
        }
        return false;
      }
      for (uint32_t i = 0; i < count; ++i) {
        if (inline_buf[i] == seq) return true;
      }
      return false;
    }
    void push_back(uint64_t seq) {
      if (overflow) {
        overflow->push_back(seq);
        ++count;
        return;
      }
      if (count < kInlineCap) {
        inline_buf[count++] = seq;
        return;
      }
      overflow = std::make_unique<std::vector<uint64_t>>(
          inline_buf, inline_buf + count);
      overflow->push_back(seq);
      ++count;
    }
    bool remove_all(uint64_t seq) {
      bool removed = false;
      if (overflow) {
        size_t w = 0;
        for (size_t r = 0; r < overflow->size(); ++r) {
          if ((*overflow)[r] == seq) {
            removed = true;
          } else {
            (*overflow)[w++] = (*overflow)[r];
          }
        }
        overflow->resize(w);
        count = uint32_t(w);
        return removed;
      }
      uint32_t w = 0;
      for (uint32_t r = 0; r < count; ++r) {
        if (inline_buf[r] == seq) {
          removed = true;
        } else {
          inline_buf[w++] = inline_buf[r];
        }
      }
      count = w;
      return removed;
    }
    void clear() {
      count = 0;
      if (overflow) {
        overflow->clear();
      }
    }
  };

  static constexpr uint8_t kOverflowSlot = 64;

  struct OwnerEntry {
    Owner owner;
    uint64_t arm_order = 0;
    uint32_t first_page = 0;
    uint32_t last_page = 0;
    uint32_t ref_pages = 0;
    uint8_t slot = kOverflowSlot;
  };

  void SpillSlotOwnerToOverflow(uint64_t seq, OwnerEntry& entry) {
    const uint8_t s = entry.slot;
    if (s >= 64) {
      return;
    }
    const uint64_t bit = uint64_t(1) << s;
    const uint64_t inv = ~bit;
    if (!flat_masks_.empty()) {
      const uint32_t end =
          std::min<uint32_t>(entry.last_page, kFlatPageCount - 1);
      for (uint32_t page = entry.first_page; page <= end; ++page) {
        uint64_t m = flat_masks_[page];
        if (m & bit) {
          uint64_t nm = m & inv;
          flat_masks_[page] = nm;
          if (nm == 0) {
            --flat_armed_pages_;
          }
          overflow_pages_[page].push_back(seq);
        }
      }
    }
    free_slot_mask_ |= bit;
    slot_seq_[s] = 0;
    entry.slot = kOverflowSlot;
  }

  // Removes `authority_sequence` from `page`'s owner list; returns true when
  // the owner was present.
  bool RemoveOwnerFromPage(uint32_t page, uint64_t authority_sequence) {
    auto it = owners_by_seq_.find(authority_sequence);
    if (it != owners_by_seq_.end() && it->second.slot < 64) {
      const uint64_t bit = uint64_t(1) << it->second.slot;
      if (page < flat_masks_.size() && (flat_masks_[page] & bit)) {
        uint64_t nm = flat_masks_[page] & ~bit;
        flat_masks_[page] = nm;
        if (nm == 0) {
          --flat_armed_pages_;
        }
        return true;
      }
      return false;
    }
    if (!overflow_pages_.empty()) {
      auto oit = overflow_pages_.find(page);
      if (oit != overflow_pages_.end()) {
        const bool removed = oit->second.remove_all(authority_sequence);
        if (oit->second.empty()) {
          overflow_pages_.erase(oit);
        }
        return removed;
      }
    }
    return false;
  }

  void DecrementOwnerRef(uint64_t authority_sequence) {
    auto it = owners_by_seq_.find(authority_sequence);
    if (it == owners_by_seq_.end()) {
      return;
    }
    if (it->second.ref_pages <= 1) {
      if (it->second.slot < 64) {
        free_slot_mask_ |= uint64_t(1) << it->second.slot;
        slot_seq_[it->second.slot] = 0;
      }
      owners_by_seq_.erase(it);
    } else {
      --it->second.ref_pages;
    }
  }

  // Copies the owner's tiled runs that fall inside `page` from the shared
  // buffer into RAM. Same walk as the eager publication: rows of the resolve
  // rectangle, runs of contiguous tiled texels, clipped to dest_extent_bytes.
  // Only the 32-row tile bands whose bytes can reach the page are walked: a
  // band's tiled addresses lie within its pitch*32*bpp span, plus the 4 KiB
  // micro-tile shuffle on either side, so the others are skipped whole.
  static uint64_t CopyPage(
      const Owner& o, uint32_t page, const uint8_t* shared_contents,
      const std::function<uint8_t*(uint32_t)>& translate_physical) {
    const uint32_t page_start = page << kPageShift;
    const uint32_t page_end = page_start + kPageSize;
    uint8_t* ram = translate_physical(o.guest_addr);
    if (!ram || !shared_contents) {
      return 0;
    }
    if (o.linear) {
      uint32_t c0 = std::max(o.guest_addr, page_start);
      uint32_t c1 = std::min(o.guest_addr + o.range_bytes, page_end);
      if (c0 >= c1) {
        return 0;
      }
      if (o.pre_image) {
        if (GuestRamWatchOverlaps(c0, c1 - c0)) {
          // Diagnostic: which words this publication moves, and RAM's value.
          const uint8_t* pre = o.pre_image->data() + (c0 - o.guest_addr);
          const uint8_t* src = shared_contents + c0;
          const uint8_t* dst = ram + (c0 - o.guest_addr);
          std::string text;
          uint32_t n = 0;
          for (uint32_t w = 0; w + 4 <= c1 - c0; w += 4) {
            if (std::memcmp(src + w, pre + w, 4)) {
              if (++n <= 6) {
                uint32_t sv, pv, rv;
                std::memcpy(&sv, src + w, 4);
                std::memcpy(&pv, pre + w, 4);
                std::memcpy(&rv, dst + w, 4);
                text += fmt::format(" {:08X}:pre={:08X},gpu={:08X},ram={:08X}",
                                    c0 + w, xe::byte_swap(pv),
                                    xe::byte_swap(sv), xe::byte_swap(rv));
              }
            }
          }
          if (n) {
            XELOGW("GuestRamWatch merge seq={} page {:08X}: {} words{}",
                   o.authority_sequence, c0, n, text);
          }
        }
        return CopyChangedWords(ram + (c0 - o.guest_addr), shared_contents + c0,
                                o.pre_image->data() + (c0 - o.guest_addr),
                                c1 - c0);
      }
      std::memcpy(ram + (c0 - o.guest_addr),
                  shared_contents + c0, c1 - c0);
      return c1 - c0;
    }
    const uint64_t selected = 1;
    return CopyTiledPages(o, page, page, &selected, shared_contents, ram);
  }

  // CopyPage for the pages of [first_page, last_page] whose bit is set in
  // `selected` (bit i = first_page + i), in one walk of the record.
  static uint64_t CopyPages(
      const Owner& o, uint32_t first_page, uint32_t last_page,
      const uint64_t* selected, const uint8_t* shared_contents,
      const std::function<uint8_t*(uint32_t)>& translate_physical) {
    if (o.linear) {
      uint64_t copied = 0;
      for (uint32_t page = first_page; page <= last_page; ++page) {
        uint32_t bit = page - first_page;
        if (selected[bit >> 6] & (uint64_t(1) << (bit & 63))) {
          copied += CopyPage(o, page, shared_contents, translate_physical);
        }
      }
      return copied;
    }
    uint8_t* ram = translate_physical(o.guest_addr);
    if (!ram || !shared_contents) {
      return 0;
    }
    return CopyTiledPages(o, first_page, last_page, selected, shared_contents,
                          ram);
  }

  static uint64_t CopyTiledPages(const Owner& o, uint32_t first_page,
                                 uint32_t last_page, const uint64_t* selected,
                                 const uint8_t* shared_contents, uint8_t* ram) {
    if (!o.bpp) {
      return 0;
    }
    const uint8_t* src_base = shared_contents + o.guest_addr;
    const uint32_t pitch_aligned =
        o.dest_pitch_aligned ? o.dest_pitch_aligned : ((o.width + 31u) & ~31u);
    uint32_t bl2 = 0;
    while ((1u << bl2) < o.bpp) {
      ++bl2;
    }
    // Same run geometry as the eager publication walk.
    const uint32_t run_texels = TiledPublishRunTexels(o.bpp);
    const uint64_t band_bytes = uint64_t(pitch_aligned) * 32u * o.bpp;
    // The pages' span, with slack applied symmetrically.
    const uint64_t span_lo = (uint64_t(first_page) << kPageShift) + 8192u;
    const uint64_t span_hi = (uint64_t(last_page + 1) << kPageShift) + 8192u;
    uint64_t copied = 0;
    for (uint32_t y = 0; y < o.height;) {
      const uint32_t tiled_y = o.dest_offset_y + y;
      const uint32_t band = tiled_y >> 5;
      const uint64_t band_start = uint64_t(o.guest_addr) + band * band_bytes;
      const uint64_t band_end = band_start + band_bytes;
      // Band span [band_start - 4 KiB, band_end + 4 KiB) vs the pages, both
      // shifted by 8 KiB so the comparison never underflows.
      if (band_end + 4096u + 8192u <= span_lo ||
          band_start + 8192u - 4096u >= span_hi) {
        // Skip to the first row of the next band.
        const uint32_t next_tiled_y = (band + 1u) << 5;
        y = next_tiled_y - o.dest_offset_y;
        continue;
      }
      for (uint32_t x = 0; x < o.width;) {
        uint32_t tiled_x = o.dest_offset_x + x;
        uint32_t run =
            std::min(run_texels - (tiled_x & (run_texels - 1)), o.width - x);
        uint32_t off = uint32_t(texture_address::Tiled2D(
            int32_t(o.dest_offset_x + x), int32_t(tiled_y),
            pitch_aligned, int32_t(bl2)));
        uint32_t run_bytes = run * o.bpp;
        if (o.dest_extent_bytes && off + run_bytes > o.dest_extent_bytes) {
          uint32_t fit =
              o.dest_extent_bytes > off ? (o.dest_extent_bytes - off) / o.bpp
                                        : 0u;
          run_bytes = fit * o.bpp;
        }
        if (run_bytes) {
          const uint64_t abs0 = uint64_t(o.guest_addr) + off;
          const uint64_t abs1 = abs0 + run_bytes;
          const uint64_t run_first_page = abs0 >> kPageShift;
          const uint64_t run_last_page = (abs1 - 1) >> kPageShift;
          for (uint64_t page = std::max<uint64_t>(run_first_page, first_page);
               page <= run_last_page && page <= last_page; ++page) {
            const uint64_t bit = page - first_page;
            if (!(selected[bit >> 6] & (uint64_t(1) << (bit & 63)))) {
              continue;
            }
            const uint64_t c0 = std::max(abs0, page << kPageShift);
            const uint64_t c1 = std::min(abs1, (page + 1) << kPageShift);
            if (c0 < c1) {
              std::memcpy(ram + (c0 - o.guest_addr),
                          src_base + (c0 - o.guest_addr), size_t(c1 - c0));
              copied += c1 - c0;
            }
          }
        }
        x += run;
      }
      ++y;
    }
    return copied;
  }

  // Page owner storage: a compact 1 MiB flat bitmask array (8 bytes per 4 KiB
  // page, up to 64 simultaneous armed owners) with overflow_pages_ only when
  // >64 owners are armed concurrently or a page is >= 512 MiB.
  static constexpr uint32_t kFlatPageCount = uint32_t(1) << (29 - kPageShift);

  bool PageHasAnyOwner(uint32_t page) const {
    if (page < flat_masks_.size() && flat_masks_[page] != 0) {
      return true;
    }
    return !overflow_pages_.empty() &&
           overflow_pages_.find(page) != overflow_pages_.end();
  }

  bool PageHasSeq(uint32_t page, uint64_t seq) const {
    auto it = owners_by_seq_.find(seq);
    if (it == owners_by_seq_.end()) {
      return false;
    }
    if (it->second.slot < 64) {
      return page < flat_masks_.size() &&
             (flat_masks_[page] & (uint64_t(1) << it->second.slot)) != 0;
    }
    auto oit = overflow_pages_.find(page);
    return oit != overflow_pages_.end() && oit->second.contains(seq);
  }

  void CollectPageOwners(uint32_t page, std::vector<Owner>* out) const {
    struct OrderedOwner {
      uint64_t order;
      const Owner* owner;
    };
    std::vector<OrderedOwner> found;
    if (page < flat_masks_.size()) {
      uint64_t m = flat_masks_[page];
      while (m) {
        const uint32_t s = uint32_t(__builtin_ctzll(m));
        m &= m - 1;
        auto oit = owners_by_seq_.find(slot_seq_[s]);
        if (oit != owners_by_seq_.end()) {
          found.push_back({oit->second.arm_order, &oit->second.owner});
        }
      }
    }
    if (!overflow_pages_.empty()) {
      auto oit = overflow_pages_.find(page);
      if (oit != overflow_pages_.end()) {
        for (uint32_t i = 0; i < oit->second.size(); ++i) {
          auto eit = owners_by_seq_.find(oit->second[i]);
          if (eit != owners_by_seq_.end()) {
            found.push_back({eit->second.arm_order, &eit->second.owner});
          }
        }
      }
    }
    if (found.size() > 1) {
      std::sort(found.begin(), found.end(),
                [](const OrderedOwner& a, const OrderedOwner& b) {
                  return a.order < b.order;
                });
    }
    out->reserve(out->size() + found.size());
    for (const OrderedOwner& item : found) {
      out->push_back(*item.owner);
    }
  }

  // Blocks while another access holds a page of [first, last]. The holder
  // only copies memory, so a caller inside the global critical region can
  // wait for it.
  void WaitForInFlight(std::unique_lock<std::mutex>& lock, uint32_t first,
                       uint32_t last) {
    auto held = [&] {
      for (const std::vector<uint32_t>* pages : in_flight_) {
        // Ascending, like the snapshot they were taken from.
        auto it = std::lower_bound(pages->begin(), pages->end(), first);
        if (it != pages->end() && *it <= last) {
          return true;
        }
      }
      return false;
    };
    if (in_flight_.empty() || !held()) {
      return;
    }
    ++stats_.in_flight_waits;
    in_flight_done_.wait(lock, [&] { return !held(); });
  }

  mutable std::mutex mutex_;
  // The pages each access in its copy holds (a vector on that access's
  // stack, registered from its second look at the table until its owners
  // are removed).
  std::vector<const std::vector<uint32_t>*> in_flight_;
  std::condition_variable in_flight_done_;
  std::vector<uint64_t> flat_masks_;
  size_t flat_armed_pages_ = 0;
  uint64_t free_slot_mask_ = ~uint64_t(0);
  uint64_t slot_seq_[64] = {};
  uint64_t next_arm_order_ = 1;
  std::unordered_map<uint32_t, SmallSeqList> overflow_pages_;
  // authority_sequence -> single Owner payload + contiguous page span + slot.
  std::unordered_map<uint64_t, OwnerEntry> owners_by_seq_;
  Stats stats_;
};

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_LAZY_PUBLICATION_H_
