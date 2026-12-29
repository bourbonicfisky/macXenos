/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <string>
#include <tuple>

#include "xenia/ui/metal/metal_presenter.h"

#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>

#include "xenia/base/cvar.h"
#include "xenia/base/logging.h"
#include "xenia/base/math.h"
#include "xenia/ui/metal/metal_fx_temporal_scaler.h"
#include "xenia/ui/metal/metal_motion_estimator.h"
#include "xenia/ui/surface_mac.h"

#include "xenia/ui/shaders/bytecode/metal/guest_output_bilinear_dither_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_bilinear_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_ffx_cas_resample_dither_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_ffx_cas_resample_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_ffx_cas_sharpen_dither_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_ffx_cas_sharpen_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_ffx_fsr_easu_half_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_ffx_fsr_easu_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_ffx_fsr_rcas_dither_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_ffx_fsr_rcas_half_dither_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_ffx_fsr_rcas_half_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_ffx_fsr_rcas_ps.h"
#include "xenia/ui/shaders/bytecode/metal/guest_output_triangle_strip_rect_vs.h"
#include "xenia/ui/metal/metal4_queue.h"

DEFINE_bool(
    metal_fsr_half_precision, true,
    "Run AMD FidelityFX Super Resolution (FSR) in half precision (16 bits) on "
    "the Metal renderer: 11-12% less GPU time at 4K and 5K output on an M4, "
    "with no visible difference. Takes effect on the next launch.",
    "Display");
DEFINE_bool(
    metal_lanczos_downscale, true,
    "Use an anti-ringing Lanczos-2 filter instead of plain bilinear when "
    "downscaling supersampled internal resolutions (such as 2x/3x into a "
    "1080p or 1440p window) on Metal.",
    "Display");
DEFINE_bool(
    metal_even_frame_pacing, false,
    "Experimental (ProMotion and other 90 Hz+ displays): keep every frame of a "
    "steady 30 or 60 fps game on screen equally long. Without it a frame that "
    "is ready slightly early or late can stay up for one display refresh less "
    "or more, which looks like stutter. Can add a few milliseconds of latency.",
    "Display");
DEFINE_bool(
    metal_log_frame_pacing, false,
    "Write to the log, every 300 frames, for how many display refreshes each "
    "frame was on screen.",
    "Display");

namespace xe {
namespace ui {
namespace metal {

namespace {

// Embedded 4x4 separable Lanczos-2 supersampling downscaler with local
// neighborhood anti-ringing clamp and optional 8bpc triangular dithering.
NSString* const kLanczosDownscaleMSL = @R"MSL(
#include <metal_stdlib>
using namespace metal;

struct LanczosConstants {
  int2 output_offset;
  float2 output_size_inv;
  float2 input_size;
  float2 inv_input_size;
  float2 filter_scale;
  uint dither;
  uint _pad;
};

static inline float lanczos2(float x) {
  float ax = fabs(x);
  if (ax < 1e-5f) return 1.0f;
  if (ax >= 2.0f) return 0.0f;
  float pix = 3.14159265f * ax;
  return (sin(pix) / pix) * (sin(0.5f * pix) / (0.5f * pix));
}

static inline float dither_tri_8bpc(uint2 p) {
  float n = fract(sin(dot(float2(p), float2(12.9898f, 78.233f))) * 43758.5453f);
  float tri = (n < 0.5f) ? (sqrt(2.0f * n) - 1.0f)
                         : (1.0f - sqrt(2.0f * (1.0f - n)));
  return tri / 255.0f;
}

fragment float4 xe_lanczos_downscale_ps(
    float4 position [[position]],
    constant LanczosConstants& c [[buffer(0)]],
    texture2d<float, access::sample> src [[texture(0)]]) {
  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::nearest);
  int2 out_px = int2(position.xy) - c.output_offset;
  float2 uv = (float2(out_px) + 0.5f) * c.output_size_inv;
  float2 src_pos = uv * c.input_size - 0.5f;
  float2 base = floor(src_pos);
  float2 f = src_pos - base;

  // Scale kernel support slightly when downscaling strongly (>2x) so we avoid
  // aliasing while staying within a 4x4 tap window.
  float2 step_px = max(float2(1.0f), c.filter_scale * 0.5f);
  float3 sum = float3(0.0f);
  float wsum = 0.0f;
  float3 min_c = float3(1.0f);
  float3 max_c = float3(0.0f);

