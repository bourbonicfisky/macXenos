/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_NUI_NUI_HUD_H_
#define XENIA_KERNEL_NUI_NUI_HUD_H_

#include <chrono>
#include <cstdint>
#include <cstdio>
#include <mutex>

namespace xe {
namespace kernel {
namespace nui {

// Tracks skeleton frames handed to XAM each frame (message 0x2B002) and drives
// the hand cursor for Kinect system dialogs.
class NuiHud {
 public:
  static constexpr int kSkeletonCount = 6;
  static constexpr int kJointCount = 20;

  ~NuiHud();

  // True once per deliberate Guide hold. The caller opens the UI after
  // the skeleton lock has been released.
  using Clock = std::chrono::steady_clock;
  bool OnSkeletonFrame(const uint8_t* message, uint32_t size,
                       Clock::time_point now = Clock::now());

  // Normalized (0..1) hand cursor coordinates for the given tracking ID (or
  // any tracked player if 0 or not in view). False if no recent tracked frame.
  bool GetHandCursor(uint32_t tracking_id, float& x_out, float& y_out);

 private:
  struct Joint {
    float x, y, z;
    uint32_t state;  // 0 not tracked, 1 inferred, 2 tracked.
  };
  struct Skeleton {
    uint32_t state;  // 2 tracked.
    uint32_t tracking_id;
    uint32_t quality_flags;
    Joint joints[kJointCount];
  };

  void LogSkeletons();
  bool UpdateGuide();

  struct GuideHold {
    uint32_t id = 0;
    Clock::time_point start;
    Clock::time_point last;
    bool fired = false;
  };
  GuideHold guide_[kSkeletonCount] = {};

  std::mutex mutex_;
  Skeleton skeletons_[kSkeletonCount] = {};
  std::chrono::steady_clock::time_point frame_time_;
  uint32_t cursor_tracking_id_ = 0;
  int cursor_hand_ = -1;
  float cursor_x_ = 0.5f;
  float cursor_y_ = 0.5f;

  FILE* skeleton_log_ = nullptr;
  bool skeleton_log_failed_ = false;
  std::chrono::steady_clock::time_point skeleton_log_start_;
  uint32_t skeleton_log_frames_ = 0;
};

}  // namespace nui
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_NUI_NUI_HUD_H_
