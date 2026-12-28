/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_RT_TRANSFER_H_
#define XENIA_GPU_METAL_METAL_RT_TRANSFER_H_

#import <Metal/Metal.h>

#include <cstdint>

#include "xenia/base/logging.h"
#include "xenia/gpu/metal/metal_rt_internal.h"

// What the texture-to-texture passes of the render target cache share: small
// fullscreen draws that map each destination pixel to its EDRAM tile and read
// the source texture's pixel there.

// The start of every library: the fullscreen triangle, and the tile mapping.
#define XE_TRANSFER_MSL_COMMON R"METAL(
      #include <metal_stdlib>
      using namespace metal;
      struct VOut { float4 pos [[position]]; };
      vertex VOut xe_fullscreen_vs(uint vid [[vertex_id]]) {
        VOut o;
        float2 t = float2(float((vid << 1) & 2), float(vid & 2));
        o.pos = float4(t * 2.0 - 1.0, 0.0, 1.0);
        return o;
      }
      struct DepthOut { float depth [[depth(any)]]; };
      // shifts: dst_x | dst_y<<4 | src_x<<8 | src_y<<12 (sample->pixel).
      struct XferParams {
        uint src_base; uint src_pitch; uint dst_base; uint dst_pitch;
        uint start_tiles; uint end_tiles; uint value; uint shifts;
      };
      // The source pixel of a destination pixel; discards outside the tiles.
      // Between color and depth, swap_columns: depth EDRAM addressing swaps
      // the 40-sample column halves of each tile.
      static uint2 xe_xfer_src(uint2 dp, constant XferParams& p,
                               bool swap_columns) {
        uint2 ds = uint2(dp.x << (p.shifts & 15u),
                         dp.y << ((p.shifts >> 4) & 15u));
        uint dl = (ds.y / 16u) * p.dst_pitch + (ds.x / 80u);
        uint tile = p.dst_base + dl;
        if (tile < p.start_tiles || tile >= p.end_tiles) {
          discard_fragment();
        }
        uint sl = tile - p.src_base;
        uint tx = ds.x % 80u;
        if (swap_columns) {
          tx = tx < 40u ? tx + 40u : tx - 40u;
        }
        uint2 ss = uint2((sl % p.src_pitch) * 80u + tx,
                         (sl / p.src_pitch) * 16u + (ds.y % 16u));
        return uint2(ss.x >> ((p.shifts >> 8) & 15u),
                     ss.y >> ((p.shifts >> 12) & 15u));
      }
      // The EDRAM word of a k_8_8_8_8 color: logical .r is guest byte 0.
      static uint xe_rgba8_word(float4 c) {
        return uint(round(c.r * 255.0)) | (uint(round(c.g * 255.0)) << 8) |
               (uint(round(c.b * 255.0)) << 16) |
               (uint(round(c.a * 255.0)) << 24);
      }
      static float4 xe_word_rgba8(uint word) {
        return float4(float(word & 0xFFu), float((word >> 8) & 0xFFu),
                      float((word >> 16) & 0xFFu), float(word >> 24)) / 255.0;
      }
)METAL"

// Guest 20e4 (4-bit exponent, 20-bit mantissa, [0,2)) <-> float32, truncating,
// and the canonical unorm24 decode (pixel_formats.xesli XeUNorm24To32): exact
// division by 2^24 with the >>23 bias; /16777215.0 is off by an ULP for common
// values like 0xC00000. For libraries that do not start with kEdramMsl, which
// has its own.
#define XE_TRANSFER_MSL_DEPTH \
  R"METAL(
      static float xe_f20e4_to_f32(uint f24) {
        f24 &= 0xFFFFFFu;
        if (f24 == 0u) return 0.0;
        uint mantissa = f24 & 0xFFFFFu;
        uint exponent = f24 >> 20;
        if (exponent == 0u) {
          uint lzcnt = clz(mantissa) - (32u - 21u);
          exponent = uint(1 - int(lzcnt));
          mantissa = (mantissa << lzcnt) & 0xFFFFFu;
        }
        return as_type<float>(((exponent + 112u) << 23) | (mantissa << 3));
      }
      static uint xe_f32_to_f20e4(float f) {
        if (!(f > 0.0)) return 0u;
        uint u = as_type<uint>(f);
        if (u >= 0x40000000u) return 0xFFFFFFu;  // >= 2.0 saturates.
        if (u < 0x38800000u) {
          // Denormal in 20e4: shift the implicit-1 mantissa down.
          uint shift = min(113u - (u >> 23), 24u);
          u = (0x800000u | (u & 0x7FFFFFu)) >> shift;
        } else {
          u -= 0x38000000u;
        }
        return (u >> 3) & 0xFFFFFFu;
      }
      static float xe_unorm24_to_f32(uint d24) {
        return float(d24 + (d24 >> 23)) * (1.0 / 16777216.0);
      }
      // The attachment's depth as guest bits. For unorm24, the exact inverse of
      // the decode (xe_f32_to_unorm24 in metal_edram_msl.cc): multiplying by
      // 2^24 - 1 instead loses 1 for odd values between 0.25 and 0.5.
      static uint xe_depth_to_d24(float d, uint is_float24) {
        if (is_float24 != 0u) return xe_f32_to_f20e4(d * 2.0f);
        uint t = uint(rint(saturate(d) * 16777216.0));
        return t > 8388608u ? t - 1u : t;
      }
)METAL"

