/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/ui/metal/metal_fx_temporal_scaler.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>

#include <algorithm>
#include <cmath>
#include <iterator>

#include "xenia/base/logging.h"
#include "xenia/ui/metal/metal_motion_estimator.h"
#include "xenia/ui/metal/metal4_queue.h"

namespace xe {
namespace ui {
namespace metal {

struct MetalFxTemporalScaler::Impl {
  id<MTLDevice> device = nil;
  std::unique_ptr<MetalMotionEstimator> owned_motion;
  MetalMotionEstimator* motion = nullptr;

  id<MTLFXTemporalScalerBase> scaler = nil;
  // An MTL4FXTemporalScaler; else an MTLFXTemporalScaler.
  bool metal4 = false;
  id<MTLTexture> output_tex = nil;
  uint32_t input_width = 0;
  uint32_t input_height = 0;
  uint32_t target_output_width = 0;
  uint32_t target_output_height = 0;
  uint32_t actual_output_width = 0;
  uint32_t actual_output_height = 0;
  bool reactive_enabled = false;
  bool has_valid_output = false;
  uint32_t failed_sizes[4] = {};

  Impl(void* dev, MetalMotionEstimator* shared)
      : device((__bridge id<MTLDevice>)dev) {
    if (shared) {
      motion = shared;
    } else {
      owned_motion = std::make_unique<MetalMotionEstimator>(dev);
      motion = owned_motion.get();
    }
  }

  void ComputeClampedOutput(uint32_t in_w, uint32_t in_h, uint32_t req_w,
                            uint32_t req_h, uint32_t& out_w,
                            uint32_t& out_h) const {
    float min_scale = 1.0f;
    float max_scale = 3.0f;
    if (@available(macOS 14.0, *)) {
      min_scale = std::max(
          1.0f,
          [MTLFXTemporalScalerDescriptor
              supportedInputContentMinScaleForDevice:device]);
      max_scale = std::max(
          min_scale,
          [MTLFXTemporalScalerDescriptor
              supportedInputContentMaxScaleForDevice:device]);
    }
    const uint32_t min_w =
        std::max(in_w, uint32_t(std::ceil(double(in_w) * double(min_scale))));
    const uint32_t min_h =
        std::max(in_h, uint32_t(std::ceil(double(in_h) * double(min_scale))));
    const uint32_t max_w =
        std::max(min_w, uint32_t(std::floor(double(in_w) * double(max_scale))));
    const uint32_t max_h =
        std::max(min_h, uint32_t(std::floor(double(in_h) * double(max_scale))));
    out_w = std::clamp(req_w, min_w, max_w);
    out_h = std::clamp(req_h, min_h, max_h);
  }