  for (int dy = -1; dy <= 2; ++dy) {
    float wy = lanczos2((float(dy) - f.y) / step_px.y);
    for (int dx = -1; dx <= 2; ++dx) {
      float wx = lanczos2((float(dx) - f.x) / step_px.x);
      float w = wx * wy;
      float2 tap_uv = (base + float2(float(dx), float(dy)) + 0.5f) * c.inv_input_size;
      float3 col = src.sample(s, tap_uv).rgb;
      sum += col * w;
      wsum += w;
      if (dx >= 0 && dx <= 1 && dy >= 0 && dy <= 1) {
        min_c = min(min_c, col);
        max_c = max(max_c, col);
      }
    }
  }
  float3 rgb = (wsum > 1e-5f) ? (sum / wsum) : src.sample(s, uv).rgb;
  // Soft anti-ringing clamp toward the 2x2 neighborhood bounds so high-contrast
  // HUD text and specular highlights never halo.
  float3 clamped = clamp(rgb, min_c, max_c);
  rgb = mix(rgb, clamped, 0.75f);
  if (c.dither != 0) {
    rgb = saturate(rgb + dither_tri_8bpc(uint2(max(out_px, int2(0)))));
  }
  return float4(saturate(rgb), 1.0f);
}
)MSL";

struct LanczosConstants {
  int32_t output_offset[2];
  float output_size_inv[2];
  float input_size[2];
  float inv_input_size[2];
  float filter_scale[2];
  uint32_t dither;
  uint32_t pad;
};

// The CAMetalLayer drawable format.
constexpr MTLPixelFormat kDrawablePixelFormat = MTLPixelFormatBGRA8Unorm;
// Outputs of effects followed by another effect (FSR EASU passes, or CAS / FSR
// RCAS before the final bilinear stretch). 10bpc, like the Vulkan presenter's
// intermediate images.
constexpr MTLPixelFormat kIntermediatePixelFormat = MTLPixelFormatRGB10A2Unorm;
// The largest 2D texture dimension on all Apple-silicon Macs.
constexpr uint32_t kMaxRenderTargetSize = 16384;

id<MTLFunction> LoadEntryFunction(id<MTLDevice> device, const uint8_t* metallib,
                                  size_t size, const char* name) {
  dispatch_data_t data = dispatch_data_create(metallib, size, nullptr, ^{
  });
  NSError* error = nil;
  id<MTLLibrary> library = [device newLibraryWithData:data error:&error];
  if (!library) {
    XELOGE("MetalPresenter: failed to load the {} shader: {}", name,
           error ? [[error localizedDescription] UTF8String] : "unknown");
    return nil;
  }
  // The XeSL MSL entry point is always entry_xe.
  id<MTLFunction> function = [library newFunctionWithName:@"entry_xe"];
  if (!function) {
    XELOGE("MetalPresenter: no entry_xe in the {} shader", name);
  }
  return function;
}

}  // namespace

MetalPresenter::MetalPresenter(HostGpuLossCallback host_gpu_loss_callback,
                               void* device, void* command_queue)
    : Presenter(host_gpu_loss_callback),
      device_(device),
      command_queue_(command_queue) {}

MetalPresenter::~MetalPresenter() {
  // device_/command_queue_ are owned by the provider; metal_layer_ by the
  // window. Release the objects we retained: mailbox and intermediate textures,
  // shaders, pipelines and the sampler.
  auto release = [](void* object) {
    if (object) {
      CFRelease(object);
    }
  };
  for (void* texture : guest_output_textures_) {
    release(texture);
  }
  for (void* texture : guest_output_depth_textures_) {
    release(texture);
  }
  for (void* texture : guest_output_intermediate_textures_) {
    release(texture);
  }
  for (const std::array<void*, 2>& effect_pipelines :
       guest_output_paint_pipelines_) {
    for (void* pipeline : effect_pipelines) {
      release(pipeline);
    }
  }
  for (void* ps : guest_output_paint_ps_) {
    release(ps);
  }
  release(guest_output_paint_vs_);
  release(guest_output_paint_sampler_);
  release(metalfx_scaler_);
  release(metalfx_output_texture_);
  release(lanczos_downscale_pipelines_[0]);
  release(lanczos_downscale_pipelines_[1]);
  temporal_scaler_.reset();
  motion_estimator_.reset();
}

void* MetalGuestOutputRefreshContext::AcquireDepthTexture(uint32_t width,
                                                          uint32_t height) {
  if (!presenter_ || !want_scene_depth_) {
    return nullptr;
  }
  return presenter_->EnsureGuestOutputDepthTexture(mailbox_index_, width,
                                                   height);
}

std::unique_ptr<MetalPresenter> MetalPresenter::Create(
    HostGpuLossCallback host_gpu_loss_callback, void* device,
    void* command_queue) {
  if (!device || !command_queue) {
    return nullptr;
  }
  std::unique_ptr<MetalPresenter> presenter(
      new MetalPresenter(host_gpu_loss_callback, device, command_queue));
  if (!presenter->InitializeCommonSurfaceIndependent()) {
    return nullptr;
  }
  return presenter;
}

Surface::TypeFlags MetalPresenter::GetSupportedSurfaceTypes() const {
  return Surface::kTypeFlag_MetalLayer;
}

bool MetalPresenter::SupportsGuestOutputPaintEffect(
    GuestOutputPaintConfig::Effect effect) const {
  if (effect == GuestOutputPaintConfig::Effect::kMetalFxSpatial) {
    // The device doesn't change, so ask once.
    static const bool metalfx_spatial_supported = [MTLFXSpatialScalerDescriptor
        supportsDevice:(__bridge id<MTLDevice>)device_];
    return metalfx_spatial_supported;
  }
  if (effect == GuestOutputPaintConfig::Effect::kMetalFxTemporal) {
    static const bool metalfx_temporal_supported =
        MetalFxTemporalScaler::IsSupported(device_);
    return metalfx_temporal_supported;
  }
  return true;
}

bool MetalPresenter::SupportsMetal4() const {
  return Metal4Supported((__bridge id<MTLDevice>)device_);
}

std::string_view MetalPresenter::renderer_short_name() const {
  return IsMetal4Queue((__bridge id<MTLCommandQueue>)command_queue_) ? "M4"
                                                                    : "M3";
}

namespace {
double DetectDisplayMaxHzForLayer(CAMetalLayer* layer) {
  double detected_hz = 60.0;
  @autoreleasepool {
    id screen = nil;
    if (layer) {
      id delegate = layer.delegate;
      SEL window_sel = NSSelectorFromString(@"window");
      SEL screen_sel = NSSelectorFromString(@"screen");
      if (delegate && [delegate respondsToSelector:window_sel]) {
        id window = ((id(*)(id, SEL))objc_msgSend)(delegate, window_sel);
        if (window && [window respondsToSelector:screen_sel]) {
          screen = ((id(*)(id, SEL))objc_msgSend)(window, screen_sel);
        }
      }
    }
    if (!screen) {
      if (Class ns_screen = NSClassFromString(@"NSScreen")) {
        SEL main_sel = NSSelectorFromString(@"mainScreen");
        if ([ns_screen respondsToSelector:main_sel]) {
          screen = ((id(*)(id, SEL))objc_msgSend)(ns_screen, main_sel);
        }
      }
    }
    if (screen) {
      SEL max_fps_sel = NSSelectorFromString(@"maximumFramesPerSecond");
      if ([screen respondsToSelector:max_fps_sel]) {
        NSInteger fps =
            ((NSInteger(*)(id, SEL))objc_msgSend)(screen, max_fps_sel);
        if (fps >= 48 && fps <= 480) {
          detected_hz = double(fps);
        }
      }
      SEL desc_sel = NSSelectorFromString(@"deviceDescription");
      if ([screen respondsToSelector:desc_sel]) {
        NSDictionary* desc =
            ((NSDictionary * (*)(id, SEL)) objc_msgSend)(screen, desc_sel);
        NSNumber* num = desc[@"NSScreenNumber"];
        if (num) {
          CGDirectDisplayID display_id =
              static_cast<CGDirectDisplayID>(num.unsignedIntValue);
          CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display_id);
          if (mode) {
            double cg_hz = CGDisplayModeGetRefreshRate(mode);
            CGDisplayModeRelease(mode);
            if (cg_hz >= 48.0 && cg_hz <= 480.0 && cg_hz > detected_hz) {
              detected_hz = cg_hz;
            }
          }
        }
      }
    } else {
      CGDisplayModeRef mode = CGDisplayCopyDisplayMode(CGMainDisplayID());
      if (mode) {
        double cg_hz = CGDisplayModeGetRefreshRate(mode);
        CGDisplayModeRelease(mode);
        if (cg_hz >= 48.0 && cg_hz <= 480.0) {
          detected_hz = cg_hz;
        }
      }
    }
  }
  return detected_hz;
}
}  // namespace

MetalMotionEstimator* MetalPresenter::EnsureMotionEstimator() {
  if (!motion_estimator_ && device_) {
    motion_estimator_ = std::make_unique<MetalMotionEstimator>(device_);
  }
  return motion_estimator_.get();
}

void MetalPresenter::OnGuestOutputPaintConfigUpdatedFromUIThread(
    const GuestOutputPaintConfig& new_config) {
  const bool temporal =
      new_config.GetEffect() ==
          GuestOutputPaintConfig::Effect::kMetalFxTemporal &&
      SupportsGuestOutputPaintEffect(
          GuestOutputPaintConfig::Effect::kMetalFxTemporal);
  want_scene_depth_.store(temporal, std::memory_order_relaxed);
}

bool MetalPresenter::CaptureGuestOutput(RawImage& image_out) {
  // Read back the most recently refreshed guest output mailbox texture (used by
  // the headless trace dump to dump the rendered frame). Consume the mailbox to
  // pin the ready image, blit it (Private RGBA8) into a shared staging buffer,
  // then copy into the RawImage as R8 G8 B8 X8 (bytes already RGBA).
  void* tex_ptr = nullptr;
  uint32_t width = 0, height = 0;
  {
    uint32_t mailbox_index = UINT32_MAX;
    std::unique_lock<std::mutex> consumer_lock(
        ConsumeGuestOutput(mailbox_index, nullptr, nullptr));
    if (mailbox_index != UINT32_MAX &&
        mailbox_index < guest_output_textures_.size()) {
      tex_ptr = guest_output_textures_[mailbox_index];
      width = guest_output_texture_widths_[mailbox_index];
      height = guest_output_texture_heights_[mailbox_index];
    }
  }
  if (!tex_ptr || !width || !height) {
    return false;
  }
  id<MTLTexture> texture = (__bridge id<MTLTexture>)tex_ptr;
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)command_queue_;
  size_t row_bytes = size_t(width) * 4;
  id<MTLBuffer> staging =
      [device newBufferWithLength:row_bytes * height
                          options:MTLResourceStorageModeShared];
  if (!staging) {
    return false;
  }
  id<MTLCommandBuffer> cb = [queue commandBuffer];
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  [blit copyFromTexture:texture
             sourceSlice:0
             sourceLevel:0
            sourceOrigin:MTLOriginMake(0, 0, 0)
              sourceSize:MTLSizeMake(width, height, 1)
                toBuffer:staging
       destinationOffset:0
  destinationBytesPerRow:row_bytes
destinationBytesPerImage:row_bytes * height];
  [blit endEncoding];
  [cb commit];
  [cb waitUntilCompleted];
  image_out.width = width;
  image_out.height = height;
  image_out.stride = row_bytes;
  image_out.data.resize(row_bytes * height);
  const uint8_t* src = static_cast<const uint8_t*>(staging.contents);
  for (size_t i = 0; i < size_t(width) * height; ++i) {
    image_out.data[i * 4 + 0] = src[i * 4 + 0];  // R
    image_out.data[i * 4 + 1] = src[i * 4 + 1];  // G
    image_out.data[i * 4 + 2] = src[i * 4 + 2];  // B
    image_out.data[i * 4 + 3] = 255;
  }
  return true;
}