namespace xe {
namespace gpu {
namespace metal {

// XferParams above.
struct TransferParams {
  uint32_t src_base, src_pitch, dst_base, dst_pitch;
  uint32_t start_tiles, end_tiles, value, shifts;
};

template <typename Key>
TransferParams MakeTransferParams(const Key& source, const Key& dest,
                                  uint32_t start_tiles, uint32_t end_tiles,
                                  uint32_t value) {
  uint32_t sxs, sys, dxs, dys;
  GetMsaaShifts(uint32_t(source.msaa_samples), sxs, sys);
  GetMsaaShifts(uint32_t(dest.msaa_samples), dxs, dys);
  return {source.base_tiles, source.GetPitchTiles(), dest.base_tiles,
          dest.GetPitchTiles(), start_tiles, end_tiles, value,
          dxs | (dys << 4) | (sxs << 8) | (sys << 12)};
}

inline id<MTLLibrary> NewTransferLibrary(id<MTLDevice> device, NSString* source,
                                         const char* name) {
  NSError* error = nil;
  id<MTLLibrary> library = [device newLibraryWithSource:source
                                                options:nil
                                                  error:&error];
  if (!library) {
    XELOGE("MetalRenderTargetCache: {} library failed: {}", name,
           error ? error.localizedDescription.UTF8String : "?");
  }
  return library;
}

// A fullscreen pipeline to one color format, or to depth and stencil if
// `color_format` is MTLPixelFormatInvalid. Retained; null if it failed.
inline void* NewTransferPipeline(
    id<MTLLibrary> library, NSString* fragment, MTLPixelFormat color_format,
    MTLColorWriteMask write_mask = MTLColorWriteMaskAll) {
  MTLRenderPipelineDescriptor* descriptor =
      [[MTLRenderPipelineDescriptor alloc] init];
  descriptor.vertexFunction = [library newFunctionWithName:@"xe_fullscreen_vs"];
  descriptor.fragmentFunction = [library newFunctionWithName:fragment];
  if (color_format != MTLPixelFormatInvalid) {
    descriptor.colorAttachments[0].pixelFormat = color_format;
    descriptor.colorAttachments[0].writeMask = write_mask;
  } else {
    descriptor.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    descriptor.stencilAttachmentPixelFormat =
        MTLPixelFormatDepth32Float_Stencil8;
  }
  NSError* error = nil;
  id<MTLRenderPipelineState> pipeline =
      [library.device newRenderPipelineStateWithDescriptor:descriptor
                                                     error:&error];
  if (!pipeline) {
    XELOGE("MetalRenderTargetCache: {} pipeline (format {}) failed: {}",
           fragment.UTF8String, uint64_t(color_format),
           error ? error.localizedDescription.UTF8String : "?");
  }
  return (__bridge_retained void*)pipeline;
}

// Writes every pixel's depth and replaces its stencil with the reference.
inline void* NewReplaceDepthStencilState(id<MTLDevice> device) {
  MTLDepthStencilDescriptor* descriptor =
      [[MTLDepthStencilDescriptor alloc] init];
  descriptor.depthCompareFunction = MTLCompareFunctionAlways;
  descriptor.depthWriteEnabled = YES;
  MTLStencilDescriptor* stencil = [[MTLStencilDescriptor alloc] init];
  stencil.stencilCompareFunction = MTLCompareFunctionAlways;
  stencil.depthStencilPassOperation = MTLStencilOperationReplace;
  stencil.stencilFailureOperation = MTLStencilOperationReplace;
  stencil.depthFailureOperation = MTLStencilOperationReplace;
  stencil.writeMask = 0xFF;
  descriptor.frontFaceStencil = stencil;
  descriptor.backFaceStencil = stencil;
  return (__bridge_retained void*)[device
      newDepthStencilStateWithDescriptor:descriptor];
}

// A pass that keeps what the texture holds outside the draws.
inline MTLRenderPassDescriptor* NewTransferPass(void* texture, bool is_depth) {
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  auto attach = [&](MTLRenderPassAttachmentDescriptor* attachment) {
    attachment.texture = (__bridge id<MTLTexture>)texture;
    attachment.loadAction = MTLLoadActionLoad;
    attachment.storeAction = MTLStoreActionStore;
  };
  if (is_depth) {
    attach(pass.depthAttachment);
    attach(pass.stencilAttachment);
  } else {
    attach(pass.colorAttachments[0]);
  }
  return pass;
}

inline void DrawTransfer(id<MTLRenderCommandEncoder> encoder, void* pipeline,
                         id<MTLTexture> source, const TransferParams& params) {
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)pipeline];
  [encoder setFragmentTexture:source atIndex:0];
  [encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle
              vertexStart:0
              vertexCount:3];
}

// Rebuilds the stencil byte with one masked REPLACE pass per bit (states[8]):
// params.value is the bit, and the pipeline discards where the source's is
// clear. For devices without a shader stencil export.
inline void DrawTransferStencilBits(id<MTLRenderCommandEncoder> encoder,
                                    void* pipeline, void* const* states,
                                    id<MTLTexture> source,
                                    TransferParams params) {
  [encoder setStencilReferenceValue:0xFF];
  for (uint32_t bit = 0; bit < 8 && states[bit]; ++bit) {
    params.value = 1u << bit;
    [encoder
        setDepthStencilState:(__bridge id<MTLDepthStencilState>)states[bit]];
    DrawTransfer(encoder, pipeline, source, params);
  }
}

// A function of the kEdramMsl library compiled for one kind of work: `shape` is
// the value of its function constant `constant_index` (k*Shape there).
inline id<MTLFunction> ShapedEdramFunction(id<MTLLibrary> library, NSString* name,
                                           uint32_t constant_index, uint32_t shape,
                                           NSError** error) {
  MTLFunctionConstantValues* constants = [MTLFunctionConstantValues new];
  [constants setConstantValue:&shape type:MTLDataTypeUInt atIndex:constant_index];
  return [library newFunctionWithName:name constantValues:constants error:error];
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_RT_TRANSFER_H_
