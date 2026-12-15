/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_NUI_KINECT_VIEW_H_
#define XENIA_KERNEL_NUI_KINECT_VIEW_H_

#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <mutex>
#include <vector>

namespace xe {
namespace kernel {
namespace nui {

class KinectCamera;

// Shared live preview buffer for the Kinect's color stream, false-color depth
// stream, and tracked skeleton overlay. Feeds both the in-game corner overlay
// and the Preferences dashboard preview (xenia-blades:///kinect-preview.bmp).
class KinectView {
 public:
  static constexpr uint32_t kPanelWidth = 320;
  static constexpr uint32_t kPanelHeight = 240;
  static constexpr uint32_t kCompositeWidth = kPanelWidth * 2;
  static constexpr uint32_t kCompositeHeight = kPanelHeight;
  static constexpr int kSkeletonCount = 6;
  static constexpr int kJointCount = 20;

  struct Joint {
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;
    uint32_t state = 0;  // 0 untracked, 1 inferred, 2 tracked.
  };
  struct Skeleton {
    uint32_t state = 0;  // 2 tracked.
    Joint joints[kJointCount];
  };

  static KinectView& Get();

  void SetEnabled(bool enabled) { enabled_.store(enabled); }
  bool IsEnabled() const { return enabled_.load(); }

  // Publishes live frames from PsCamDevice (or standalone preview). Cheap
  // no-op when preview is disabled.
  void PublishPackedDepth(const uint8_t* packed_11bit, size_t size);
  void PublishBayerColor(const uint8_t* bayer_640x480, size_t size);
  void PublishSkeletons(const Skeleton skeletons[kSkeletonCount]);

  // Starts/stops a standalone USB camera stream for the Preferences dashboard
  // when no title is running. PsCamDevice stops this automatically before
  // claiming the camera for a title.
  void StartStandalonePreview(const std::filesystem::path& storage_root);
  void StopStandalonePreview();
  bool IsStandaloneActive() const;

  // Copies the latest 640x240 RGBA side-by-side composite (color | depth +
  // skeletons). Returns false if no frame has arrived yet.
  bool CopyCompositeRgba(std::vector<uint8_t>& rgba_out, uint64_t& version_out,
                         int& tracked_count_out);

  // Encodes the latest 640x240 composite as an uncompressed 24-bit BMP for
  // WebKit (xenia-blades:///kinect-preview.bmp).
  bool EncodePreviewBmp(std::vector<uint8_t>& bmp_out);

 private:
  KinectView();
  void RenderDepthWithSkeletons(uint8_t* dst_rgba, int dst_stride_px,
                                int& tracked_count_out);

  std::atomic<bool> enabled_{false};

  std::mutex frame_mutex_;
  std::vector<uint8_t> color_rgba_;  // 320x240x4
  std::vector<uint8_t> depth_rgba_;  // 320x240x4
  bool has_color_ = false;
  bool has_depth_ = false;
  uint64_t version_ = 0;
  Skeleton skeletons_[kSkeletonCount] = {};
  std::chrono::steady_clock::time_point skeleton_time_{};

  std::mutex standalone_mutex_;
  std::unique_ptr<KinectCamera> standalone_camera_;
};

}  // namespace nui
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_NUI_KINECT_VIEW_H_