  bool EnsureScaler(uint32_t in_w, uint32_t in_h, uint32_t req_w,
                    uint32_t req_h, id<MTLCommandBuffer> command_buffer,
                    bool& newly_created) {
    newly_created = false;
    if (!device || in_w < 32 || in_h < 32 || req_w < in_w || req_h < in_h) {
      return false;
    }
    uint32_t clamped_w = 0, clamped_h = 0;
    ComputeClampedOutput(in_w, in_h, req_w, req_h, clamped_w, clamped_h);

    if (scaler && output_tex && input_width == in_w && input_height == in_h &&
        actual_output_width == clamped_w && actual_output_height == clamped_h) {
      target_output_width = req_w;
      target_output_height = req_h;
      return true;
    }

    const uint32_t sizes[4] = {in_w, in_h, clamped_w, clamped_h};
    if (std::equal(std::begin(sizes), std::end(sizes),
                   std::begin(failed_sizes))) {
      return false;
    }

    scaler = nil;
    output_tex = nil;
    has_valid_output = false;

    if (![MTLFXTemporalScalerDescriptor supportsDevice:device]) {
      std::copy(std::begin(sizes), std::end(sizes), std::begin(failed_sizes));
      return false;
    }

    // Prefer 10bpc output (matching the presenter's intermediates), fall back
    // to 8bpc if the device rejects 10bpc for temporal scaling.
    id<MTLFXTemporalScalerBase> created = nil;
    bool created_metal4 = false;
    MTLPixelFormat chosen_fmt = MTLPixelFormatRGBA8Unorm;
    bool chosen_reactive = false;
    for (MTLPixelFormat out_fmt :
         {MTLPixelFormatRGB10A2Unorm, MTLPixelFormatRGBA8Unorm}) {
      for (int try_reactive = 1; try_reactive >= 0; --try_reactive) {
        MTLFXTemporalScalerDescriptor* desc =
            [[MTLFXTemporalScalerDescriptor alloc] init];
        desc.inputWidth = in_w;
        desc.inputHeight = in_h;
        desc.outputWidth = clamped_w;
        desc.outputHeight = clamped_h;
        desc.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
        desc.depthTextureFormat = MTLPixelFormatR32Float;
        desc.motionTextureFormat = MTLPixelFormatRG16Float;
        desc.outputTextureFormat = out_fmt;
        desc.autoExposureEnabled = YES;
        bool use_reactive = false;
        if (try_reactive != 0) {
          if (@available(macOS 14.4, *)) {
            desc.reactiveMaskTextureEnabled = YES;
            desc.reactiveMaskTextureFormat = MTLPixelFormatR8Unorm;
            use_reactive = true;
          } else {
            continue;
          }
        }
        if (@available(macOS 26.0, *)) {
          id<MTL4Compiler> compiler = Metal4FxCompiler(command_buffer);
          if (compiler && [MTLFXTemporalScalerDescriptor
                              supportsMetal4FX:device]) {
            created = [desc newTemporalScalerWithDevice:device
                                               compiler:compiler];
            created_metal4 = created != nil;
          }
        }
        if (!created) {
          created = [desc newTemporalScalerWithDevice:device];
        }
        if (created) {
          chosen_fmt = out_fmt;
          chosen_reactive = use_reactive;
          break;
        }
      }
      if (created) break;
    }

    if (!created) {
      XELOGW("MetalFxTemporalScaler: failed to create {}x{} -> {}x{} scaler",
             in_w, in_h, clamped_w, clamped_h);
      std::copy(std::begin(sizes), std::end(sizes), std::begin(failed_sizes));
      return false;
    }

    MTLTextureDescriptor* out_desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:chosen_fmt
                                     width:clamped_w
                                    height:clamped_h
                                 mipmapped:NO];
    out_desc.usage = created.outputTextureUsage | MTLTextureUsageShaderRead;
    out_desc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> tex = [device newTextureWithDescriptor:out_desc];
    if (!tex) {
      XELOGW("MetalFxTemporalScaler: failed to allocate {}x{} output texture",
             clamped_w, clamped_h);
      return false;
    }
    tex.label = @"metalfx:temporal-output";

