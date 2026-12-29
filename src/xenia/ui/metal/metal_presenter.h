/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_UI_METAL_METAL_PRESENTER_H_
#define XENIA_UI_METAL_METAL_PRESENTER_H_

#include <array>
#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string_view>
#include <utility>

#include "xenia/ui/metal/metal_present_pacer.h"
#include "xenia/ui/presenter.h"
#include "xenia/ui/surface.h"

namespace xe {
namespace ui {
namespace metal {

class MetalFxTemporalScaler;
class MetalMotionEstimator;
class MetalPresenter;

// Refresh context handed to the guest-output refresher (the command processor's
// IssueSwap). Exposes the mailbox MTLTexture the producer must fill with the
// current frontbuffer, plus optional scene-depth and temporal-jitter plumbing
// for MetalFX Temporal Upscaling. Metal objects stay
// opaque (void*).
class MetalGuestOutputRefreshContext : public Presenter::GuestOutputRefreshContext {
 public:
  MetalGuestOutputRefreshContext(bool& is_8bpc_out_ref, void* target_texture,
                                 MetalPresenter* presenter = nullptr,
                                 uint32_t mailbox_index = 0,
                                 bool want_scene_depth = false)
      : GuestOutputRefreshContext(is_8bpc_out_ref),
        target_texture_(target_texture),
        presenter_(presenter),
        mailbox_index_(mailbox_index),
        want_scene_depth_(want_scene_depth) {}

  // id<MTLTexture> to write the current frontbuffer into. Not owned.
  void* target_texture() const { return target_texture_; }

  // True when an active temporal consumer (e.g. MetalFX Temporal) can use a
  // full-frame R32Float scene depth texture alongside the color frontbuffer.
  bool want_scene_depth() const { return want_scene_depth_; }

  // Lazily allocates/resizes the mailbox slot's Private R32Float depth texture
  // (ShaderRead). Returns nullptr if depth is not wanted or allocation fails.
  void* AcquireDepthTexture(uint32_t width, uint32_t height);

  void MarkSceneDepthWritten(bool reversed) {
    scene_depth_provided_ = true;
    scene_depth_reversed_ = reversed;
  }
  bool scene_depth_provided() const { return scene_depth_provided_; }
  bool scene_depth_reversed() const { return scene_depth_reversed_; }

  void SetTemporalJitter(float x, float y) {
    temporal_jitter_x_ = x;
    temporal_jitter_y_ = y;
  }
  float temporal_jitter_x() const { return temporal_jitter_x_; }
  float temporal_jitter_y() const { return temporal_jitter_y_; }

 private:
  void* target_texture_;
  MetalPresenter* presenter_ = nullptr;
  uint32_t mailbox_index_ = 0;
  bool want_scene_depth_ = false;
  bool scene_depth_provided_ = false;
  bool scene_depth_reversed_ = true;
  float temporal_jitter_x_ = 0.0f;
  float temporal_jitter_y_ = 0.0f;
};

// Draw context handed to the UI immediate drawers during a paint. Carries the
// in-flight command buffer and the render encoder already open on the
// CAMetalLayer drawable, so overlay draws land in the SAME pass as the
// guest-output blit, after it and before endEncoding. That is what keeps
// overlay drawing off guest state entirely: it composites into the drawable and
// never touches EDRAM, guest render targets, or guest memory.
//
// Metal objects stay opaque (void*) so this header remains plain C++, matching
// MetalGuestOutputRefreshContext above. Neither pointer is owned: both are
// valid only for the duration of the ExecuteUIDrawersFromUIThread call.
class MetalUIDrawContext final : public UIDrawContext {
 public:
  MetalUIDrawContext(Presenter& presenter, uint32_t render_target_width,
                     uint32_t render_target_height, void* command_buffer,
                     void* render_encoder)
      : UIDrawContext(presenter, render_target_width, render_target_height),
        command_buffer_(command_buffer),
        render_encoder_(render_encoder) {}

  // id<MTLCommandBuffer>. Not owned.
  void* command_buffer() const { return command_buffer_; }
  // id<MTLRenderCommandEncoder>, already open on the drawable. Not owned.
  void* render_encoder() const { return render_encoder_; }

