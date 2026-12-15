/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/nui/kinect_view.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#include "xenia/base/cvar.h"
#include "xenia/kernel/nui/kinect_camera.h"

DEFINE_bool(kinect_preview, false,
            "Show the live Kinect preview overlay.", "Kernel");
DEFINE_string(kinect_preview_mode, "both",
              "Kinect preview panels (both, camera, depth).", "Kernel");
DEFINE_bool(kinect_preview_skeleton, true,
            "Draw tracked skeletons on the Kinect preview.", "Kernel");

namespace xe {
namespace kernel {
namespace nui {

namespace {

// Standard Xbox 360 NUI 20-joint skeleton bone connections.
constexpr int kBones[][2] = {
    {0, 1},   {1, 2},   {2, 3},    // Spine -> head.
    {2, 4},   {4, 5},   {5, 6},   {6, 7},    // Left arm.
    {2, 8},   {8, 9},   {9, 10},  {10, 11},  // Right arm.
    {0, 12},  {12, 13}, {13, 14}, {14, 15},  // Left leg.
    {0, 16},  {16, 17}, {17, 18}, {18, 19},  // Right leg.
};

void DepthMmToRgb(uint16_t mm, uint8_t& r, uint8_t& g, uint8_t& b) {
  if (mm == 0) {
    r = 18;
    g = 22;
    b = 28;
    return;
  }
  // Map 600 mm..4000 mm across warm red/yellow (close) -> green/cyan (ideal
  // Kinect play distance ~1.8-2.8 m) -> deep blue (far).
  const float t = std::clamp((float(mm) - 600.0f) / 3400.0f, 0.0f, 1.0f);
  const float h = t * 4.0f;
  float rf = 0.0f, gf = 0.0f, bf = 0.0f;
  if (h < 1.0f) {
    rf = 1.0f;
    gf = h;
    bf = 0.1f;
  } else if (h < 2.0f) {
    rf = 2.0f - h;
    gf = 1.0f;
    bf = 0.15f;
  } else if (h < 3.0f) {
    rf = 0.1f;
    gf = 1.0f;
    bf = h - 2.0f;
  } else {
    rf = 0.1f;
    gf = std::max(0.15f, 4.0f - h);
    bf = 1.0f;
  }
  r = uint8_t(rf * 255.0f);
  g = uint8_t(gf * 255.0f);
  b = uint8_t(bf * 255.0f);
}

void PutPixel(uint8_t* rgba, int stride, int w, int h, int x, int y, uint8_t r,
              uint8_t g, uint8_t b) {
  if (x < 0 || y < 0 || x >= w || y >= h) {
    return;
  }
  uint8_t* p = rgba + (y * stride + x) * 4;
  p[0] = r;
  p[1] = g;
  p[2] = b;
  p[3] = 255;
}

void DrawLine(uint8_t* rgba, int stride, int w, int h, int x0, int y0, int x1,
              int y1, uint8_t r, uint8_t g, uint8_t b) {
  int dx = std::abs(x1 - x0);
  int dy = std::abs(y1 - y0);
  int sx = x0 < x1 ? 1 : -1;
  int sy = y0 < y1 ? 1 : -1;
  int err = dx - dy;
  for (int step = 0; step < 640; ++step) {
    PutPixel(rgba, stride, w, h, x0, y0, r, g, b);
    PutPixel(rgba, stride, w, h, x0 + 1, y0, r, g, b);
    PutPixel(rgba, stride, w, h, x0, y0 + 1, r, g, b);
    if (x0 == x1 && y0 == y1) {
      break;
    }
    int e2 = err * 2;
    if (e2 > -dy) {
      err -= dy;
      x0 += sx;
    }
    if (e2 < dx) {
      err += dx;
      y0 += sy;
    }
  }
}

void DrawDot(uint8_t* rgba, int stride, int w, int h, int cx, int cy,
             int radius, uint8_t r, uint8_t g, uint8_t b) {
  for (int dy = -radius; dy <= radius; ++dy) {
    for (int dx = -radius; dx <= radius; ++dx) {
      if (dx * dx + dy * dy <= radius * radius) {
        PutPixel(rgba, stride, w, h, cx + dx, cy + dy, r, g, b);
      }
    }
  }
}

bool ProjectJoint(const KinectView::Joint& joint, int& x_out, int& y_out) {
  if (joint.state == 0 || joint.z <= 0.1f) {
    return false;
  }
  // Standard Kinect depth intrinsics scaled to 320x240.
  constexpr float kFocal = 285.63f;
  x_out = int(std::lround(160.0f + (joint.x / joint.z) * kFocal));
  y_out = int(std::lround(120.0f - (joint.y / joint.z) * kFocal));
  return true;
}

}  // namespace

KinectView::KinectView()
    : color_rgba_(size_t(kPanelWidth) * kPanelHeight * 4, 24),
      depth_rgba_(size_t(kPanelWidth) * kPanelHeight * 4, 24) {
  for (size_t i = 3; i < color_rgba_.size(); i += 4) {
    color_rgba_[i] = 255;
    depth_rgba_[i] = 255;
  }
}

KinectView& KinectView::Get() {
  static KinectView view;
  return view;
}

void KinectView::Configure(bool enabled, std::string_view mode,
                           bool show_skeleton) {
  std::lock_guard<std::mutex> lock(frame_mutex_);
  mode_ = mode == "camera" ? Mode::kCamera
                          : mode == "depth" ? Mode::kDepth : Mode::kBoth;
  show_skeleton_ = show_skeleton;
  enabled_.store(enabled);
  ++version_;
}

void KinectView::PublishPackedDepth(const uint8_t* packed_11bit, size_t size) {
  if (!enabled_.load() || size < KinectCamera::kDepthFrameBytes) {
    return;
  }
  std::vector<uint16_t> unpacked(size_t(KinectCamera::kDepthWidth) *
                                 KinectCamera::kDepthHeight);
  UnpackKinectDepth(packed_11bit, unpacked.data());
  std::vector<uint8_t> rgba(size_t(kPanelWidth) * kPanelHeight * 4);
  for (uint32_t y = 0; y < kPanelHeight; ++y) {
    const uint16_t* row = unpacked.data() + size_t(y * 2) * KinectCamera::kDepthWidth;
    uint8_t* dst = rgba.data() + size_t(y) * kPanelWidth * 4;
    for (uint32_t x = 0; x < kPanelWidth; ++x) {
      const uint16_t mm = KinectRawDepthToMillimeters(row[x * 2]);
      uint8_t r, g, b;
      DepthMmToRgb(mm, r, g, b);
      dst[x * 4 + 0] = r;
      dst[x * 4 + 1] = g;
      dst[x * 4 + 2] = b;
      dst[x * 4 + 3] = 255;
    }
  }
  std::lock_guard<std::mutex> lock(frame_mutex_);
  depth_rgba_.swap(rgba);
  has_depth_ = true;
  ++version_;
}

void KinectView::PublishBayerColor(const uint8_t* bayer, size_t size) {
  if (!enabled_.load() || size < KinectCamera::kColorFrameBytes) {
    return;
  }
  std::vector<uint8_t> rgba(size_t(kPanelWidth) * kPanelHeight * 4);
  // 2x2 GRBG Bayer quad -> 1 RGB pixel at 320x240.
  for (uint32_t y = 0; y < kPanelHeight; ++y) {
    const uint8_t* row0 = bayer + size_t(y * 2) * KinectCamera::kColorWidth;
    const uint8_t* row1 = row0 + KinectCamera::kColorWidth;
    uint8_t* dst = rgba.data() + size_t(y) * kPanelWidth * 4;
    for (uint32_t x = 0; x < kPanelWidth; ++x) {
      const uint32_t sx = x * 2;
      const uint8_t g0 = row0[sx];
      const uint8_t r = row0[sx + 1];
      const uint8_t b = row1[sx];
      const uint8_t g1 = row1[sx + 1];
      dst[x * 4 + 0] = r;
      dst[x * 4 + 1] = uint8_t((uint16_t(g0) + uint16_t(g1)) >> 1);
      dst[x * 4 + 2] = b;
      dst[x * 4 + 3] = 255;
    }
  }
  std::lock_guard<std::mutex> lock(frame_mutex_);
  color_rgba_.swap(rgba);
  has_color_ = true;
  ++version_;
}

void KinectView::PublishSkeletons(const Skeleton skeletons[kSkeletonCount]) {
  if (!enabled_.load()) {
    return;
  }
  std::lock_guard<std::mutex> lock(frame_mutex_);
  std::memcpy(skeletons_, skeletons, sizeof(skeletons_));
  skeleton_time_ = std::chrono::steady_clock::now();
  ++version_;
}

void KinectView::StartStandalonePreview(
    const std::filesystem::path& storage_root) {
  std::lock_guard<std::mutex> lock(standalone_mutex_);
  if (standalone_camera_) {
    return;
  }
  auto camera = KinectCamera::Open(storage_root);
  if (!camera) {
    return;
  }
  enabled_.store(true);
  const bool started = camera->Start(
      [this](const uint8_t* data, size_t size, uint32_t) {
        PublishPackedDepth(data, size);
      },
      [this](const uint8_t* data, size_t size, uint32_t) {
        PublishBayerColor(data, size);
      });
  if (!started) {
    camera->Stop();
    return;
  }
  standalone_camera_ = std::move(camera);
}

void KinectView::StopStandalonePreview() {
  std::unique_ptr<KinectCamera> camera;
  {
    std::lock_guard<std::mutex> lock(standalone_mutex_);
    camera = std::move(standalone_camera_);
  }
  if (camera) {
    camera->Stop();
  }
}

bool KinectView::IsStandaloneActive() const {
  return standalone_camera_ != nullptr;
}

int KinectView::DrawSkeletons(uint8_t* dst_rgba, int dst_stride_px) {
  int tracked_count = 0;
  const bool recent =
      skeleton_time_.time_since_epoch().count() != 0 &&
      std::chrono::steady_clock::now() - skeleton_time_ <
          std::chrono::milliseconds(500);
  if (!recent) {
    return 0;
  }
  for (int i = 0; i < kSkeletonCount; ++i) {
    const Skeleton& s = skeletons_[i];
    if (s.state != 2) {
      continue;
    }
    ++tracked_count;
    if (!show_skeleton_) {
      continue;
    }
    for (const auto& bone : kBones) {
      int x0, y0, x1, y1;
      if (ProjectJoint(s.joints[bone[0]], x0, y0) &&
          ProjectJoint(s.joints[bone[1]], x1, y1)) {
        DrawLine(dst_rgba, dst_stride_px, int(kPanelWidth), int(kPanelHeight),
                 x0, y0, x1, y1, 80, 255, 120);
      }
    }
    for (int j = 0; j < kJointCount; ++j) {
      int x, y;
      if (!ProjectJoint(s.joints[j], x, y)) {
        continue;
      }
      const bool tracked = s.joints[j].state == 2;
      DrawDot(dst_rgba, dst_stride_px, int(kPanelWidth), int(kPanelHeight), x,
              y, tracked ? 3 : 2, tracked ? 255 : 255, tracked ? 255 : 210,
              tracked ? 255 : 40);
    }
  }
  return tracked_count;
}

bool KinectView::CopyPreviewRgba(std::vector<uint8_t>& rgba_out,
                                 uint32_t& width_out, uint64_t& version_out,
                                 int& tracked_count_out) {
  std::lock_guard<std::mutex> lock(frame_mutex_);
  const bool camera = mode_ != Mode::kDepth;
  const bool depth = mode_ != Mode::kCamera;
  if (!(camera && has_color_) && !(depth && has_depth_)) {
    return false;
  }
  version_out = version_;
  width_out = mode_ == Mode::kBoth ? kPanelWidth * 2 : kPanelWidth;
  rgba_out.resize(size_t(width_out) * kPanelHeight * 4);
  constexpr size_t panel_bytes = kPanelWidth * 4;
  for (uint32_t y = 0; y < kPanelHeight; ++y) {
    uint8_t* row = rgba_out.data() + size_t(y) * width_out * 4;
    if (camera) {
      std::memcpy(row, color_rgba_.data() + y * panel_bytes, panel_bytes);
      row += panel_bytes;
    }
    if (depth) {
      std::memcpy(row, depth_rgba_.data() + y * panel_bytes, panel_bytes);
    }
  }
  // Keep the color panel clean in the original side-by-side layout.
  tracked_count_out = DrawSkeletons(
      rgba_out.data() + (width_out - kPanelWidth) * 4, int(width_out));
  return true;
}

bool KinectView::EncodePreviewBmp(std::vector<uint8_t>& bmp_out) {
  std::vector<uint8_t> rgba;
  uint32_t w = 0;
  uint64_t version = 0;
  int tracked = 0;
  if (!CopyPreviewRgba(rgba, w, version, tracked)) {
    return false;
  }
  const uint32_t h = kPanelHeight;
  const uint32_t row_bytes = w * 3;  // Both widths are 4-byte aligned.
  const uint32_t pixel_bytes = row_bytes * h;
  const uint32_t file_size = 54 + pixel_bytes;
  bmp_out.resize(file_size);
  uint8_t* hdr = bmp_out.data();
  std::memset(hdr, 0, 54);
  hdr[0] = 'B';
  hdr[1] = 'M';
  auto put32 = [](uint8_t* p, uint32_t v) {
    p[0] = uint8_t(v);
    p[1] = uint8_t(v >> 8);
    p[2] = uint8_t(v >> 16);
    p[3] = uint8_t(v >> 24);
  };
  auto put16 = [](uint8_t* p, uint16_t v) {
    p[0] = uint8_t(v);
    p[1] = uint8_t(v >> 8);
  };
  put32(hdr + 2, file_size);
  put32(hdr + 10, 54);
  put32(hdr + 14, 40);
  put32(hdr + 18, w);
  put32(hdr + 22, uint32_t(-int32_t(h)));  // Top-down BMP.
  put16(hdr + 26, 1);
  put16(hdr + 28, 24);
  put32(hdr + 34, pixel_bytes);

  uint8_t* dst = bmp_out.data() + 54;
  const uint8_t* src = rgba.data();
  for (size_t i = 0; i < size_t(w) * h; ++i) {
    dst[i * 3 + 0] = src[i * 4 + 2];  // B
    dst[i * 3 + 1] = src[i * 4 + 1];  // G
    dst[i * 3 + 2] = src[i * 4 + 0];  // R
  }
  return true;
}

}  // namespace nui
}  // namespace kernel
}  // namespace xe
