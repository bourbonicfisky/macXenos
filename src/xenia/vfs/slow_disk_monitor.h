/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_VFS_SLOW_DISK_MONITOR_H_
#define XENIA_VFS_SLOW_DISK_MONITOR_H_

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <optional>
#include <string>

namespace xe {
namespace vfs {

struct SlowDiskMonitorConfig {
  // Sustained read throughput below this threshold (MiB/s) triggers a warning.
  // An Xbox 360 optical drive streams at ~10-16 MiB/s; local SSDs and healthy
  // wired NAS shares are well above this, while slow Wi-Fi / USB 2.0 / low-end
  // NAS mounts fall below it and cause long loading times and stuttering.
  double threshold_mb_per_sec = 10.0;
  // Minimum read size to include unconditionally (smaller fast reads are
  // dominated by seek/RTT latency and excluded to avoid false positives).
  uint64_t min_read_bytes = 32ULL * 1024;
  // Even a small read that stalls at least this long counts toward the window,
  // catching severely stalled network mounts.
  uint64_t slow_single_read_ns = 50'000'000ULL;  // 50 ms
  // Fast-path filter before acquiring the mutex.
  uint64_t fast_path_elapsed_ns = 5'000'000ULL;  // 5 ms
  // Idle gap between qualifying reads that starts a fresh measurement window.
  uint64_t idle_reset_gap_ns = 15'000'000'000ULL;  // 15 s
  // Minimum non-overlapping active read time before evaluating throughput.
  double min_active_seconds = 2.0;
  // Minimum bytes required to evaluate at min_active_seconds (smaller byte
  // totals wait until stalled_window_seconds).
  uint64_t min_window_bytes = 4ULL * 1024 * 1024;  // 4 MiB
  double stalled_window_seconds = 3.0;
};

struct SlowDiskReport {
  double mb_per_sec = 0.0;
  uint64_t total_bytes = 0;
  double active_seconds = 0.0;
};

// Extracts a short human-readable storage location from a launched game path
// (e.g. "/Volumes/NAS" on macOS, "//server/share" for UNC paths, or the parent
// folder name).
inline std::string FormatStorageLocation(const std::filesystem::path& path) {
  if (path.empty()) {
    return {};
  }
  const std::string generic = path.generic_string();
  constexpr std::string_view kVolumesPrefix = "/Volumes/";
  if (generic.size() > kVolumesPrefix.size() &&
      generic.compare(0, kVolumesPrefix.size(), kVolumesPrefix) == 0) {
    const size_t slash = generic.find('/', kVolumesPrefix.size());
    const size_t end = slash == std::string::npos ? generic.size() : slash;
    if (end > kVolumesPrefix.size()) {
      return generic.substr(0, end);
    }
  }
  if (generic.size() > 2 && generic[0] == '/' && generic[1] == '/') {
    const size_t server_end = generic.find('/', 2);
    if (server_end != std::string::npos && server_end + 1 < generic.size()) {
      const size_t share_end = generic.find('/', server_end + 1);
      return generic.substr(
          0, share_end == std::string::npos ? generic.size() : share_end);
    }
  }
  const std::filesystem::path parent = path.parent_path();
  if (!parent.empty()) {
    const std::string parent_name = parent.filename().generic_string();
    if (!parent_name.empty()) {
      return parent_name;
    }
    return parent.generic_string();
  }
  return path.filename().generic_string();
}

// Tracks sustained game-media read throughput over rolling active-I/O windows
// using non-overlapping wall time so concurrent guest I/O threads cannot
// double-count duration. Fires at most once until Reset().
class SlowDiskMonitor {
 public:
  explicit SlowDiskMonitor(SlowDiskMonitorConfig config = {})
      : config_(config) {}

  void Reset() {
    std::lock_guard<std::mutex> lock(mutex_);
    window_bytes_ = 0;
    window_active_ns_ = 0;
    last_end_ns_ = 0;
    has_samples_ = false;
    triggered_.store(false, std::memory_order_release);
  }

  void Reset(SlowDiskMonitorConfig config) {
    std::lock_guard<std::mutex> lock(mutex_);
    config_ = config;
    window_bytes_ = 0;
    window_active_ns_ = 0;
    last_end_ns_ = 0;
    has_samples_ = false;
    triggered_.store(false, std::memory_order_release);
  }

  bool is_triggered() const {
    return triggered_.load(std::memory_order_relaxed);
  }

  // Records a completed read [start_ns, end_ns] of bytes_read bytes. Returns a
  // SlowDiskReport once when sustained throughput drops below the configured
  // threshold.
  std::optional<SlowDiskReport> RecordRead(uint64_t bytes_read,
                                           uint64_t start_ns, uint64_t end_ns) {
    if (triggered_.load(std::memory_order_relaxed)) {
      return std::nullopt;
    }
    if (bytes_read == 0 || end_ns <= start_ns) {
      return std::nullopt;
    }
    const uint64_t elapsed_ns = end_ns - start_ns;
    if (bytes_read < config_.min_read_bytes &&
        elapsed_ns < config_.fast_path_elapsed_ns) {
      return std::nullopt;
    }

    std::lock_guard<std::mutex> lock(mutex_);
    if (triggered_.load(std::memory_order_relaxed)) {
      return std::nullopt;
    }
    if (bytes_read < config_.min_read_bytes &&
        elapsed_ns < config_.slow_single_read_ns) {
      return std::nullopt;
    }

    if (has_samples_ && start_ns > last_end_ns_ &&
        (start_ns - last_end_ns_) > config_.idle_reset_gap_ns) {
      window_bytes_ = 0;
      window_active_ns_ = 0;
      has_samples_ = false;
    }

    window_bytes_ += bytes_read;
    if (!has_samples_) {
      window_active_ns_ = elapsed_ns;
      last_end_ns_ = end_ns;
      has_samples_ = true;
    } else if (end_ns > last_end_ns_) {
      const uint64_t effective_start = std::max(start_ns, last_end_ns_);
      window_active_ns_ += (end_ns - effective_start);
      last_end_ns_ = end_ns;
    }

    const double active_seconds = static_cast<double>(window_active_ns_) * 1e-9;
    if (active_seconds < config_.min_active_seconds) {
      return std::nullopt;
    }
    if (window_bytes_ < config_.min_window_bytes &&
        active_seconds < config_.stalled_window_seconds) {
      return std::nullopt;
    }

    const double mb_per_sec =
        (static_cast<double>(window_bytes_) / (1024.0 * 1024.0)) /
        active_seconds;
    if (mb_per_sec >= config_.threshold_mb_per_sec) {
      // Sustained fast window: reset so a fast initial load cannot hide a
      // later storage or network slowdown.
      window_bytes_ = 0;
      window_active_ns_ = 0;
      has_samples_ = false;
      return std::nullopt;
    }

    triggered_.store(true, std::memory_order_release);
    return SlowDiskReport{mb_per_sec, window_bytes_, active_seconds};
  }

 private:
  SlowDiskMonitorConfig config_;
  std::mutex mutex_;
  uint64_t window_bytes_ = 0;
  uint64_t window_active_ns_ = 0;
  uint64_t last_end_ns_ = 0;
  bool has_samples_ = false;
  std::atomic<bool> triggered_{false};
};

}  // namespace vfs
}  // namespace xe

#endif  // XENIA_VFS_SLOW_DISK_MONITOR_H_