 private:
  void* command_buffer_;
  void* render_encoder_;
};

// Metal presenter. Owns a CAMetalLayer connection and paints the guest output
// into its drawable through the shared guest output paint flow (bilinear
// stretching, AMD FidelityFX CAS sharpening / resampling, FSR upscaling, and
// dithering, with letterboxing), then the UI overlays on top.
// Metal/Objective-C objects are held as opaque pointers so this header stays
// usable from plain C++.
class MetalPresenter : public Presenter {
 public:
  ~MetalPresenter() override;

  // device is an id<MTLDevice>, command_queue an id<MTLCommandQueue>, both
  // owned by the MetalProvider (retained there for the presenter's lifetime).
  static std::unique_ptr<MetalPresenter> Create(
      HostGpuLossCallback host_gpu_loss_callback, void* device,
      void* command_queue);

  Surface::TypeFlags GetSupportedSurfaceTypes() const override;

  // GPU-fault recovery: points the presenter at the provider's recreated
  // command queue after the driver revoked the old one (whose submissions are
  // ignored forever). The old queue object stays retained by the provider, so
  // a paint racing this setter uses a dead-but-valid queue for one frame.
  void SetCommandQueue(void* command_queue) { command_queue_ = command_queue; }

  bool CaptureGuestOutput(RawImage& image_out) override;

  bool SupportsGuestOutputPaintEffect(
      GuestOutputPaintConfig::Effect effect) const override;
  bool SupportsMetal4() const override;
  std::string_view renderer_short_name() const override;

  // Shared motion/depth/reactive estimator available to MetalFX Temporal and
  // any future temporal consumer.
  MetalMotionEstimator* EnsureMotionEstimator();

 protected:
  SurfacePaintConnectResult ConnectOrReconnectPaintingToSurfaceFromUIThread(
      Surface& new_surface, uint32_t new_surface_width,
      uint32_t new_surface_height, bool was_paintable,
      bool& is_vsync_implicit_out) override;
  void DisconnectPaintingFromSurfaceFromUIThreadImpl() override;
  void OnMonitorUpdatedFromUIThread() override;
  void OnGuestOutputPaintConfigUpdatedFromUIThread(
      const GuestOutputPaintConfig& new_config) override;

  bool RefreshGuestOutputImpl(
      uint32_t mailbox_index, uint32_t frontbuffer_width,
      uint32_t frontbuffer_height,
      std::function<bool(GuestOutputRefreshContext& context)> refresher,
      bool& is_8bpc_out_ref) override;

  PaintResult PaintAndPresentImpl(bool execute_ui_drawers) override;

 private:
  MetalPresenter(HostGpuLossCallback host_gpu_loss_callback, void* device,
                 void* command_queue);

