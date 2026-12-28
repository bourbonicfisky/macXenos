/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/apu/audio_workgroup_mac.h"

#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <os/object.h>
#include <pthread.h>

#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <utility>
#include <vector>

#include "xenia/apu/audio_driver.h"
#include "xenia/base/logging.h"

namespace xe {
namespace apu {

namespace {

std::mutex workgroups_mutex_;
// One for each open output, the newest last: that one is followed.
std::vector<std::pair<const void*, os_workgroup_t>> workgroups_;
std::atomic<uint32_t> workgroups_generation_{0};

bool IsAudioWorkgroupEnabled() {
  static const bool enabled = [] {
    const char* v = std::getenv("XE_AUDIO_WORKGROUP");
    return !v || std::strcmp(v, "0") != 0;
  }();
  return enabled;
}

// A workgroup takes real-time threads only.
bool MakeCurrentThreadRealtime() {
  mach_timebase_info_data_t timebase;
  mach_timebase_info(&timebase);
  const double ticks_per_ns = double(timebase.denom) / double(timebase.numer);
  const double period_ns = 1e9 * AudioDriver::kChannelSamplesDefault /
                           AudioDriver::kFrameFrequencyDefault;
  thread_time_constraint_policy_data_t policy = {};
  policy.period = uint32_t(period_ns * ticks_per_ns);
  policy.computation = uint32_t(period_ns * 0.5 * ticks_per_ns);
  policy.constraint = policy.period;
  policy.preemptible = 1;
  return thread_policy_set(pthread_mach_thread_np(pthread_self()),
                           THREAD_TIME_CONSTRAINT_POLICY,
                           reinterpret_cast<thread_policy_t>(&policy),
                           THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS;
}

void RemoveWorkgroupLocked(const void* owner) {
  std::erase_if(workgroups_, [owner](const auto& entry) {
    if (entry.first != owner) {
      return false;
    }
    os_release(entry.second);
    return true;
  });
}

}  // namespace

void PublishAudioWorkgroup(const void* owner, os_workgroup_t workgroup) {
  std::lock_guard<std::mutex> lock(workgroups_mutex_);
  RemoveWorkgroupLocked(owner);
  if (workgroup) {
    workgroups_.emplace_back(owner, workgroup);
  }
  workgroups_generation_.fetch_add(1, std::memory_order_release);
}

void WithdrawAudioWorkgroup(const void* owner) {
  PublishAudioWorkgroup(owner, nullptr);
}

AudioWorkgroupMember::AudioWorkgroupMember(const char* thread_name)
    : thread_name_(thread_name), enabled_(IsAudioWorkgroupEnabled()) {}

AudioWorkgroupMember::~AudioWorkgroupMember() { Leave(); }

void AudioWorkgroupMember::Leave() {
  if (joined_) {
    os_workgroup_leave(joined_, &token_);
    os_release(joined_);
    joined_ = nullptr;
  }
}

void AudioWorkgroupMember::Update() {
  if (!enabled_ ||
      workgroups_generation_.load(std::memory_order_acquire) == generation_) {
    return;
  }
  os_workgroup_t workgroup = nullptr;
  {
    std::lock_guard<std::mutex> lock(workgroups_mutex_);
    generation_ = workgroups_generation_.load(std::memory_order_relaxed);
    if (!workgroups_.empty()) {
      workgroup = workgroups_.back().second;
      os_retain(workgroup);
    }
  }
  if (workgroup == joined_) {
    if (workgroup) {
      os_release(workgroup);
    }
    return;
  }
  Leave();
  if (!workgroup) {
    return;
  }
  if (!realtime_) {
    realtime_ = MakeCurrentThreadRealtime();
    if (!realtime_) {
      XELOGW("{}: macOS refused real-time scheduling", thread_name_);
      os_release(workgroup);
      enabled_ = false;
      return;
    }
  }
  const int error = os_workgroup_join(workgroup, &token_);
  if (error) {
    XELOGW("{}: could not join the audio device's workgroup ({})",
           thread_name_, error);
    os_release(workgroup);
    return;
  }
  joined_ = workgroup;
  XELOGI("{}: scheduled with the audio device", thread_name_);
}

}  // namespace apu
}  // namespace xe