Presenter::SurfacePaintConnectResult
MetalPresenter::ConnectOrReconnectPaintingToSurfaceFromUIThread(
    Surface& new_surface, uint32_t new_surface_width,
    uint32_t new_surface_height, bool was_paintable,
    bool& is_vsync_implicit_out) {
  if (new_surface.GetType() != Surface::kTypeIndex_MetalLayer) {
    return SurfacePaintConnectResult::kFailureSurfaceUnusable;
  }
  auto& metal_surface = static_cast<MetalLayerSurface&>(new_surface);
  CAMetalLayer* layer = (__bridge CAMetalLayer*)metal_surface.metal_layer();
  if (!layer) {
    return SurfacePaintConnectResult::kFailureSurfaceUnusable;
  }

  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  layer.device = device;
  layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
  // We only render into the drawable and present it (no readback/sampling).
  layer.framebufferOnly = YES;
  layer.drawableSize =
      CGSizeMake(CGFloat(new_surface_width), CGFloat(new_surface_height));

  const double detected_hz = DetectDisplayMaxHzForLayer(layer);

  {
    std::lock_guard<std::mutex> lock(surface_mutex_);
    metal_layer_ = metal_surface.metal_layer();
    display_max_hz_ = detected_hz;
  }

  // CAMetalLayer paces presentation to the display refresh; treat vsync as
  // implicitly on so the base class doesn't also try to block for it.
  is_vsync_implicit_out = true;
  return SurfacePaintConnectResult::kSuccess;
}

void MetalPresenter::DisconnectPaintingFromSurfaceFromUIThreadImpl() {
  std::lock_guard<std::mutex> plock(present_mutex_);
  std::lock_guard<std::mutex> lock(surface_mutex_);
  metal_layer_ = nullptr;
}

void MetalPresenter::OnMonitorUpdatedFromUIThread() {
  void* layer_ptr = nullptr;
  {
    std::lock_guard<std::mutex> lock(surface_mutex_);
    layer_ptr = metal_layer_;
  }
  if (!layer_ptr) {
    return;
  }
  const double detected_hz =
      DetectDisplayMaxHzForLayer((__bridge CAMetalLayer*)layer_ptr);
  std::lock_guard<std::mutex> lock(surface_mutex_);
  if (display_max_hz_ != detected_hz) {
    XELOGI("MetalPresenter: display refresh rate updated {:.0f} -> {:.0f} Hz",
           display_max_hz_, detected_hz);
  }
  display_max_hz_ = detected_hz;
}

void* MetalPresenter::EnsureGuestOutputTexture(uint32_t index, uint32_t width,
                                               uint32_t height) {
  if (index >= guest_output_textures_.size()) {
    return nullptr;
  }
  if (guest_output_textures_[index] &&
      guest_output_texture_widths_[index] == width &&
      guest_output_texture_heights_[index] == height) {
    return guest_output_textures_[index];
  }
  // Release the previous texture for this slot, if any.
  if (guest_output_textures_[index]) {
    id<MTLTexture> old =
        (__bridge_transfer id<MTLTexture>)guest_output_textures_[index];
    (void)old;
    guest_output_textures_[index] = nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  MTLTextureDescriptor* desc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                   width:width
                                  height:height
                               mipmapped:NO];
  // RGBA8 matches the backend's canonical color render-target storage (bytes
  // == guest EDRAM bytes) so IssueSwap can blit it in directly; the present
  // pass SAMPLES it into the BGRA8 drawable, so the format difference there is
  // fine. Written by the producer's refresher and sampled by the present blit.
  desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  desc.storageMode = MTLStorageModePrivate;
  id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
  if (!texture) {
    XELOGE("MetalPresenter: failed to create {}x{} guest output texture", width,
           height);
    return nullptr;
  }
  guest_output_textures_[index] = (__bridge_retained void*)texture;
  guest_output_texture_widths_[index] = width;
  guest_output_texture_heights_[index] = height;
  return guest_output_textures_[index];
}

void* MetalPresenter::EnsureGuestOutputDepthTexture(uint32_t index,
                                                    uint32_t width,
                                                    uint32_t height) {
  if (index >= guest_output_depth_textures_.size() || width < 64 ||
      height < 64 || width > kMaxRenderTargetSize ||
      height > kMaxRenderTargetSize) {
    return nullptr;
  }
  if (guest_output_depth_textures_[index] &&
      guest_output_depth_widths_[index] == width &&
      guest_output_depth_heights_[index] == height) {
    return guest_output_depth_textures_[index];
  }
  if (guest_output_depth_textures_[index]) {
    id<MTLTexture> old =
        (__bridge_transfer id<MTLTexture>)guest_output_depth_textures_[index];
    (void)old;
    guest_output_depth_textures_[index] = nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  MTLTextureDescriptor* desc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                   width:width
                                  height:height
                               mipmapped:NO];
  desc.usage = MTLTextureUsageShaderRead;
  desc.storageMode = MTLStorageModePrivate;
  id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
  if (!texture) {
    XELOGW("MetalPresenter: failed to create {}x{} guest depth texture", width,
           height);
    return nullptr;
  }
  texture.label = @"presenter:guest-depth";
  guest_output_depth_textures_[index] = (__bridge_retained void*)texture;
  guest_output_depth_widths_[index] = width;
  guest_output_depth_heights_[index] = height;
  return guest_output_depth_textures_[index];
}

const char* MetalPresenter::GetGuestOutputPaintEffectName(
    GuestOutputPaintEffect effect) {
  using Effect = GuestOutputPaintEffect;
  switch (effect) {
    case Effect::kBilinear:
      return "bilinear";
    case Effect::kBilinearDither:
      return "bilinear+dither";
    case Effect::kCasSharpen:
      return "CAS sharpen";
    case Effect::kCasSharpenDither:
      return "CAS sharpen+dither";
    case Effect::kCasResample:
      return "CAS resample";
    case Effect::kCasResampleDither:
      return "CAS resample+dither";
    case Effect::kFsrEasu:
      return "FSR EASU";
    case Effect::kFsrRcas:
      return "FSR RCAS";
    case Effect::kFsrRcasDither:
      return "FSR RCAS+dither";
    default:
      return "unknown";
  }
}