  // Ensures the mailbox texture at `index` is an `width`x`height` RGBA8 render
  // target usable as a shader input. Recreated on size change. Returns the
  // id<MTLTexture> (as void*), or nullptr on failure.
  void* EnsureGuestOutputTexture(uint32_t index, uint32_t width,
                                 uint32_t height);
  friend class MetalGuestOutputRefreshContext;
  void* EnsureGuestOutputDepthTexture(uint32_t index, uint32_t width,
                                      uint32_t height);
  static const char* GetGuestOutputPaintEffectName(
      GuestOutputPaintEffect effect);
  // Lazily loads the guest output paint shaders and creates the sampler.
  // Returns false (and keeps returning false) if they can't be loaded.
  bool EnsureGuestOutputPaintResources();
  // The id<MTLRenderPipelineState> for an effect drawing either into an
  // intermediate texture or into the drawable, created on first use. Returns
  // nullptr on failure.
  void* GetGuestOutputPaintPipeline(GuestOutputPaintEffect effect,
                                    bool to_drawable);
  // Ensures the intermediate texture `index` (the output of effect `index`
  // when another effect follows) is `width`x`height`. Returns the
  // id<MTLTexture>, or nullptr on failure.
  void* EnsureGuestOutputIntermediateTexture(size_t index, uint32_t width,
                                             uint32_t height);
  // Encodes effect `effect_index` of the flow into `render_encoder`, reading
  // `source_texture` and writing a `target_width`x`target_height` target.
  // Returns false if the pipeline is unavailable.
  bool EncodeGuestOutputPaintEffect(void* render_encoder,
                                    const GuestOutputPaintFlow& flow,
                                    size_t effect_index,
                                    const GuestOutputPaintConfig& config,
                                    void* source_texture, bool to_drawable,
                                    uint32_t target_width,
                                    uint32_t target_height);
  // The MetalFX spatial scaler (id<MTLFXSpatialScaler>) from the guest output
  // size to the output size, and its output texture, recreated when a size
  // changes. Returns nullptr if MetalFX can't scale between these sizes; the
  // output texture is written to `output_texture_out`.
  void* EnsureMetalFxScaler(uint32_t input_width, uint32_t input_height,
                            uint32_t output_width, uint32_t output_height,
                            void* command_buffer, void*& output_texture_out);
  // Encodes the post-MetalFX 1:1 RCAS sharpening pass into `render_encoder`,
  // writing directly to the drawable.
  bool EncodeMetalFxRcasPass(void* render_encoder,
                             const GuestOutputPaintFlow& flow,
                             size_t effect_index, float sharpness, bool dither,
                             void* source_texture, uint32_t target_width,
                             uint32_t target_height);
  // Encodes the Lanczos-2 anti-ringing downscale pass into `render_encoder`,
  // writing directly to the drawable when downscaling (e.g. 2x/3x -> 1080p).
  bool EncodeLanczosDownscalePass(void* render_encoder,
                                  const GuestOutputPaintFlow& flow,
                                  size_t effect_index, bool dither,
                                  void* source_texture, uint32_t source_width,
                                  uint32_t source_height, uint32_t target_width,
                                  uint32_t target_height);
  void* GetLanczosDownscalePipeline(bool dither);
  // Logs the effect chain when it differs from the previous paint's.
  void LogGuestOutputPaintFlowIfChanged(const GuestOutputPaintFlow& flow);

  // Encodes scaling/sharpening/downscaling + optional UI overlays and presents
  // `source_texture` to `layer_ptr`. Caller holds `present_mutex_`.
  bool EncodeAndPresentTextureLocked(
      void* layer_ptr, void* command_buffer, void* source_texture,
      const GuestOutputProperties& guest_output_properties,
      const GuestOutputPaintConfig& guest_output_paint_config,
      bool execute_ui_drawers, double present_after_min_duration,
      uint64_t frame_seq, void* guest_depth_texture = nullptr,
      bool guest_depth_reversed = true, float guest_jitter_x = 0.0f,
      float guest_jitter_y = 0.0f, double* out_nd_wait_seconds = nullptr);

  // id<MTLDevice> / id<MTLCommandQueue>, owned by the provider.
  void* device_ = nullptr;
  void* command_queue_ = nullptr;

  // Guards encoding/presenting so the guest-output and UI threads never race
  // on shared presenter resources.
  // Lock ordering: always acquire present_mutex_ before surface_mutex_.
  std::mutex present_mutex_;

  // CAMetalLayer* for the currently connected surface (not retained beyond the
  // connection; owned by the window). Guarded because painting may occur off the
  // UI thread for guest output.
  std::mutex surface_mutex_;
  void* metal_layer_ = nullptr;
  double display_max_hz_ = 60.0;

  // metal_even_frame_pacing and metal_log_frame_pacing. The log outlives the
  // presenter in the drawables' handlers.
  struct PresentPacingLog {
    std::mutex mutex;
    PresentPacingStats stats;
    uint64_t never_shown = 0;
  };
  PresentPacer present_pacer_;
  double present_blocked_seconds_ = 0.0;
  bool log_present_pacing_ = false;
  std::shared_ptr<PresentPacingLog> present_pacing_log_;

  uint64_t last_painted_guest_seq_ = 0;

