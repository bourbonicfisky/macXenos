/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_UI_METAL_METAL_MOTION_ESTIMATOR_H_
#define XENIA_UI_METAL_METAL_MOTION_ESTIMATOR_H_

#include <cstdint>
#include <memory>

namespace xe {
namespace ui {
namespace metal {

// Shared GPU optical-flow, hybrid guest-depth, reactive-mask, and scene-cut
// estimator for Metal temporal consumers (MetalFX Temporal Upscaling and any
// future temporal upscaler).
//
// Produces per-frame:
//  - motion_texture (RG16Float, full input resolution): pixel-space motion
//    vectors pointing from current frame to previous frame (prev - curr),
//    matching MetalFX's motionVectorScale = 1.0 convention.
//  - depth_texture (R32Float, full input resolution): normalized reversed-Z
//    depth (0.0 = far, 1.0 = near), combining real guest scene depth (when
//    provided) with a 5-tap static-HUD near-depth lock.
//  - reactive_mask_texture (R8Unorm, full input resolution): [0, 1] confidence
//    mask highlighting disocclusions, alpha effects, and flow-match residuals
//    where temporal history should be down-weighted.
//  - scene_cut / static_frame zero-stall feedback (via async GPU ring buffer).
//
// Metal objects remain opaque (void*) so this header stays plain C++.
class MetalMotionEstimator {
 public:
  struct Output {
    void* prev_color_texture = nullptr;     // id<MTLTexture> RGBA8Unorm
    void* curr_color_texture = nullptr;     // id<MTLTexture> RGBA8Unorm
    void* motion_texture = nullptr;         // id<MTLTexture> RG16Float
    void* depth_texture = nullptr;          // id<MTLTexture> R32Float
    void* reactive_mask_texture = nullptr;  // id<MTLTexture> R8Unorm
    void* diff_buffer = nullptr;            // id<MTLBuffer> (1 float MAD)
    // True on first frame after reset/resize or when the previous frame's
    // async MAD exceeded the scene-cut threshold.
    bool history_reset = true;
    // True when valid motion vectors from prev -> curr were encoded into
    // motion_texture (false on the very first primed frame).
    bool has_motion = false;
    // True when real guest depth was fused into depth_texture this frame.
    bool used_guest_depth = false;
  };

  explicit MetalMotionEstimator(void* device);
  ~MetalMotionEstimator();

  MetalMotionEstimator(const MetalMotionEstimator&) = delete;
  MetalMotionEstimator& operator=(const MetalMotionEstimator&) = delete;

  void ResetHistory();

  void SetOpticalFlowEnabled(bool enabled);
  bool IsOpticalFlowEnabled() const;

  void SetGuestDepthEnabled(bool enabled);
  bool IsGuestDepthEnabled() const;

  void SetReactiveMaskEnabled(bool enabled);

  // Snapshots `color_texture` (`width`x`height` RGBA8Unorm) into internal
  // ping-pong history and encodes the optical-flow + hybrid depth + reactive
  // mask + scene-cut diff passes into `command_buffer`.
  //
  // `extra_motion_usage`, `extra_depth_usage`, `extra_reactive_usage` let
  // consumers (such as MTLFXTemporalScaler) OR in
  // their required MTLTextureUsage bits when textures are allocated.
  bool EncodeEstimate(void* command_buffer, void* color_texture, uint32_t width,
                      uint32_t height, bool force_reset, Output& out,
                      void* guest_depth_texture = nullptr,
                      bool guest_depth_reversed = true,
                      uint64_t extra_motion_usage = 0,
                      uint64_t extra_depth_usage = 0,
                      uint64_t extra_reactive_usage = 0,
                      uint64_t extra_color_usage = 0);

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace metal
}  // namespace ui
}  // namespace xe

#endif  // XENIA_UI_METAL_METAL_MOTION_ESTIMATOR_H_