bool MetalPresenter::EnsureGuestOutputPaintResources() {
  if (guest_output_paint_resources_loaded_) {
    return true;
  }
  if (guest_output_paint_resources_failed_) {
    return false;
  }
  // Fail once, loudly, rather than retrying every frame.
  guest_output_paint_resources_failed_ = true;
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;

  id<MTLFunction> vs = LoadEntryFunction(
      device, guest_output_triangle_strip_rect_vs_metallib,
      sizeof(guest_output_triangle_strip_rect_vs_metallib),
      "guest_output_triangle_strip_rect_vs");
  if (!vs) {
    return false;
  }
  struct PixelShader {
    const uint8_t* metallib;
    size_t size;
  };
  static const PixelShader kPixelShaders[] = {
      {guest_output_bilinear_ps_metallib,
       sizeof(guest_output_bilinear_ps_metallib)},
      {guest_output_bilinear_dither_ps_metallib,
       sizeof(guest_output_bilinear_dither_ps_metallib)},
      {guest_output_ffx_cas_sharpen_ps_metallib,
       sizeof(guest_output_ffx_cas_sharpen_ps_metallib)},
      {guest_output_ffx_cas_sharpen_dither_ps_metallib,
       sizeof(guest_output_ffx_cas_sharpen_dither_ps_metallib)},
      {guest_output_ffx_cas_resample_ps_metallib,
       sizeof(guest_output_ffx_cas_resample_ps_metallib)},
      {guest_output_ffx_cas_resample_dither_ps_metallib,
       sizeof(guest_output_ffx_cas_resample_dither_ps_metallib)},
      {guest_output_ffx_fsr_easu_ps_metallib,
       sizeof(guest_output_ffx_fsr_easu_ps_metallib)},
      {guest_output_ffx_fsr_rcas_ps_metallib,
       sizeof(guest_output_ffx_fsr_rcas_ps_metallib)},
      {guest_output_ffx_fsr_rcas_dither_ps_metallib,
       sizeof(guest_output_ffx_fsr_rcas_dither_ps_metallib)},
  };
  static_assert(xe::countof(kPixelShaders) ==
                    size_t(GuestOutputPaintEffect::kCount),
                "A pixel shader is needed for every guest output effect, in "
                "GuestOutputPaintEffect order");
  // The FSR passes in half precision, replacing their 32-bit versions.
  static const std::pair<GuestOutputPaintEffect, PixelShader>
      kHalfPixelShaders[] = {
          {GuestOutputPaintEffect::kFsrEasu,
           {guest_output_ffx_fsr_easu_half_ps_metallib,
            sizeof(guest_output_ffx_fsr_easu_half_ps_metallib)}},
          {GuestOutputPaintEffect::kFsrRcas,
           {guest_output_ffx_fsr_rcas_half_ps_metallib,
            sizeof(guest_output_ffx_fsr_rcas_half_ps_metallib)}},
          {GuestOutputPaintEffect::kFsrRcasDither,
           {guest_output_ffx_fsr_rcas_half_dither_ps_metallib,
            sizeof(guest_output_ffx_fsr_rcas_half_dither_ps_metallib)}},
      };
  std::array<PixelShader, size_t(GuestOutputPaintEffect::kCount)>
      pixel_shaders;
  std::copy(std::begin(kPixelShaders), std::end(kPixelShaders),
            pixel_shaders.begin());
  if (cvars::metal_fsr_half_precision) {
    for (const auto& half_pixel_shader : kHalfPixelShaders) {
      pixel_shaders[size_t(half_pixel_shader.first)] = half_pixel_shader.second;
    }
  }
  std::array<id<MTLFunction>, size_t(GuestOutputPaintEffect::kCount)> ps;
  for (size_t i = 0; i < ps.size(); ++i) {
    ps[i] = LoadEntryFunction(
        device, pixel_shaders[i].metallib, pixel_shaders[i].size,
        GetGuestOutputPaintEffectName(GuestOutputPaintEffect(i)));
    if (!ps[i]) {
      return false;
    }
  }

  MTLSamplerDescriptor* sampler_desc = [[MTLSamplerDescriptor alloc] init];
  sampler_desc.supportArgumentBuffers = YES;  // Metal 4 binds by ID.
  sampler_desc.minFilter = MTLSamplerMinMagFilterLinear;
  sampler_desc.magFilter = MTLSamplerMinMagFilterLinear;
  sampler_desc.sAddressMode = MTLSamplerAddressModeClampToEdge;
  sampler_desc.tAddressMode = MTLSamplerAddressModeClampToEdge;
  id<MTLSamplerState> sampler =
      [device newSamplerStateWithDescriptor:sampler_desc];
  if (!sampler) {
    XELOGE("MetalPresenter: failed to create the guest output sampler");
    return false;
  }

  guest_output_paint_vs_ = (__bridge_retained void*)vs;
  for (size_t i = 0; i < ps.size(); ++i) {
    guest_output_paint_ps_[i] = (__bridge_retained void*)ps[i];
  }
  guest_output_paint_sampler_ = (__bridge_retained void*)sampler;
  guest_output_paint_resources_failed_ = false;
  guest_output_paint_resources_loaded_ = true;
  return true;
}

void* MetalPresenter::GetGuestOutputPaintPipeline(
    GuestOutputPaintEffect effect, bool to_drawable) {
  void*& pipeline_ref =
      guest_output_paint_pipelines_[size_t(effect)][to_drawable ? 1 : 0];
  if (pipeline_ref) {
    return pipeline_ref;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  MTLRenderPipelineDescriptor* desc =
      [[MTLRenderPipelineDescriptor alloc] init];
  desc.vertexFunction = (__bridge id<MTLFunction>)guest_output_paint_vs_;
  desc.fragmentFunction =
      (__bridge id<MTLFunction>)guest_output_paint_ps_[size_t(effect)];
  desc.colorAttachments[0].pixelFormat =
      to_drawable ? kDrawablePixelFormat : kIntermediatePixelFormat;
  NSError* error = nil;
  id<MTLRenderPipelineState> pipeline =
      [device newRenderPipelineStateWithDescriptor:desc error:&error];
  if (!pipeline) {
    XELOGE("MetalPresenter: failed to create the {} pipeline: {}",
           GetGuestOutputPaintEffectName(effect),
           error ? [[error localizedDescription] UTF8String] : "unknown");
    return nullptr;
  }
  pipeline_ref = (__bridge_retained void*)pipeline;
  return pipeline_ref;
}

void* MetalPresenter::EnsureGuestOutputIntermediateTexture(size_t index,
                                                           uint32_t width,
                                                           uint32_t height) {
  void*& texture_ref = guest_output_intermediate_textures_[index];
  std::pair<uint32_t, uint32_t>& size_ref =
      guest_output_intermediate_texture_sizes_[index];
  if (texture_ref && size_ref.first == width && size_ref.second == height) {
    return texture_ref;
  }
  // A texture still in use by a submitted command buffer stays alive until it
  // completes, as command buffers retain their resources.
  if (texture_ref) {
    CFRelease(texture_ref);
    texture_ref = nullptr;
  }
  size_ref = std::make_pair(uint32_t(0), uint32_t(0));
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  MTLTextureDescriptor* desc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:kIntermediatePixelFormat
                                   width:width
                                  height:height
                               mipmapped:NO];
  desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
  desc.storageMode = MTLStorageModePrivate;
  id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
  if (!texture) {
    XELOGE("MetalPresenter: failed to create a {}x{} guest output "
           "intermediate texture",
           width, height);
    return nullptr;
  }
  texture_ref = (__bridge_retained void*)texture;
  size_ref = std::make_pair(width, height);
  return texture_ref;
}