    scaler = created;
    metal4 = created_metal4;
    output_tex = tex;
    input_width = in_w;
    input_height = in_h;
    target_output_width = req_w;
    target_output_height = req_h;
    actual_output_width = clamped_w;
    actual_output_height = clamped_h;
    reactive_enabled = chosen_reactive;
    newly_created = true;
    XELOGI(
        "MetalFxTemporalScaler: initialized {}x{} -> {}x{} (reactive={}, "
        "fmt={}{})",
        in_w, in_h, clamped_w, clamped_h, chosen_reactive ? "on" : "off",
        chosen_fmt == MTLPixelFormatRGB10A2Unorm ? "RGB10A2" : "RGBA8",
        metal4 ? ", Metal 4" : "");
    return true;
  }
};

MetalFxTemporalScaler::MetalFxTemporalScaler(
    void* device, MetalMotionEstimator* shared_motion_estimator)
    : impl_(std::make_unique<Impl>(device, shared_motion_estimator)) {}

MetalFxTemporalScaler::~MetalFxTemporalScaler() = default;

bool MetalFxTemporalScaler::IsSupported(void* device) {
  if (!device) return false;
  return [MTLFXTemporalScalerDescriptor
      supportsDevice:(__bridge id<MTLDevice>)device];
}

void MetalFxTemporalScaler::ResetHistory() {
  impl_->has_valid_output = false;
  if (impl_->motion) {
    impl_->motion->ResetHistory();
  }
}

bool MetalFxTemporalScaler::EncodeStep(
    void* command_buffer, void* color_texture, uint32_t input_width,
    uint32_t input_height, uint32_t target_output_width,
    uint32_t target_output_height, void* guest_depth_texture,
    bool guest_depth_reversed, float jitter_x, float jitter_y, bool force_reset,
    void*& out_texture, uint32_t& out_width, uint32_t& out_height) {
  out_texture = nullptr;
  out_width = 0;
  out_height = 0;
  if (!command_buffer || !color_texture || !impl_->motion) {
    return false;
  }

  @autoreleasepool {
    bool newly_created = false;
    if (!impl_->EnsureScaler(input_width, input_height, target_output_width,
                             target_output_height,
                             (__bridge id<MTLCommandBuffer>)command_buffer,
                             newly_created)) {
      return false;
    }

    id<MTLFXTemporalScalerBase> ts = impl_->scaler;
    uint64_t reactive_usage = 0;
    if (impl_->reactive_enabled) {
      if (@available(macOS 27.0, *)) {
        reactive_usage = uint64_t(ts.reactiveMaskTextureUsage);
      } else if (@available(macOS 14.4, *)) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        reactive_usage = uint64_t(ts.reactiveTextureUsage);
#pragma clang diagnostic pop
      }
    }

    MetalMotionEstimator::Output motion_out;
    if (!impl_->motion->EncodeEstimate(
            command_buffer, color_texture, input_width, input_height,
            force_reset || newly_created, motion_out, guest_depth_texture,
            guest_depth_reversed, uint64_t(ts.motionTextureUsage),
            uint64_t(ts.depthTextureUsage), reactive_usage)) {
      return false;
    }

    id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
    ts.colorTexture = (__bridge id<MTLTexture>)motion_out.curr_color_texture;
    ts.depthTexture = (__bridge id<MTLTexture>)motion_out.depth_texture;
    ts.motionTexture = (__bridge id<MTLTexture>)motion_out.motion_texture;
    ts.outputTexture = impl_->output_tex;
    if (impl_->reactive_enabled) {
      if (@available(macOS 14.4, *)) {
        ts.reactiveMaskTexture =
            (__bridge id<MTLTexture>)motion_out.reactive_mask_texture;
      }
    }
    ts.inputContentWidth = input_width;
    ts.inputContentHeight = input_height;
    ts.depthReversed = YES;
    ts.motionVectorScaleX = 1.0f;
    ts.motionVectorScaleY = 1.0f;
    ts.jitterOffsetX = jitter_x;
    ts.jitterOffsetY = jitter_y;
    ts.reset = (newly_created || force_reset || motion_out.history_reset) ? YES
                                                                          : NO;

    if (@available(macOS 26.0, *)) {
      if (impl_->metal4) {
        EncodeMetal4Fx(
            cb, ts,
            {ts.colorTexture, ts.depthTexture, ts.motionTexture,
             ts.outputTexture,
             impl_->reactive_enabled ? ts.reactiveMaskTexture : nil});
      }
    }
    if (!impl_->metal4) {
      EncodeWithMetal3(cb, ^(id<MTLCommandBuffer> metal3) {
        [(id<MTLFXTemporalScaler>)ts encodeToCommandBuffer:metal3];
      });
    }

    impl_->has_valid_output = true;
    out_texture = (__bridge void*)impl_->output_tex;
    out_width = impl_->actual_output_width;
    out_height = impl_->actual_output_height;
    return true;
  }
}

bool MetalFxTemporalScaler::GetCachedOutput(
    uint32_t input_width, uint32_t input_height, uint32_t target_output_width,
    uint32_t target_output_height, void*& out_texture, uint32_t& out_width,
    uint32_t& out_height) const {
  if (!impl_->has_valid_output || !impl_->output_tex ||
      impl_->input_width != input_width ||
      impl_->input_height != input_height) {
    return false;
  }
  uint32_t clamped_w = 0, clamped_h = 0;
  impl_->ComputeClampedOutput(input_width, input_height, target_output_width,
                              target_output_height, clamped_w, clamped_h);
  if (impl_->actual_output_width != clamped_w ||
      impl_->actual_output_height != clamped_h) {
    return false;
  }
  out_texture = (__bridge void*)impl_->output_tex;
  out_width = impl_->actual_output_width;
  out_height = impl_->actual_output_height;
  return true;
}

}  // namespace metal
}  // namespace ui
}  // namespace xe