  // Guest-output mailbox images (id<MTLTexture>, retained), one per mailbox
  // slot, plus their current sizes so we can detect a resolution change.
  std::array<void*, kGuestOutputMailboxSize> guest_output_textures_{};
  std::array<uint32_t, kGuestOutputMailboxSize> guest_output_texture_widths_{};
  std::array<uint32_t, kGuestOutputMailboxSize> guest_output_texture_heights_{};
  // Optional per-mailbox full-frame R32Float scene depth + temporal jitter.
  std::array<void*, kGuestOutputMailboxSize> guest_output_depth_textures_{};
  std::array<uint32_t, kGuestOutputMailboxSize> guest_output_depth_widths_{};
  std::array<uint32_t, kGuestOutputMailboxSize> guest_output_depth_heights_{};
  std::array<bool, kGuestOutputMailboxSize> guest_output_depth_valid_{};
  std::array<bool, kGuestOutputMailboxSize> guest_output_depth_reversed_{};
  std::array<float, kGuestOutputMailboxSize> guest_output_jitter_x_{};
  std::array<float, kGuestOutputMailboxSize> guest_output_jitter_y_{};
  std::atomic<uint64_t> guest_frame_seq_{0};
  std::atomic<bool> want_scene_depth_{false};

  // Guest output paint shaders (id<MTLFunction>, retained): the shared
  // rectangle vertex shader and one pixel shader per effect. Loaded on the
  // first paint with guest output.
  bool guest_output_paint_resources_loaded_ = false;
  bool guest_output_paint_resources_failed_ = false;
  void* guest_output_paint_vs_ = nullptr;
  std::array<void*, size_t(GuestOutputPaintEffect::kCount)>
      guest_output_paint_ps_{};
  // Linear clamp-to-edge sampler (id<MTLSamplerState>, retained).
  void* guest_output_paint_sampler_ = nullptr;
  // id<MTLRenderPipelineState> (retained) per effect, [0] for intermediate
  // textures, [1] for the drawable.
  std::array<std::array<void*, 2>, size_t(GuestOutputPaintEffect::kCount)>
      guest_output_paint_pipelines_{};

  // Intermediate textures between effects (id<MTLTexture>, retained).
  std::array<void*, kMaxGuestOutputPaintEffects - 1>
      guest_output_intermediate_textures_{};
  std::array<std::pair<uint32_t, uint32_t>, kMaxGuestOutputPaintEffects - 1>
      guest_output_intermediate_texture_sizes_{};

  // MetalFX spatial scaling (id<MTLFXSpatialScaler> and id<MTLTexture>,
  // retained), for the sizes below.
  void* metalfx_scaler_ = nullptr;
  // The scaler is an MTL4FXSpatialScaler.
  bool metalfx_metal4_ = false;
  void* metalfx_output_texture_ = nullptr;
  uint32_t metalfx_input_width_ = 0;
  uint32_t metalfx_input_height_ = 0;
  uint32_t metalfx_output_width_ = 0;
  uint32_t metalfx_output_height_ = 0;
  // Sizes MetalFX failed for, so creation isn't retried every paint.
  uint32_t metalfx_failed_sizes_[4] = {};

  // Shared optical-flow / guest-depth / reactive-mask estimator + Apple
  // MetalFX Temporal Scaler.
  std::unique_ptr<MetalMotionEstimator> motion_estimator_;
  std::unique_ptr<MetalFxTemporalScaler> temporal_scaler_;
  uint64_t temporal_last_frame_seq_ = UINT64_MAX;
  void* temporal_last_source_tex_ = nullptr;
  bool temporal_was_active_ = false;

  // Embedded Lanczos-2 anti-ringing downscale pipelines ([0] plain, [1] dither).
  void* lanczos_downscale_pipelines_[2] = {};
  bool lanczos_downscale_failed_ = false;

  // The effect chain of the last paint, for logging changes to it.
  size_t last_logged_effect_count_ = SIZE_MAX;
  std::array<GuestOutputPaintEffect, kMaxGuestOutputPaintEffects>
      last_logged_effects_{};
  std::array<std::pair<uint32_t, uint32_t>, kMaxGuestOutputPaintEffects>
      last_logged_effect_output_sizes_{};
};

}  // namespace metal
}  // namespace ui
}  // namespace xe

#endif  // XENIA_UI_METAL_METAL_PRESENTER_H_