void* MetalPresenter::EnsureMetalFxScaler(uint32_t input_width,
                                          uint32_t input_height,
                                          uint32_t output_width,
                                          uint32_t output_height,
                                          void* command_buffer,
                                          void*& output_texture_out) {
  if (metalfx_scaler_ && metalfx_input_width_ == input_width &&
      metalfx_input_height_ == input_height &&
      metalfx_output_width_ == output_width &&
      metalfx_output_height_ == output_height) {
    output_texture_out = metalfx_output_texture_;
    return metalfx_scaler_;
  }
  const uint32_t sizes[4] = {input_width, input_height, output_width,
                             output_height};
  if (std::equal(std::begin(sizes), std::end(sizes),
                 std::begin(metalfx_failed_sizes_))) {
    return nullptr;
  }
  if (metalfx_scaler_) {
    CFRelease(metalfx_scaler_);
    metalfx_scaler_ = nullptr;
  }
  if (metalfx_output_texture_) {
    CFRelease(metalfx_output_texture_);
    metalfx_output_texture_ = nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  // 10bpc output like the other effects' intermediates, 8bpc if MetalFX can't.
  id<MTLFXSpatialScalerBase> scaler = nil;
  metalfx_metal4_ = false;
  for (MTLPixelFormat output_format :
       {kIntermediatePixelFormat, MTLPixelFormatRGBA8Unorm}) {
    MTLFXSpatialScalerDescriptor* desc =
        [[MTLFXSpatialScalerDescriptor alloc] init];
    desc.inputWidth = input_width;
    desc.inputHeight = input_height;
    desc.outputWidth = output_width;
    desc.outputHeight = output_height;
    // The guest output mailbox texture.
    desc.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
    desc.outputTextureFormat = output_format;
    // The guest output is gamma-encoded.
    desc.colorProcessingMode =
        MTLFXSpatialScalerColorProcessingModePerceptual;
    if (@available(macOS 26.0, *)) {
      id<MTL4Compiler> compiler =
          Metal4FxCompiler((__bridge id<MTLCommandBuffer>)command_buffer);
      if (compiler && [MTLFXSpatialScalerDescriptor supportsMetal4FX:device]) {
        scaler = [desc newSpatialScalerWithDevice:device compiler:compiler];
        metalfx_metal4_ = scaler != nil;
      }
    }
    if (!scaler) {
      scaler = [desc newSpatialScalerWithDevice:device];
    }
    if (scaler) {
      MTLTextureDescriptor* texture_desc = [MTLTextureDescriptor
          texture2DDescriptorWithPixelFormat:output_format
                                       width:output_width
                                      height:output_height
                                   mipmapped:NO];
      texture_desc.usage = scaler.outputTextureUsage | MTLTextureUsageShaderRead;
      texture_desc.storageMode = MTLStorageModePrivate;
      id<MTLTexture> output_texture =
          [device newTextureWithDescriptor:texture_desc];
      if (!output_texture) {
        scaler = nil;
        break;
      }
      metalfx_output_texture_ = (__bridge_retained void*)output_texture;
      break;
    }
  }
  if (!scaler) {
    XELOGW("MetalPresenter: MetalFX can't scale {}x{} to {}x{}; painting "
           "bilinear instead",
           input_width, input_height, output_width, output_height);
    std::copy(std::begin(sizes), std::end(sizes),
              std::begin(metalfx_failed_sizes_));
    return nullptr;
  }
  XELOGI("MetalPresenter: MetalFX spatial scaling {}x{} to {}x{}{}",
         input_width, input_height, output_width, output_height,
         metalfx_metal4_ ? ", Metal 4" : "");
  metalfx_scaler_ = (__bridge_retained void*)scaler;
  metalfx_input_width_ = input_width;
  metalfx_input_height_ = input_height;
  metalfx_output_width_ = output_width;
  metalfx_output_height_ = output_height;
  output_texture_out = metalfx_output_texture_;
  return metalfx_scaler_;
}

namespace {

struct PaintRectangle {
  int32_t x, y;
  uint32_t width, height;
};

// Binds an effect's output rectangle in normalized device coordinates. Unlike
// Vulkan's, Metal's Y axis points up, so it grows downwards from its top edge.
PaintRectangle SetPaintRectangle(id<MTLRenderCommandEncoder> encoder,
                                 const auto& flow, size_t effect_index,
                                 uint32_t target_width,
                                 uint32_t target_height) {
  PaintRectangle output;
  flow.GetEffectOutputOffset(effect_index, output.x, output.y);
  std::tie(output.width, output.height) =
      flow.effect_output_sizes[effect_index];
  const float x_to_ndc = 2.0f / float(target_width);
  const float y_to_ndc = 2.0f / float(target_height);
  const float rect[4] = {
      -1.0f + float(output.x) * x_to_ndc,
      1.0f - float(output.y) * y_to_ndc,
      float(output.width) * x_to_ndc,
      -float(output.height) * y_to_ndc,
  };
  [encoder setVertexBytes:rect length:sizeof(rect) atIndex:0];
  return output;
}

// With per-encoder execution status, so a present-path GPU fault is attributed
// (Apple GPUs; see MetalEncoderExecutionStatusEnabled for the AMD cost).
id<MTLCommandBuffer> NewPresentCommandBuffer(id<MTLCommandQueue> queue) {
  static const bool s_encoder_status = [queue] {
    if (const char* v = std::getenv("XE_METAL_ENCODER_STATUS")) {
      return v[0] == '1';
    }
    return bool([queue.device supportsFamily:MTLGPUFamilyApple7]);
  }();
  MTLCommandBufferDescriptor* desc = [[MTLCommandBufferDescriptor alloc] init];
  if (s_encoder_status) {
    desc.errorOptions = MTLCommandBufferErrorOptionEncoderExecutionStatus;
  }
  return [queue commandBufferWithDescriptor:desc];
}

}  // namespace

bool MetalPresenter::EncodeMetalFxRcasPass(void* render_encoder,
                                           const GuestOutputPaintFlow& flow,
                                           size_t effect_index, float sharpness,
                                           bool dither, void* source_texture,
                                           uint32_t target_width,
                                           uint32_t target_height) {
  GuestOutputPaintEffect rcas_effect =
      dither ? GuestOutputPaintEffect::kFsrRcasDither
             : GuestOutputPaintEffect::kFsrRcas;
  void* pipeline = GetGuestOutputPaintPipeline(rcas_effect, true);
  if (!pipeline) {
    return false;
  }
  id<MTLRenderCommandEncoder> encoder =
      (__bridge id<MTLRenderCommandEncoder>)render_encoder;
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      pipeline];

  const PaintRectangle output = SetPaintRectangle(encoder, flow, effect_index,
                                                  target_width, target_height);

  // Map sharpness in (0, 1] to RCAS sharpness reduction stops in [2.0, 0.0].
  union {
    FsrRcasConstants fsr_rcas;
    uint8_t padded[32];
  } constants = {};
  constants.fsr_rcas.output_offset[0] = output.x;
  constants.fsr_rcas.output_offset[1] = output.y;
  const float clamped = std::clamp(sharpness, 0.0f, 1.0f);
  const float stops = 2.0f * (1.0f - clamped);
  constants.fsr_rcas.sharpness_post_setup =
      FsrRcasConstants::CalculatePostSetupSharpness(stops);
  [encoder setFragmentBytes:&constants length:sizeof(constants) atIndex:0];
  [encoder setFragmentTexture:(__bridge id<MTLTexture>)source_texture
                      atIndex:0];
  [encoder setFragmentSamplerState:(__bridge id<MTLSamplerState>)
                                       guest_output_paint_sampler_
                           atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip
              vertexStart:0
              vertexCount:4];
  return true;
}

void* MetalPresenter::GetLanczosDownscalePipeline(bool dither) {
  const size_t idx = dither ? 1 : 0;
  if (lanczos_downscale_pipelines_[idx]) {
    return lanczos_downscale_pipelines_[idx];
  }
  if (lanczos_downscale_failed_ || !guest_output_paint_vs_) {
    return nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  NSError* err = nil;
  MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
  id<MTLLibrary> lib = [device newLibraryWithSource:kLanczosDownscaleMSL
                                            options:opts
                                              error:&err];
  if (!lib) {
    XELOGW("MetalPresenter: failed to compile Lanczos downscale MSL: {}",
           err ? [[err localizedDescription] UTF8String] : "unknown");
    lanczos_downscale_failed_ = true;
    return nullptr;
  }
  id<MTLFunction> ps = [lib newFunctionWithName:@"xe_lanczos_downscale_ps"];
  if (!ps) {
    lanczos_downscale_failed_ = true;
    return nullptr;
  }
  MTLRenderPipelineDescriptor* desc =
      [[MTLRenderPipelineDescriptor alloc] init];
  desc.vertexFunction = (__bridge id<MTLFunction>)guest_output_paint_vs_;
  desc.fragmentFunction = ps;
  desc.colorAttachments[0].pixelFormat = kDrawablePixelFormat;
  id<MTLRenderPipelineState> pso =
      [device newRenderPipelineStateWithDescriptor:desc error:&err];
  if (!pso) {
    XELOGW("MetalPresenter: failed to create Lanczos downscale pipeline: {}",
           err ? [[err localizedDescription] UTF8String] : "unknown");
    lanczos_downscale_failed_ = true;
    return nullptr;
  }
  lanczos_downscale_pipelines_[idx] = (__bridge_retained void*)pso;
  return lanczos_downscale_pipelines_[idx];
}

bool MetalPresenter::EncodeLanczosDownscalePass(
    void* render_encoder, const GuestOutputPaintFlow& flow, size_t effect_index,
    bool dither, void* source_texture, uint32_t source_width,
    uint32_t source_height, uint32_t target_width, uint32_t target_height) {
  void* pipeline = GetLanczosDownscalePipeline(dither);
  if (!pipeline || !source_width || !source_height) {
    return false;
  }
  id<MTLRenderCommandEncoder> encoder =
      (__bridge id<MTLRenderCommandEncoder>)render_encoder;
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      pipeline];

  const PaintRectangle output = SetPaintRectangle(encoder, flow, effect_index,
                                                  target_width, target_height);

  LanczosConstants lc = {};
  lc.output_offset[0] = output.x;
  lc.output_offset[1] = output.y;
  lc.output_size_inv[0] = 1.0f / float(output.width);
  lc.output_size_inv[1] = 1.0f / float(output.height);
  lc.input_size[0] = float(source_width);
  lc.input_size[1] = float(source_height);
  lc.inv_input_size[0] = 1.0f / float(source_width);
  lc.inv_input_size[1] = 1.0f / float(source_height);
  lc.filter_scale[0] = float(source_width) / float(output.width);
  lc.filter_scale[1] = float(source_height) / float(output.height);
  lc.dither = dither ? 1u : 0u;
  [encoder setFragmentBytes:&lc length:sizeof(lc) atIndex:0];
  [encoder setFragmentTexture:(__bridge id<MTLTexture>)source_texture
                      atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip
              vertexStart:0
              vertexCount:4];
  return true;
}

