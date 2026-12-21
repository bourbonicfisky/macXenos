/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_render_target_cache.h"
#include "xenia/gpu/metal/metal_rt_internal.h"
#include "xenia/gpu/metal/metal_vrs_msl.h"
#include "xenia/gpu/metal/metal_xenos_sample_positions.h"

#import <Metal/Metal.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <set>
#include <span>
#include <vector>

#include "xenia/base/logging.h"
#include "xenia/base/memory.h"
#include "xenia/gpu/edram_layout.h"
#include "xenia/gpu/metal/metal_command_processor.h"
#include "xenia/gpu/metal/metal_encode_stream.h"
#include "xenia/gpu/metal/metal_env_flags.h"
#include "xenia/gpu/metal/metal_strip_parent.h"
#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace metal {

bool MetalRenderTargetCache::EnsureVrsPipelines() {
  if (vrs_resolve_color_cs_pipeline_ && vrs_expand_color_cs_pipeline_ &&
      vrs_expand_depth_fs_pipeline_ && vrs_expand_depth_dss_) {
    return true;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!device || ![device supportsRasterizationRateMapWithLayerCount:1]) {
    return false;
  }
  if (!vrs_library_) {
    MTLCompileOptions* opts = [[MTLCompileOptions alloc] init];
    opts.languageVersion = MTLLanguageVersion3_0;
    NSError* error = nil;
    id<MTLLibrary> lib =
        [device newLibraryWithSource:[NSString stringWithUTF8String:kVrsMsl]
                             options:opts
                               error:&error];
    if (!lib) {
      XELOGE("MetalVRS: library compile failed: {}",
             error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    vrs_library_ = (__bridge_retained void*)lib;
  }
  id<MTLLibrary> lib = (__bridge id<MTLLibrary>)vrs_library_;
  auto make_cs = [&](NSString* name, void*& slot) -> bool {
    if (slot) return true;
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    NSError* error = nil;
    id<MTLComputePipelineState> pso =
        fn ? [device newComputePipelineStateWithFunction:fn error:&error] : nil;
    if (!pso) {
      XELOGE("MetalVRS: compute PSO {} failed: {}", name.UTF8String,
             error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    slot = (__bridge_retained void*)pso;
    return true;
  };
  if (!make_cs(@"resolve_vrs_color_cs", vrs_resolve_color_cs_pipeline_) ||
      !make_cs(@"expand_vrs_color_cs", vrs_expand_color_cs_pipeline_)) {
    return false;
  }
  if (!vrs_expand_depth_fs_pipeline_) {
    MTLRenderPipelineDescriptor* desc =
        [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = [lib newFunctionWithName:@"expand_vrs_depth_vs"];
    desc.fragmentFunction = [lib newFunctionWithName:@"expand_vrs_depth_fs"];
    desc.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    desc.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    NSError* error = nil;
    id<MTLRenderPipelineState> pso =
        [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pso) {
      XELOGE("MetalVRS: depth expand PSO failed: {}",
             error ? error.localizedDescription.UTF8String : "?");
      return false;
    }
    vrs_expand_depth_fs_pipeline_ = (__bridge_retained void*)pso;
  }
  if (!vrs_expand_stencil_fs_pipeline_) {
    MTLRenderPipelineDescriptor* desc =
        [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = [lib newFunctionWithName:@"expand_vrs_depth_vs"];
    desc.fragmentFunction = [lib newFunctionWithName:@"expand_vrs_stencil_fs"];
    desc.depthAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    desc.stencilAttachmentPixelFormat = (MTLPixelFormat)kDepthFormat;
    NSError* error = nil;
    id<MTLRenderPipelineState> pso =
        [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (pso) {
      vrs_expand_stencil_fs_pipeline_ = (__bridge_retained void*)pso;
    }
  }
  if (!vrs_expand_depth_dss_) {
    MTLDepthStencilDescriptor* dsd = [[MTLDepthStencilDescriptor alloc] init];
    dsd.depthCompareFunction = MTLCompareFunctionAlways;
    dsd.depthWriteEnabled = YES;
    id<MTLDepthStencilState> dss =
        [device newDepthStencilStateWithDescriptor:dsd];
    if (!dss) {
      return false;
    }
    vrs_expand_depth_dss_ = (__bridge_retained void*)dss;
  }
  return true;
}

void* MetalRenderTargetCache::GetOrCreateVrsResolveColorFsPipeline(
    uint64_t pixel_format) {
  auto it = vrs_resolve_color_fs_pipelines_.find(pixel_format);
  if (it != vrs_resolve_color_fs_pipelines_.end()) {
    return it->second;
  }
  if (!EnsureVrsPipelines() || !vrs_library_) {
    return nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  id<MTLLibrary> lib = (__bridge id<MTLLibrary>)vrs_library_;
  MTLRenderPipelineDescriptor* desc =
      [[MTLRenderPipelineDescriptor alloc] init];
  desc.vertexFunction = [lib newFunctionWithName:@"expand_vrs_depth_vs"];
  desc.fragmentFunction = [lib newFunctionWithName:@"resolve_vrs_color_fs"];
  desc.colorAttachments[0].pixelFormat = (MTLPixelFormat)pixel_format;
  NSError* error = nil;
  id<MTLRenderPipelineState> pso =
      [device newRenderPipelineStateWithDescriptor:desc error:&error];
  if (!pso) {
    XELOGE("MetalVRS: color fragment resolve PSO failed for format {}: {}",
           pixel_format, error ? error.localizedDescription.UTF8String : "?");
    vrs_resolve_color_fs_pipelines_[pixel_format] = nullptr;
    return nullptr;
  }
  void* retained = (__bridge_retained void*)pso;
  vrs_resolve_color_fs_pipelines_[pixel_format] = retained;
  return retained;
}

void* MetalRenderTargetCache::GetOrCreateVrsResolveDepthFsPipeline(
    uint64_t pixel_format) {
  auto it = vrs_resolve_depth_fs_pipelines_.find(pixel_format);
  if (it != vrs_resolve_depth_fs_pipelines_.end()) {
    return it->second;
  }
  if (!EnsureVrsPipelines() || !vrs_library_) {
    return nullptr;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  id<MTLLibrary> lib = (__bridge id<MTLLibrary>)vrs_library_;
  MTLRenderPipelineDescriptor* desc =
      [[MTLRenderPipelineDescriptor alloc] init];
  desc.vertexFunction = [lib newFunctionWithName:@"expand_vrs_depth_vs"];
  desc.fragmentFunction = [lib newFunctionWithName:@"resolve_vrs_depth_fs"];
  desc.colorAttachments[0].pixelFormat = (MTLPixelFormat)pixel_format;
  NSError* error = nil;
  id<MTLRenderPipelineState> pso =
      [device newRenderPipelineStateWithDescriptor:desc error:&error];
  if (!pso) {
    XELOGE("MetalVRS: depth fragment resolve PSO failed for format {}: {}",
           pixel_format, error ? error.localizedDescription.UTF8String : "?");
    vrs_resolve_depth_fs_pipelines_[pixel_format] = nullptr;
    return nullptr;
  }
  void* retained = (__bridge_retained void*)pso;
  vrs_resolve_depth_fs_pipelines_[pixel_format] = retained;
  return retained;
}

const MetalRenderTargetCache::VrsMapEntry*
MetalRenderTargetCache::GetOrCreateVrsMap(uint32_t logical_w,
                                          uint32_t logical_h, uint32_t mode) {
  if (!logical_w || !logical_h || mode == 0u) {
    return nullptr;
  }
  const uint64_t key = (uint64_t(mode) << 40u) | (uint64_t(logical_w) << 20u) |
                       uint64_t(logical_h);
  auto it = vrs_map_cache_.find(key);
  if (it != vrs_map_cache_.end()) {
    return &it->second;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  if (!device || ![device supportsRasterizationRateMapWithLayerCount:1]) {
    return nullptr;
  }
  MTLRasterizationRateMapDescriptor* desc =
      [[MTLRasterizationRateMapDescriptor alloc] init];
  desc.screenSize = MTLSizeMake(logical_w, logical_h, 1);
  // Build horizontal & vertical rate grids. For foveated modes on EDRAM-padded
  // attachments (where logical_h can be 2048-4096 rows while the visible 16:9
  // frame occupies the top active_h rows), align the vertical fovea to the
  // visible frame [0, active_h) so the screen center stays 100% full 2x!
  std::vector<float> horiz;
  std::vector<float> vert;
  auto fill_foveated = [&](float lo, float hi) {
    const uint32_t h_samples = (lo < 0.2f) ? 6u : 4u;
    const uint32_t active_h = std::min<uint32_t>(
        logical_h, std::max<uint32_t>(720u * draw_resolution_scale_y(),
                                      (logical_w * 9u + 15u) / 16u));
    // Vertical predicated-tiling strips (e.g. USF4 560x720 -> 1120x1440) are
    // narrower than tall: use uniform horizontal rate so adjacent strips have
    // zero center-screen seam, while still foveating vertically!
    if (logical_w < active_h) {
      horiz = {(lo < 0.2f) ? 0.85f : 0.75f};
    } else {
      horiz.assign(h_samples, 1.0f);
      horiz.front() = 0.5f;
      horiz.back() = 0.5f;
    }
    const uint32_t v_samples = (logical_h > active_h) ? 24u : h_samples;
    vert.resize(v_samples);
    for (uint32_t i = 0; i < v_samples; ++i) {
      const float y_mid =
          (float(i) + 0.5f) * (float(logical_h) / float(v_samples));
      const float v = y_mid / float(active_h);
      vert[i] = (v >= lo && v <= hi) ? 1.0f : 0.5f;
    }
  };
  switch (mode) {
    case 1u:  // offscreen: 0.5x uniform (1x physical inside 2x logical)
    case 5u:  // half: 0.5x uniform
      horiz = {0.5f};
      vert = {0.5f};
      break;
    case 2u:  // foveated-wide: center 67%x67% full 2x, 16.5% borders 1x
      fill_foveated(1.0f / 6.0f, 5.0f / 6.0f);
      break;
    case 3u:  // foveated: center 50%x50% full 2x, 25% borders 1x
      fill_foveated(0.25f, 0.75f);
      break;
    case 4u:  // 1.5x: 0.75x uniform (1920x1080 physical inside 2560x1440)
      horiz = {0.75f};
      vert = {0.75f};
      break;
    default:
      return nullptr;
  }
  MTLRasterizationRateLayerDescriptor* layer =
      [[MTLRasterizationRateLayerDescriptor alloc]
          initWithSampleCount:MTLSizeMake(horiz.size(), vert.size(), 0)
                   horizontal:horiz.data()
                     vertical:vert.data()];
  [desc setLayer:layer atIndex:0];
  id<MTLRasterizationRateMap> rate_map =
      [device newRasterizationRateMapWithDescriptor:desc];
  if (!rate_map) {
    XELOGW("MetalVRS: newRasterizationRateMapWithDescriptor failed ({}x{} m={})",
           logical_w, logical_h, mode);
    return nullptr;
  }
  const MTLSizeAndAlign psize = rate_map.parameterBufferSizeAndAlign;
  id<MTLBuffer> param_buf =
      [device newBufferWithLength:std::max<NSUInteger>(psize.size, 64u)
                          options:MTLResourceStorageModeShared];
  if (!param_buf) {
    return nullptr;
  }
  [rate_map copyParameterDataToBuffer:param_buf offset:0];
  const MTLSize phys = [rate_map physicalSizeForLayer:0];
  VrsMapEntry entry;
  entry.rate_map = (__bridge_retained void*)rate_map;
  entry.param_buffer = (__bridge_retained void*)param_buf;
  entry.phys_w = uint32_t(phys.width);
  entry.phys_h = uint32_t(phys.height);
  XELOGI("MetalVRS: created rate map mode={} logical={}x{} -> physical={}x{}",
         mode, logical_w, logical_h, entry.phys_w, entry.phys_h);
  auto [inserted, _] = vrs_map_cache_.emplace(key, entry);
  return &inserted->second;
}

bool MetalRenderTargetCache::ExpandVrsRenderTarget(
    const void* command_buffer, RenderTarget* render_target) {
  if (!render_target) {
    return true;
  }
  auto* target = static_cast<MetalRenderTarget*>(render_target);
  if (!target->active_vrs_map()) {
    return true;
  }
  id<MTLCommandBuffer> command = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLTexture> tex = (__bridge id<MTLTexture>)target->texture();
  id<MTLBuffer> vrs_params = (__bridge id<MTLBuffer>)target->active_vrs_params();
  const uint32_t logical_w = target->vrs_logical_width();
  const uint32_t logical_h = target->vrs_logical_height();
  target->clear_active_vrs();
  if (!command || !tex || !vrs_params || tex.sampleCount != 1 || !logical_w ||
      !logical_h || !EnsureVrsPipelines()) {
    return false;
  }
  const uint32_t w = std::min<uint32_t>(logical_w, uint32_t(tex.width));
  const uint32_t h = std::min<uint32_t>(logical_h, uint32_t(tex.height));
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  static uint64_t s_expand_count = 0;
  ++s_expand_count;
  if ((s_expand_count & (s_expand_count - 1u)) == 0u) {
    XELOGI("MetalVRS: expand #{} {} {}x{} (depth={})", s_expand_count,
           target->key().GetDebugName(), w, h, target->key().is_depth);
  }
  auto get_scratch = [&](MTLPixelFormat fmt, uint32_t sw, uint32_t sh,
                         MTLTextureUsage usage) -> id<MTLTexture> {
    const uint64_t skey = (uint64_t(fmt) << 36u) | (uint64_t(sw) << 18u) |
                          uint64_t(sh) |
                          ((usage & MTLTextureUsageRenderTarget) ? (1ull << 62)
                                                                 : 0ull);
    auto sit = vrs_expand_scratch_textures_.find(skey);
    if (sit != vrs_expand_scratch_textures_.end()) {
      return (__bridge id<MTLTexture>)sit->second;
    }
    MTLTextureDescriptor* td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                           width:sw
                                                          height:sh
                                                       mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    id<MTLTexture> s = [device newTextureWithDescriptor:td];
    if (s) {
      s.label = @"rtcache:vrs-expand-scratch";
      vrs_expand_scratch_textures_.emplace(skey, (__bridge_retained void*)s);
    }
    return s;
  };
  if (!target->key().is_depth) {
    id<MTLTexture> scratch =
        get_scratch(tex.pixelFormat, w, h, MTLTextureUsageShaderWrite);
    if (!scratch) {
      return false;
    }
    struct VrsResolveParams {
      uint32_t src_x, src_y, dst_x, dst_y, w, h, logical_w, logical_h;
      uint32_t flags;
      float exp_bias_scale;
      uint32_t hpo_min_x, hpo_min_y;
    } vp{0u, 0u, 0u, 0u, w, h, logical_w, logical_h, 0u, 1.0f, 0u, 0u};
    id<MTLComputePipelineState> cs =
        (__bridge id<MTLComputePipelineState>)vrs_expand_color_cs_pipeline_;
    id<MTLComputeCommandEncoder> compute = [command computeCommandEncoder];
    compute.label = @"rtcache:vrs-expand-color-cs";
    [compute setComputePipelineState:cs];
    [compute setTexture:scratch atIndex:0];
    [compute setTexture:tex atIndex:1];
    [compute setBuffer:vrs_params offset:0 atIndex:0];
    [compute setBytes:&vp length:sizeof(vp) atIndex:1];
    const NSUInteger tw = cs.threadExecutionWidth;
    const NSUInteger th =
        std::max<NSUInteger>(1, cs.maxTotalThreadsPerThreadgroup / tw);
    [compute dispatchThreads:MTLSizeMake(w, h, 1)
        threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
    [compute endEncoding];
    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
    blit.label = @"rtcache:vrs-expand-color-blit";
    [blit copyFromTexture:scratch
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, 1)
                toTexture:tex
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    return true;
  }
  // Depth (+ stencil) expansion via fullscreen render pass into scratch.
  id<MTLTexture> scratch =
      get_scratch(tex.pixelFormat, w, h, MTLTextureUsageRenderTarget);
  if (!scratch) {
    return false;
  }
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  pass.depthAttachment.texture = scratch;
  pass.depthAttachment.loadAction = MTLLoadActionDontCare;
  pass.depthAttachment.storeAction = MTLStoreActionStore;
  pass.stencilAttachment.texture = scratch;
  pass.stencilAttachment.loadAction = MTLLoadActionClear;
  pass.stencilAttachment.clearStencil = 0;
  pass.stencilAttachment.storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> enc =
      [command renderCommandEncoderWithDescriptor:pass];
  enc.label = @"rtcache:vrs-expand-depth";
  const uint32_t logical_size[2] = {logical_w, logical_h};
  [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                  vrs_expand_depth_fs_pipeline_];
  [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                vrs_expand_depth_dss_];
  [enc setFragmentTexture:tex atIndex:0];
  [enc setFragmentBuffer:vrs_params offset:0 atIndex:0];
  [enc setFragmentBytes:logical_size length:sizeof(logical_size) atIndex:1];
  [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
  const uint32_t pitch_tiles = target->key().GetPitchTiles();
  const uint32_t tile_h_host =
      (xenos::kEdramTileHeightSamples >>
       uint32_t(target->key().msaa_samples >= xenos::MsaaSamples::k2X)) *
      std::max<uint32_t>(draw_resolution_scale_y(), 1u);
  const uint32_t tile_rows =
      tile_h_host ? ((h + tile_h_host - 1u) / tile_h_host) : 0u;
  const bool need_stencil_expand =
      !pitch_tiles || !tile_rows ||
      SpanMayHaveNonZeroStencil(target->key().base_tiles, pitch_tiles,
                                tile_rows, pitch_tiles);
  if (need_stencil_expand &&
      tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
      vrs_expand_stencil_fs_pipeline_) {
    EnsureStencilBitStates();
    id<MTLTexture> stencil_view =
        [tex newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    if (stencil_view && stencil_bit_states_[0]) {
      [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      vrs_expand_stencil_fs_pipeline_];
      [enc setFragmentTexture:stencil_view atIndex:0];
      [enc setFragmentBuffer:vrs_params offset:0 atIndex:0];
      for (uint32_t bit = 0; bit < 8; ++bit) {
        const uint32_t sp[4] = {logical_w, logical_h, bit, 0u};
        [enc setDepthStencilState:(__bridge id<MTLDepthStencilState>)
                                      stencil_bit_states_[bit]];
        [enc setStencilReferenceValue:(1u << bit)];
        [enc setFragmentBytes:sp length:sizeof(sp) atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle
                vertexStart:0
                vertexCount:3];
      }
    }
  }
  [enc endEncoding];
  id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
  blit.label = @"rtcache:vrs-expand-depth-blit";
  [blit copyFromTexture:scratch
            sourceSlice:0
            sourceLevel:0
           sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(w, h, 1)
              toTexture:tex
       destinationSlice:0
       destinationLevel:0
      destinationOrigin:MTLOriginMake(0, 0, 0)];
  [blit endEncoding];
  return true;
}

void MetalRenderTargetCache::PrepareRenderPassVrs(
    const void* command_buffer, void* pass_descriptor,
    uint32_t bound_color_mask, bool has_depth, uint32_t pass_min_width,
    uint32_t pass_min_height, uint32_t raster_sample_count, bool scratch_only,
    bool has_inpass_mat, void (*before_encode)(void*),
    void* before_encode_ctx, uint32_t active_overwrite_color_mask) {
  const uint32_t mode = ParseMetalVrsMode();
  if (mode == 0u || !pass_descriptor) {
    return;
  }
  MTLRenderPassDescriptor* pass =
      (__bridge MTLRenderPassDescriptor*)pass_descriptor;
  RenderTarget* const* accumulated = last_update_accumulated_render_targets();
  MetalRenderTarget* bound_rts[5] = {};
  bool bound_loaded[5] = {};
  uint32_t bound_count = 0;
  if (has_depth && accumulated[0]) {
    bound_rts[0] = static_cast<MetalRenderTarget*>(accumulated[0]);
    bound_loaded[0] = (pass.depthAttachment.texture &&
                       pass.depthAttachment.loadAction == MTLLoadActionLoad) ||
                      (pass.stencilAttachment.texture &&
                       pass.stencilAttachment.loadAction == MTLLoadActionLoad);
    ++bound_count;
  }
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    if ((bound_color_mask & (1u << i)) && accumulated[1u + i]) {
      bound_rts[1u + i] = static_cast<MetalRenderTarget*>(accumulated[1u + i]);
      bound_loaded[1u + i] =
          pass.colorAttachments[i].texture &&
          pass.colorAttachments[i].loadAction == MTLLoadActionLoad;
      ++bound_count;
    }
  }
  if (!bound_count) {
    return;
  }
  bool drained = false;
  auto ensure_drained = [&]() {
    if (!drained && before_encode) {
      before_encode(before_encode_ctx);
      drained = true;
    }
  };
  auto fallback_linear = [&]() {
    for (uint32_t s = 0; s < 5; ++s) {
      if (!bound_rts[s]) continue;
      if (bound_loaded[s]) {
        if (bound_rts[s]->active_vrs_map()) {
          ensure_drained();
          ExpandVrsRenderTarget(command_buffer, bound_rts[s]);
        }
      } else {
        bound_rts[s]->clear_active_vrs();
      }
    }
  };
  for (const auto& pm : pending_in_pass_mat_) {
    if (!pm.valid) continue;
    has_inpass_mat = true;
    if (pm.is_direct) {
      for (const auto& span : pm.direct_sources) {
        RenderTarget* src_rt = FindCanonicalAttachment(span.src_attachment);
        if (src_rt &&
            static_cast<MetalRenderTarget*>(src_rt)->active_vrs_map()) {
          ensure_drained();
          ExpandVrsRenderTarget(command_buffer, src_rt);
        }
      }
    }
  }
  const uint32_t sx = draw_resolution_scale_x();
  const uint32_t sy = draw_resolution_scale_y();
  if (scratch_only || has_inpass_mat || raster_sample_count != 1u ||
      (sx < 2u && sy < 2u) || pass_min_width < 128u || pass_min_height < 128u) {
    fallback_linear();
    return;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  const bool allow_f32_filter = device && device.supports32BitFloatFiltering;
  // Verify every bound color texture format can be sampled + expanded safely.
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    if (!bound_rts[1u + i]) continue;
    id<MTLTexture> tex = (__bridge id<MTLTexture>)bound_rts[1u + i]->texture();
    if (!tex || !IsVrsSupportedColorFormat(tex.pixelFormat, allow_f32_filter)) {
      fallback_linear();
      return;
    }
  }
  // Check whether any bound attachment loads existing content.
  bool any_loaded = false;
  bool all_loaded_same_vrs = true;
  void* common_map = nullptr;
  void* common_params = nullptr;
  uint32_t common_w = 0;
  uint32_t common_h = 0;
  for (uint32_t s = 0; s < 5; ++s) {
    if (!bound_rts[s] || !bound_loaded[s]) continue;
    any_loaded = true;
    void* m = bound_rts[s]->active_vrs_map();
    if (!m || bound_rts[s]->vrs_logical_width() != pass_min_width ||
        bound_rts[s]->vrs_logical_height() != pass_min_height) {
      all_loaded_same_vrs = false;
      break;
    }
    if (!common_map) {
      common_map = m;
      common_params = bound_rts[s]->active_vrs_params();
      common_w = bound_rts[s]->vrs_logical_width();
      common_h = bound_rts[s]->vrs_logical_height();
    } else if (common_map != m) {
      all_loaded_same_vrs = false;
      break;
    }
  }
  if (any_loaded) {
    if (all_loaded_same_vrs && common_map) {
      // Seamlessly continue the existing VRS pass (e.g. transparencies/HUD).
      pass.rasterizationRateMap =
          (__bridge id<MTLRasterizationRateMap>)common_map;
      for (uint32_t s = 0; s < 5; ++s) {
        if (bound_rts[s]) {
          bound_rts[s]->set_active_vrs(common_map, common_params, common_w,
                                       common_h);
        }
      }
      return;
    }
    // Color-only post-FX passes (bloom/blur/DoF/tonemap) often start with a
    // full-16:9 opaque quad on an EDRAM-padded texture (so default Load-skip
    // kept MTLLoadActionLoad because quad height < EDRAM padding height).
    // When VRS wants this pass and every loaded color target is overwritten by
    // that quad, promote to MTLLoadActionDontCare and enter VRS cleanly!
    const uint32_t guest_w_chk = pass_min_width / std::max<uint32_t>(sx, 1u);
    const bool want_vrs_chk =
        (mode == 1u) ? (!has_depth && guest_w_chk <= 640u && guest_w_chk >= 160u)
                     : (guest_w_chk >= 320u);
    if (!has_depth && want_vrs_chk && active_overwrite_color_mask) {
      bool all_overwritten = true;
      for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
        if (bound_rts[1u + i] && bound_loaded[1u + i] &&
            !(active_overwrite_color_mask & (1u << i))) {
          all_overwritten = false;
          break;
        }
      }
      if (all_overwritten) {
        for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
          if (bound_rts[1u + i] && bound_loaded[1u + i]) {
            pass.colorAttachments[i].loadAction = MTLLoadActionDontCare;
            bound_loaded[1u + i] = false;
          }
        }
        any_loaded = false;
      }
    }
    if (any_loaded) {
      fallback_linear();
      return;
    }
  }
  // Fresh pass (all bound attachments Clear or DontCare): decide if mode wants
  // VRS on this pass.
  const uint32_t guest_w = pass_min_width / std::max<uint32_t>(sx, 1u);
  const uint32_t guest_h = pass_min_height / std::max<uint32_t>(sy, 1u);
  bool want_vrs = false;
  if (mode == 1u) {
    // offscreen ("Smart 2x/3x"): color-only offscreen post-FX passes <= 640px
    // wide (bloom/blur/DoF) and depth-only square shadow maps (512/1024/1280),
    // keeping main 3D & HUD 100% native 2x/3x.
    const bool is_offscreen_postfx =
        !has_depth && guest_w <= 640u && guest_w >= 160u;
    const bool is_shadow_map =
        bound_color_mask == 0u && has_depth && guest_w >= 256u &&
        guest_w <= 1024u && (guest_w & (guest_w - 1u)) == 0u;
    want_vrs = is_offscreen_postfx || is_shadow_map;
  } else {
    // foveated-wide / foveated / 1.5x / half: apply to all >= 320px guest passes.
    want_vrs = guest_w >= 320u;
  }
  if (!want_vrs) {
    fallback_linear();
    return;
  }
  const VrsMapEntry* entry =
      GetOrCreateVrsMap(pass_min_width, pass_min_height, mode);
  if (!entry || !entry->rate_map || !entry->param_buffer) {
    fallback_linear();
    return;
  }
  // Metal requires every attachment to be at least physicalSizeForLayer:0.
  for (uint32_t s = 0; s < 5; ++s) {
    if (!bound_rts[s]) continue;
    id<MTLTexture> tex = (__bridge id<MTLTexture>)bound_rts[s]->texture();
    if (!tex || tex.width < entry->phys_w || tex.height < entry->phys_h) {
      fallback_linear();
      return;
    }
  }
  pass.rasterizationRateMap =
      (__bridge id<MTLRasterizationRateMap>)entry->rate_map;
  for (uint32_t s = 0; s < 5; ++s) {
    if (bound_rts[s]) {
      bound_rts[s]->set_active_vrs(entry->rate_map, entry->param_buffer,
                                   pass_min_width, pass_min_height);
    }
  }
  static uint64_t s_vrs_passes = 0;
  ++s_vrs_passes;
  if ((s_vrs_passes & (s_vrs_passes - 1u)) == 0u) {
    XELOGI("MetalVRS: pass #{} mode={} {}x{} -> phys={}x{} depth={} cmask={:X}",
           s_vrs_passes, mode, pass_min_width, pass_min_height, entry->phys_w,
           entry->phys_h, has_depth, bound_color_mask);
  }
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe
