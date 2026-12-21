/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_UI_METAL_METAL_FX_TEMPORAL_SCALER_H_
#define XENIA_UI_METAL_METAL_FX_TEMPORAL_SCALER_H_

#include <cstdint>
#include <memory>

namespace xe {
namespace ui {
namespace metal {

class MetalMotionEstimator;

// Apple MetalFX Temporal Upscaling (MTLFXTemporalScaler, macOS 13+, with
// reactiveMaskTexture on macOS 14.4+) driven by the shared
// MetalMotionEstimator (4-level gradient optical flow + real guest scene depth
// + reactive mask + zero-stall scene-cut detection).
//
// Supports 1.0x native temporal anti-aliasing up to the device's max MetalFX
// temporal scale factor (typically 3.0x; larger display targets are clamped to
// maxScale and stretched cleanly by the presenter's final pass).
//
// Metal objects stay opaque (void*) so this header stays plain C++.
class MetalFxTemporalScaler {
 public:
  // If `shared_motion_estimator` is non-null, borrows it (caller owns it);
  // otherwise owns a private MetalMotionEstimator.
  explicit MetalFxTemporalScaler(
      void* device, MetalMotionEstimator* shared_motion_estimator = nullptr);
  ~MetalFxTemporalScaler();

  MetalFxTemporalScaler(const MetalFxTemporalScaler&) = delete;
  MetalFxTemporalScaler& operator=(const MetalFxTemporalScaler&) = delete;

  static bool IsSupported(void* device);

  void ResetHistory();

  MetalMotionEstimator* motion_estimator() const;

  // Encodes motion estimation + MTLFXTemporalScaler into `command_buffer`.
  // On success returns true and populates `out_texture` (id<MTLTexture>,
  // Private, ShaderRead) and its actual dimensions (`out_width`, `out_height`,
  // clamped within the device's supported temporal scale range).
  bool EncodeStep(void* command_buffer, void* color_texture,
                  uint32_t input_width, uint32_t input_height,
                  uint32_t target_output_width, uint32_t target_output_height,
                  void* guest_depth_texture, bool guest_depth_reversed,
                  float jitter_x, float jitter_y, bool force_reset,
                  void*& out_texture, uint32_t& out_width,
                  uint32_t& out_height);

  // Returns the last valid upscaled output texture (if sizes still match) so
  // redundant UI-overlay repaints on the same guest frame don't double-feed
  // temporal history.
  bool GetCachedOutput(uint32_t input_width, uint32_t input_height,
                       uint32_t target_output_width,
                       uint32_t target_output_height, void*& out_texture,
                       uint32_t& out_width, uint32_t& out_height) const;

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace metal
}  // namespace ui
}  // namespace xe

#endif  // XENIA_UI_METAL_METAL_FX_TEMPORAL_SCALER_H_