bool MetalPresenter::EncodeGuestOutputPaintEffect(
    void* render_encoder, const GuestOutputPaintFlow& flow,
    size_t effect_index, const GuestOutputPaintConfig& config,
    void* source_texture, bool to_drawable, uint32_t target_width,
    uint32_t target_height) {
  GuestOutputPaintEffect effect = flow.effects[effect_index];
  void* pipeline = GetGuestOutputPaintPipeline(effect, to_drawable);
  if (!pipeline) {
    return false;
  }
  id<MTLRenderCommandEncoder> encoder =
      (__bridge id<MTLRenderCommandEncoder>)render_encoder;
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      pipeline];

  SetPaintRectangle(encoder, flow, effect_index, target_width, target_height);

  // MSL lays the effect constants out from offset 0 of their own buffer, and
  // may pad the structure past the C++ size, so pass a zero-padded block.
  union {
    BilinearConstants bilinear;
    CasSharpenConstants cas_sharpen;
    CasResampleConstants cas_resample;
    FsrEasuConstants fsr_easu;
    FsrRcasConstants fsr_rcas;
    uint8_t padded[32];
  } constants = {};
  switch (effect) {
    case GuestOutputPaintEffect::kBilinear:
    case GuestOutputPaintEffect::kBilinearDither:
      constants.bilinear.Initialize(flow, effect_index);
      break;
    case GuestOutputPaintEffect::kCasSharpen:
    case GuestOutputPaintEffect::kCasSharpenDither:
      constants.cas_sharpen.Initialize(flow, effect_index, config);
      break;
    case GuestOutputPaintEffect::kCasResample:
    case GuestOutputPaintEffect::kCasResampleDither:
      constants.cas_resample.Initialize(flow, effect_index, config);
      break;
    case GuestOutputPaintEffect::kFsrEasu:
      constants.fsr_easu.Initialize(flow, effect_index);
      break;
    case GuestOutputPaintEffect::kFsrRcas:
    case GuestOutputPaintEffect::kFsrRcasDither:
      constants.fsr_rcas.Initialize(flow, effect_index, config);
      break;
    default:
      break;
  }
  [encoder setFragmentBytes:&constants length:sizeof(constants) atIndex:0];
  [encoder setFragmentTexture:(__bridge id<MTLTexture>)source_texture
                      atIndex:0];
  [encoder setFragmentSamplerState:(__bridge id<MTLSamplerState>)
                                       guest_output_paint_sampler_
                           atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip
              vertexStart:0
              vertexCount:4];
  return true;
}

bool MetalPresenter::RefreshGuestOutputImpl(
    uint32_t mailbox_index, uint32_t frontbuffer_width,
    uint32_t frontbuffer_height,
    std::function<bool(GuestOutputRefreshContext& context)> refresher,
    bool& is_8bpc_out_ref) {
  void* texture =
      EnsureGuestOutputTexture(mailbox_index, frontbuffer_width,
                               frontbuffer_height);
  if (!texture) {
    return false;
  }
  // Hand the mailbox texture to the producer (IssueSwap) to fill with the
  // current frontbuffer; it records + submits its own Metal work.
  if (mailbox_index < guest_output_depth_valid_.size()) {
    guest_output_depth_valid_[mailbox_index] = false;
    guest_output_jitter_x_[mailbox_index] = 0.0f;
    guest_output_jitter_y_[mailbox_index] = 0.0f;
  }
  const bool want_depth = want_scene_depth_.load(std::memory_order_relaxed);
  MetalGuestOutputRefreshContext context(is_8bpc_out_ref, texture, this,
                                         mailbox_index, want_depth);
  // The mailbox texture is RGBA8, so whatever the guest format, the image has
  // no more than 8 bits per channel and needs no dithering at 1:1.
  context.SetIs8bpc(true);
  const bool ok = refresher(context);
  if (ok) {
    if (mailbox_index < guest_output_depth_valid_.size()) {
      guest_output_depth_valid_[mailbox_index] = context.scene_depth_provided();
      guest_output_depth_reversed_[mailbox_index] =
          context.scene_depth_reversed();
      guest_output_jitter_x_[mailbox_index] = context.temporal_jitter_x();
      guest_output_jitter_y_[mailbox_index] = context.temporal_jitter_y();
    }
    guest_frame_seq_.fetch_add(1, std::memory_order_release);
  }
  return ok;
}

void MetalPresenter::LogGuestOutputPaintFlowIfChanged(
    const GuestOutputPaintFlow& flow) {
  bool changed = flow.effect_count != last_logged_effect_count_;
  for (size_t i = 0; !changed && i < flow.effect_count; ++i) {
    changed = flow.effects[i] != last_logged_effects_[i] ||
              flow.effect_output_sizes[i] != last_logged_effect_output_sizes_[i];
  }
  if (!changed) {
    return;
  }
  last_logged_effect_count_ = flow.effect_count;
  std::string chain;
  for (size_t i = 0; i < flow.effect_count; ++i) {
    last_logged_effects_[i] = flow.effects[i];
    last_logged_effect_output_sizes_[i] = flow.effect_output_sizes[i];
    chain += fmt::format("{}{} -> {}x{}", i ? ", " : "",
                         GetGuestOutputPaintEffectName(flow.effects[i]),
                         flow.effect_output_sizes[i].first,
                         flow.effect_output_sizes[i].second);
  }
  if (flow.effect_count) {
    XELOGI("MetalPresenter: guest output {}x{} painted with: {}",
           flow.properties.frontbuffer_width,
           flow.properties.frontbuffer_height, chain);
  }
}

bool MetalPresenter::EncodeAndPresentTextureLocked(
    void* layer_ptr, void* command_buffer_ptr, void* source_texture_ptr,
    const GuestOutputProperties& guest_output_properties,
    const GuestOutputPaintConfig& guest_output_paint_config,
    bool execute_ui_drawers, double present_after_min_duration,
    uint64_t frame_seq, void* guest_depth_texture, bool guest_depth_reversed,
    float guest_jitter_x, float guest_jitter_y,
    double* out_nd_wait_seconds) {
  if (out_nd_wait_seconds) {
    *out_nd_wait_seconds = 0.0;
  }
  CAMetalLayer* layer = (__bridge CAMetalLayer*)layer_ptr;
  const double nd_start = CACurrentMediaTime();
  id<CAMetalDrawable> drawable = [layer nextDrawable];
  if (out_nd_wait_seconds) {
    *out_nd_wait_seconds = std::max(0.0, CACurrentMediaTime() - nd_start);
  }
  if (!drawable) {
    return false;
  }

  id<MTLCommandBuffer> command_buffer =
      (__bridge id<MTLCommandBuffer>)command_buffer_ptr;
  id<MTLTexture> guest_output_texture =
      (__bridge id<MTLTexture>)source_texture_ptr;

  uint32_t drawable_width = uint32_t(drawable.texture.width);
  uint32_t drawable_height = uint32_t(drawable.texture.height);
  GuestOutputPaintFlow flow = {};
  if (guest_output_texture && EnsureGuestOutputPaintResources()) {
    flow = GetGuestOutputPaintFlow(
        guest_output_properties, drawable_width, drawable_height,
        kMaxRenderTargetSize, kMaxRenderTargetSize, guest_output_paint_config);
  }
  LogGuestOutputPaintFlowIfChanged(flow);

  // Effects followed by another effect render into intermediate textures in
  // their own passes, before the drawable pass.
  void* effect_source = (__bridge void*)guest_output_texture;
  for (size_t i = 0; i + 1 < flow.effect_count; ++i) {
    const std::pair<uint32_t, uint32_t>& intermediate_size =
        flow.effect_output_sizes[i];
    void* intermediate = EnsureGuestOutputIntermediateTexture(
        i, intermediate_size.first, intermediate_size.second);
    if (!intermediate) {
      flow.effect_count = 0;
      break;
    }
    MTLRenderPassDescriptor* intermediate_pass =
        [MTLRenderPassDescriptor renderPassDescriptor];
    intermediate_pass.colorAttachments[0].texture =
        (__bridge id<MTLTexture>)intermediate;
    // The effect covers the whole intermediate texture.
    intermediate_pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    intermediate_pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> intermediate_encoder =
        [command_buffer renderCommandEncoderWithDescriptor:intermediate_pass];
    bool encoded = EncodeGuestOutputPaintEffect(
        (__bridge void*)intermediate_encoder, flow, i,
        guest_output_paint_config, effect_source, false,
        intermediate_size.first, intermediate_size.second);
    [intermediate_encoder endEncoding];
    if (!encoded) {
      flow.effect_count = 0;
      break;
    }
    effect_source = intermediate;
  }

  // MetalFX Spatial / Temporal scaling + optional post-MetalFX RCAS
  // sharpening + Lanczos-2 supersampling downscale.
  bool use_metalfx_rcas = false;
  bool use_lanczos_downscale = false;
  uint32_t final_source_width = guest_output_properties.frontbuffer_width;
  uint32_t final_source_height = guest_output_properties.frontbuffer_height;
  const GuestOutputPaintConfig::Effect paint_effect =
      guest_output_paint_config.GetEffect();
  const bool temporal_requested =
      paint_effect == GuestOutputPaintConfig::Effect::kMetalFxTemporal &&
      SupportsGuestOutputPaintEffect(
          GuestOutputPaintConfig::Effect::kMetalFxTemporal);
  want_scene_depth_.store(temporal_requested, std::memory_order_relaxed);
  if (!temporal_requested && temporal_was_active_) {
    temporal_was_active_ = false;
    temporal_last_frame_seq_ = UINT64_MAX;
    temporal_last_source_tex_ = nullptr;
    if (temporal_scaler_) {
      temporal_scaler_->ResetHistory();
    }
  }

  if (flow.effect_count == 1) {
    uint32_t input_width = guest_output_properties.frontbuffer_width;
    uint32_t input_height = guest_output_properties.frontbuffer_height;
    const std::pair<uint32_t, uint32_t>& output_size =
        flow.effect_output_sizes[0];
    const bool is_downscale =
        output_size.first < input_width || output_size.second < input_height;
    const bool is_upscale =
        output_size.first >= input_width && output_size.second >= input_height &&
        (output_size.first > input_width || output_size.second > input_height);
    const bool is_upscale_or_native =
        output_size.first >= input_width && output_size.second >= input_height;

    if (temporal_requested && is_upscale_or_native) {
      if (!temporal_scaler_) {
        temporal_scaler_ = std::make_unique<MetalFxTemporalScaler>(
            device_, EnsureMotionEstimator());
      }
      void* temporal_out = nullptr;
      uint32_t temporal_w = 0, temporal_h = 0;
      bool ok = false;
      if (temporal_was_active_ && frame_seq == temporal_last_frame_seq_ &&
          source_texture_ptr == temporal_last_source_tex_) {
        ok = temporal_scaler_->GetCachedOutput(
            input_width, input_height, output_size.first, output_size.second,
            temporal_out, temporal_w, temporal_h);
      }
      if (!ok) {
        ok = temporal_scaler_->EncodeStep(
            (__bridge void*)command_buffer,
            (__bridge void*)guest_output_texture, input_width, input_height,
            output_size.first, output_size.second, guest_depth_texture,
            guest_depth_reversed, guest_jitter_x, guest_jitter_y,
            !temporal_was_active_, temporal_out, temporal_w, temporal_h);
        if (ok) {
          temporal_last_frame_seq_ = frame_seq;
          temporal_last_source_tex_ = source_texture_ptr;
          temporal_was_active_ = true;
        }
      }
      if (ok && temporal_out) {
        effect_source = temporal_out;
        final_source_width = temporal_w;
        final_source_height = temporal_h;
        if (temporal_w == output_size.first &&
            temporal_h == output_size.second &&
            guest_output_paint_config.GetMetalFxSharpness() > 0.0f) {
          use_metalfx_rcas = true;
        }
      }
    } else if (paint_effect ==
                   GuestOutputPaintConfig::Effect::kMetalFxSpatial &&
               is_upscale &&
               SupportsGuestOutputPaintEffect(
                   GuestOutputPaintConfig::Effect::kMetalFxSpatial)) {
      void* metalfx_output = nullptr;
      void* scaler_ptr =
          EnsureMetalFxScaler(input_width, input_height, output_size.first,
                              output_size.second,
                              (__bridge void*)command_buffer, metalfx_output);
      if (scaler_ptr) {
        id<MTLFXSpatialScalerBase> scaler =
            (__bridge id<MTLFXSpatialScalerBase>)scaler_ptr;
        scaler.colorTexture = guest_output_texture;
        scaler.outputTexture = (__bridge id<MTLTexture>)metalfx_output;
        scaler.inputContentWidth = input_width;
        scaler.inputContentHeight = input_height;
        if (@available(macOS 26.0, *)) {
          if (metalfx_metal4_) {
            EncodeMetal4Fx(command_buffer, scaler,
                           {scaler.colorTexture, scaler.outputTexture});
          }
        }
        if (!metalfx_metal4_) {
          EncodeWithMetal3(command_buffer, ^(id<MTLCommandBuffer> metal3) {
            [(id<MTLFXSpatialScaler>)scaler encodeToCommandBuffer:metal3];
          });
        }
        effect_source = metalfx_output;
        final_source_width = output_size.first;
        final_source_height = output_size.second;
        if (guest_output_paint_config.GetMetalFxSharpness() > 0.0f) {
          use_metalfx_rcas = true;
        }
      }
    } else if (is_downscale && cvars::metal_lanczos_downscale &&
               (paint_effect ==
                    GuestOutputPaintConfig::Effect::kMetalFxSpatial ||
                paint_effect ==
                    GuestOutputPaintConfig::Effect::kMetalFxTemporal ||
                paint_effect == GuestOutputPaintConfig::Effect::kBilinear)) {
      use_lanczos_downscale = true;
    }
  }

  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = drawable.texture;
  pass.colorAttachments[0].loadAction = MTLLoadActionClear;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  // Black letterbox/pillarbox bars around the aspect-corrected guest image.
  pass.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);

  id<MTLRenderCommandEncoder> encoder =
      [command_buffer renderCommandEncoderWithDescriptor:pass];
  if (flow.effect_count) {
    bool painted = false;
    if (use_metalfx_rcas) {
      painted = EncodeMetalFxRcasPass(
          (__bridge void*)encoder, flow, flow.effect_count - 1,
          guest_output_paint_config.GetMetalFxSharpness(),
          guest_output_paint_config.GetDither(), effect_source, drawable_width,
          drawable_height);
    } else if (use_lanczos_downscale) {
      painted = EncodeLanczosDownscalePass(
          (__bridge void*)encoder, flow, flow.effect_count - 1,
          guest_output_paint_config.GetDither(), effect_source,
          final_source_width, final_source_height, drawable_width,
          drawable_height);
    }
    if (!painted) {
      EncodeGuestOutputPaintEffect(
          (__bridge void*)encoder, flow, flow.effect_count - 1,
          guest_output_paint_config, effect_source, true, drawable_width,
          drawable_height);
    }
  }

  // UI overlays (ImGui: emulator dialogs AND guest system dialogs) draw into
  // this same pass, on top of the guest image, before the encoder ends. They
  // composite into the drawable only -- no guest state is reachable from
  // here, which is what makes overlay drawing incapable of perturbing guest
  // output.
  //
  // Not drawing these is not cosmetic: xeXamDispatchDialog blocks its guest
  // thread on fence.Wait() until an ImGui-drawn modal is dismissed, so a
  // title that raises a system dialog hangs forever if nothing renders it.
  if (execute_ui_drawers) {
    MetalUIDrawContext ui_draw_context(
        *this, uint32_t(drawable.texture.width),
        uint32_t(drawable.texture.height), (__bridge void*)command_buffer,
        (__bridge void*)encoder);
    ExecuteUIDrawersFromUIThread(ui_draw_context);
  }

  [encoder endEncoding];

  // A silent GPU fault in the present blit leaves the window on the last good
  // frame while the game keeps running — reads as a "GPU freeze". Log it.
  // Also report the paint's GPU time every 600 paints, which is what the
  // upscaling effects cost on top of the guest's own rendering.
  [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
    static std::atomic<uint64_t> s_paint_gpu_ns{0};
    static std::atomic<uint32_t> s_paint_count{0};
    if (cb.status == MTLCommandBufferStatusCompleted &&
        cb.GPUEndTime > cb.GPUStartTime) {
      uint64_t paint_gpu_ns = uint64_t((cb.GPUEndTime - cb.GPUStartTime) * 1e9);
      uint64_t gpu_ns = s_paint_gpu_ns.fetch_add(paint_gpu_ns) + paint_gpu_ns;
      uint32_t paint_count = s_paint_count.fetch_add(1) + 1;
      if (paint_count >= 600) {
        XELOGI("MetalPresenter: paint GPU time {:.3f} ms average over {} "
               "paints",
               double(gpu_ns) / double(paint_count) * 1e-6, paint_count);
        s_paint_gpu_ns.store(0);
        s_paint_count.store(0);
      }
    }
    if (cb.status == MTLCommandBufferStatusError) {
      static uint32_t s_present_errors = 0;
      if (s_present_errors++ < 32) {
        NSError* err = cb.error;
        XELOGE("Metal GPU FAULT (present): {} (code {})",
               err.localizedDescription ? err.localizedDescription.UTF8String
                                        : "(no description)",
               err ? long(err.code) : -1L);
      }
    }
  }];
  if (log_present_pacing_) {
    if (!present_pacing_log_) {
      present_pacing_log_ = std::make_shared<PresentPacingLog>();
    }
    std::shared_ptr<PresentPacingLog> log = present_pacing_log_;
    double hz;
    {
      std::lock_guard<std::mutex> lock(surface_mutex_);
      hz = display_max_hz_;
    }
    const double hold = present_after_min_duration;
    [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
      std::lock_guard<std::mutex> lock(log->mutex);
      // 0 for one that never appeared: replaced by the next one in time, or
      // the window or the display is not showing.
      if (shown.presentedTime <= 0.0) {
        if (++log->never_shown % PresentPacingStats::kFrames == 0) {
          XELOGI("Frame pacing: {} frames never reached the display",
                 log->never_shown);
        }
        return;
      }
      if (log->stats.Add(shown.presentedTime, hz)) {
        const double uneven = log->stats.uneven() * 100.0;
        XELOGI("Frame pacing: {:.1f}% uneven on a {:.0f} Hz display, even "
               "pacing {} (refreshes:frames {})",
               uneven, hz, hold > 0.0 ? "on" : "off", log->stats.Take());
      }
    }];
  }
  if (present_after_min_duration > 0.0) {
    [command_buffer presentDrawable:drawable
               afterMinimumDuration:present_after_min_duration];
  } else {
    [command_buffer presentDrawable:drawable];
  }
  [command_buffer commit];
  return true;
}

Presenter::PaintResult MetalPresenter::PaintAndPresentImpl(
    bool execute_ui_drawers) {
  std::lock_guard<std::mutex> present_lock(present_mutex_);
  void* layer_ptr;
  double display_hz = 60.0;
  {
    std::lock_guard<std::mutex> lock(surface_mutex_);
    layer_ptr = metal_layer_;
    display_hz = display_max_hz_;
  }
  if (!layer_ptr) {
    return PaintResult::kNotPresented;
  }

  @autoreleasepool {
    id<MTLCommandBuffer> command_buffer =
        NewPresentCommandBuffer((__bridge id<MTLCommandQueue>)command_queue_);
    command_buffer.label = @"presenter:paint";

    // Take the ready guest-output image (if any). The consumer lock keeps the
    // acquired mailbox slot from being recycled while we sample it, so hold it
    // through commit.
    uint32_t mailbox_index = UINT32_MAX;
    GuestOutputProperties guest_output_properties;
    GuestOutputPaintConfig guest_output_paint_config;
    std::unique_lock<std::mutex> consumer_lock = ConsumeGuestOutput(
        mailbox_index, &guest_output_properties, &guest_output_paint_config);
    id<MTLTexture> guest_output_texture = nil;
    void* guest_depth_texture = nullptr;
    bool guest_depth_reversed = true;
    float guest_jitter_x = 0.0f;
    float guest_jitter_y = 0.0f;
    if (mailbox_index != UINT32_MAX &&
        mailbox_index < guest_output_textures_.size() &&
        guest_output_textures_[mailbox_index]) {
      guest_output_texture =
          (__bridge id<MTLTexture>)guest_output_textures_[mailbox_index];
      if (guest_output_depth_valid_[mailbox_index] &&
          guest_output_depth_textures_[mailbox_index]) {
        guest_depth_texture = guest_output_depth_textures_[mailbox_index];
        guest_depth_reversed = guest_output_depth_reversed_[mailbox_index];
      }
      guest_jitter_x = guest_output_jitter_x_[mailbox_index];
      guest_jitter_y = guest_output_jitter_y_[mailbox_index];
    }

    const uint64_t cur_seq = guest_frame_seq_.load(std::memory_order_acquire);
    const bool is_new_guest_frame =
        guest_output_texture != nil && cur_seq != last_painted_guest_seq_;
    double hold = 0.0;
    if (is_new_guest_frame) {
      last_painted_guest_seq_ = cur_seq;
      if (cvars::metal_even_frame_pacing) {
        hold = present_pacer_.Hold(CACurrentMediaTime(), display_hz,
                                   present_blocked_seconds_);
      } else {
        present_pacer_.Reset();
      }
      log_present_pacing_ = cvars::metal_log_frame_pacing;
    }
    const bool presented = EncodeAndPresentTextureLocked(
        layer_ptr, (__bridge void*)command_buffer,
        (__bridge void*)guest_output_texture, guest_output_properties,
        guest_output_paint_config, execute_ui_drawers, hold, cur_seq,
        guest_depth_texture, guest_depth_reversed, guest_jitter_x,
        guest_jitter_y, &present_blocked_seconds_);
    log_present_pacing_ = false;
    consumer_lock.unlock();
    return presented ? PaintResult::kPresented : PaintResult::kNotPresented;
  }
}

}  // namespace metal
}  // namespace ui
}  // namespace xe
