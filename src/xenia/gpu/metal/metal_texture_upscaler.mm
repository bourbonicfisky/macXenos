/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_texture_upscaler.h"

#import <CoreML/CoreML.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <fstream>
#include <mutex>
#include <unordered_map>

#include "third_party/stb/stb_image_write.h"
#include "xenia/base/logging.h"

namespace xe::gpu::metal {
namespace {

// Self-contained MSL compute kernels:
// 1. `alpha_bleed_dilate`: fills RGB of fully transparent pixels (alpha < 4/255)
//    from nearby opaque pixels so edge-directed RGB upscalers (MetalFX, Lanczos,
//    CoreML) never bleed black/garbage texels across cutout UI/sprite edges.
// 2. `alpha_to_rgb_pad`: packs the alpha channel into a padded grayscale RGBA
//    texture so MetalFX Spatial Scaler can reconstruct crisp, anti-aliased 2x
//    alpha silhouettes instead of 1x bilinear stair-steps.
// 3. `lanczos3_2x`: 6x6 Lanczos-3 2x upscaler on both RGB and alpha with wrap or
//    clamp-to-edge addressing and anti-ringing neighborhood clamping.
// 4. `rcas_sharpen`: AMD FidelityFX-style Robust Contrast Adaptive Sharpening
//    pass (gentle alpha sharpening when varying alpha is present).
// 5. `metalfx_alpha_merge`: combines MetalFX-upscaled RGB with MetalFX-upscaled
//    (or opaque) alpha directly from the padded MetalFX outputs.
NSString* const kUpscalerMetalSource = @R"(
#include <metal_stdlib>
using namespace metal;

struct UpscaleParams {
  uint src_w;
  uint src_h;
  uint dst_w;
  uint dst_h;
  uint wrap;
  float sharpness;
  uint pad;
  uint has_alpha;
};

inline int2 resolve_coord(int2 p, int2 size, uint wrap) {
  if (wrap != 0u) {
    int x = p.x % size.x;
    int y = p.y % size.y;
    if (x < 0) x += size.x;
    if (y < 0) y += size.y;
    return int2(x, y);
  }
  return clamp(p, int2(0), size - int2(1));
}

inline float lanczos3(float x) {
  float ax = abs(x);
  if (ax < 1e-5f) return 1.0f;
  if (ax >= 3.0f) return 0.0f;
  const float pi = 3.14159265358979323846f;
  float px = pi * ax;
  float px3 = px / 3.0f;
  return (sin(px) / px) * (sin(px3) / px3);
}

kernel void alpha_bleed_dilate(texture2d<float, access::read> src [[texture(0)]],
                               texture2d<float, access::write> dst [[texture(1)]],
                               constant UpscaleParams& p [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.src_w || gid.y >= p.src_h) return;
  float4 c = src.read(gid);
  if (c.a >= (4.0f / 255.0f)) {
    dst.write(c, gid);
    return;
  }
  int2 ssize = int2(int(p.src_w), int(p.src_h));
  int2 pos = int2(gid);
  float3 acc = float3(0.0f);
  float wsum = 0.0f;
  // Prefer immediate 3x3 opaque neighbors; fall back to 5x5 if needed.
  for (int r = 1; r <= 2; ++r) {
    for (int dy = -r; dy <= r; ++dy) {
      for (int dx = -r; dx <= r; ++dx) {
        if (r == 2 && abs(dx) < 2 && abs(dy) < 2) continue;
        float4 n = src.read(uint2(resolve_coord(pos + int2(dx, dy), ssize, p.wrap)));
        if (n.a >= (4.0f / 255.0f)) {
          float w = n.a / float(dx * dx + dy * dy);
          acc += n.rgb * w;
          wsum += w;
        }
      }
    }
    if (wsum > 1e-5f) break;
  }
  float3 rgb = (wsum > 1e-5f) ? (acc / wsum) : c.rgb;
  dst.write(float4(rgb, c.a), gid);
}

kernel void pack_padded_rgb_and_alpha(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst_rgb [[texture(1)]],
    texture2d<float, access::write> dst_alpha [[texture(2)]],
    constant UpscaleParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  const uint pw = p.src_w + p.pad * 2u;
  const uint ph = p.src_h + p.pad * 2u;
  if (gid.x >= pw || gid.y >= ph) return;
  int2 ssize = int2(int(p.src_w), int(p.src_h));
  int2 sc = resolve_coord(int2(int(gid.x) - int(p.pad), int(gid.y) - int(p.pad)),
                          ssize, p.wrap);
  float4 c = src.read(uint2(sc));
  dst_rgb.write(float4(c.rgb, 1.0f), gid);
  if (p.has_alpha != 0u) {
    dst_alpha.write(float4(c.a, c.a, c.a, 1.0f), gid);
  }
}

kernel void lanczos3_2x(texture2d<float, access::read> src [[texture(0)]],
                        texture2d<float, access::write> dst [[texture(1)]],
                        constant UpscaleParams& p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.dst_w || gid.y >= p.dst_h) return;
  int2 ssize = int2(int(p.src_w), int(p.src_h));
  // Center-aligned 2x coordinate mapping: dst pixel center -> src space.
  float2 src_pos = (float2(gid) + 0.5f) * 0.5f - 0.5f;
  int2 base = int2(floor(src_pos));
  float2 frac = src_pos - float2(base);

  // Lanczos-3 on RGB and alpha with local 2x2 neighborhood anti-ringing clamp.
  float4 sum = float4(0.0f);
  float wsum = 0.0f;
  float4 nmin = float4(1e9f);
  float4 nmax = float4(-1e9f);
  for (int j = -2; j <= 3; ++j) {
    float wy = lanczos3(float(j) - frac.y);
    for (int i = -2; i <= 3; ++i) {
      float wx = lanczos3(float(i) - frac.x);
      float w = wx * wy;
      int2 sc = resolve_coord(base + int2(i, j), ssize, p.wrap);
      float4 c = src.read(uint2(sc));
      sum += c * w;
      wsum += w;
      if (i >= 0 && i <= 1 && j >= 0 && j <= 1) {
        nmin = min(nmin, c);
        nmax = max(nmax, c);
      }
    }
  }
  float4 rgba = (wsum > 1e-6f) ? (sum / wsum) : nmin;
  // Soft anti-ringing on RGB; tighter clamp on alpha to avoid halo bleed into
  // fully transparent regions.
  float3 rgb_clamped = clamp(rgba.rgb, nmin.rgb, nmax.rgb);
  float3 rgb = mix(rgb_clamped, clamp(rgba.rgb, float3(0.0f), float3(1.0f)), 0.35f);
  float a = 1.0f;
  if (p.has_alpha != 0u) {
    float a_clamped = clamp(rgba.a, nmin.a, nmax.a);
    a = mix(a_clamped, saturate(rgba.a), 0.15f);
  }

  dst.write(float4(saturate(rgb), saturate(a)), gid);
}

kernel void rcas_sharpen(texture2d<float, access::read> src [[texture(0)]],
                         texture2d<float, access::write> dst [[texture(1)]],
                         constant UpscaleParams& p [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.dst_w || gid.y >= p.dst_h) return;
  int2 dsize = int2(int(p.dst_w), int(p.dst_h));
  int2 pos = int2(gid);

  float4 center = src.read(gid);
  float4 b = src.read(uint2(resolve_coord(pos + int2( 0, -1), dsize, p.wrap)));
  float4 d = src.read(uint2(resolve_coord(pos + int2(-1,  0), dsize, p.wrap)));
  float4 f = src.read(uint2(resolve_coord(pos + int2( 1,  0), dsize, p.wrap)));
  float4 h = src.read(uint2(resolve_coord(pos + int2( 0,  1), dsize, p.wrap)));

  // Perceptual luma weights (Rec.709).
  const float3 luma_w = float3(0.2126f, 0.7152f, 0.0722f);
  float lb = dot(b.rgb, luma_w);
  float ld = dot(d.rgb, luma_w);
  float le = dot(center.rgb, luma_w);
  float lf = dot(f.rgb, luma_w);
  float lh = dot(h.rgb, luma_w);

  float mn4 = min(min(lb, ld), min(lf, lh));
  float mx4 = max(max(lb, ld), max(lf, lh));

  float hit_min = min(mn4, le) / max(4.0f * mx4, 1e-4f);
  float hit_max = (1.0f - max(mx4, le)) / max(4.0f * mn4 - 4.0f, -1e-4f);
  float lobe = max(-hit_min, hit_max);
  float w = clamp(lobe, -0.1875f, 0.0f) * p.sharpness;

  float3 out_rgb = (w * (b.rgb + d.rgb + f.rgb + h.rgb) + center.rgb) / (4.0f * w + 1.0f);

  float out_a = center.a;
  if (p.has_alpha != 0u) {
    float amn4 = min(min(b.a, d.a), min(f.a, h.a));
    float amx4 = max(max(b.a, d.a), max(f.a, h.a));
    float ahit_min = min(amn4, center.a) / max(4.0f * amx4, 1e-4f);
    float ahit_max = (1.0f - max(amx4, center.a)) / max(4.0f * amn4 - 4.0f, -1e-4f);
    float alobe = max(-ahit_min, ahit_max);
    float aw = clamp(alobe, -0.1875f, 0.0f) * (p.sharpness * 0.5f);
    out_a = (aw * (b.a + d.a + f.a + h.a) + center.a) / (4.0f * aw + 1.0f);
  }
  dst.write(float4(saturate(out_rgb), saturate(out_a)), gid);
}

kernel void metalfx_alpha_merge(
    texture2d<float, access::read> fx_rgb [[texture(0)]],
    texture2d<float, access::read> fx_alpha [[texture(1)]],
    texture2d<float, access::write> dst [[texture(2)]],
    constant UpscaleParams& p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.dst_w || gid.y >= p.dst_h) return;
  uint2 sc = gid + uint2(p.pad * 2u, p.pad * 2u);
  float3 rgb = fx_rgb.read(sc).rgb;
  float a = (p.has_alpha != 0u) ? fx_alpha.read(sc).r : 1.0f;
  dst.write(float4(saturate(rgb), saturate(a)), gid);
}
)";

struct UpscaleParams {
  uint32_t src_w;
  uint32_t src_h;
  uint32_t dst_w;
  uint32_t dst_h;
  uint32_t wrap;
  float sharpness;
  uint32_t pad;
  uint32_t has_alpha;
};

bool HasVaryingAlpha(const uint8_t* rgba, uint32_t w, uint32_t h) {
  const size_t count = size_t(w) * h;
  bool seen_opaque = false;
  bool seen_transparent = false;
  for (size_t i = 0; i < count; ++i) {
    const uint8_t a = rgba[i * 4 + 3];
    if (a < 255) seen_transparent = true;
    if (a > 0) seen_opaque = true;
    if (seen_transparent && seen_opaque) return true;
  }
  return false;
}

// Foliage/grass/decal sheets often store mipmaps (so callers pass wrap=true)
// yet have opaque stalks along the bottom edge and empty transparency at the
// top edge. Wrapping across opposite edges with mismatched alpha bleeds bottom
// stalks onto row 0; clamp instead when opposite edges don't seamlessly tile.
bool EffectiveWrapForAlpha(const uint8_t* rgba, uint32_t w, uint32_t h,
                           bool requested_wrap, bool has_alpha) {
  if (!requested_wrap || !has_alpha || w < 2 || h < 2) {
    return requested_wrap;
  }
  uint64_t diff_tb = 0;
  for (uint32_t x = 0; x < w; ++x) {
    int a_top = rgba[(size_t(x)) * 4 + 3];
    int a_bot = rgba[(size_t(h - 1) * w + x) * 4 + 3];
    diff_tb += uint64_t(std::abs(a_top - a_bot));
  }
  if (diff_tb > uint64_t(w) * 16u) return false;
  uint64_t diff_lr = 0;
  for (uint32_t y = 0; y < h; ++y) {
    int a_l = rgba[(size_t(y) * w) * 4 + 3];
    int a_r = rgba[(size_t(y) * w + (w - 1)) * 4 + 3];
    diff_lr += uint64_t(std::abs(a_l - a_r));
  }
  if (diff_lr > uint64_t(h) * 16u) return false;
  return true;
}

void BleedTransparentRgbCpu(const uint8_t* rgba_in, uint32_t w, uint32_t h,
                            bool wrap, std::vector<uint8_t>& out_rgba) {
  const size_t total = size_t(w) * h * 4;
  out_rgba.assign(rgba_in, rgba_in + total);
  auto resolve = [&](int coord, int limit) -> uint32_t {
    if (wrap) {
      int r = coord % limit;
      return uint32_t(r < 0 ? r + limit : r);
    }
    return uint32_t(std::clamp(coord, 0, limit - 1));
  };
  for (uint32_t y = 0; y < h; ++y) {
    for (uint32_t x = 0; x < w; ++x) {
      const size_t idx = (size_t(y) * w + x) * 4;
      if (rgba_in[idx + 3] >= 4) continue;
      float r = 0.0f, g = 0.0f, b = 0.0f, wsum = 0.0f;
      for (int rad = 1; rad <= 2; ++rad) {
        for (int dy = -rad; dy <= rad; ++dy) {
          const uint32_t ny = resolve(int(y) + dy, int(h));
          for (int dx = -rad; dx <= rad; ++dx) {
            if (rad == 2 && std::abs(dx) < 2 && std::abs(dy) < 2) continue;
            const uint32_t nx = resolve(int(x) + dx, int(w));
            const uint8_t* n = &rgba_in[(size_t(ny) * w + nx) * 4];
            if (n[3] >= 4) {
              const float wt = float(n[3]) / float(dx * dx + dy * dy);
              r += float(n[0]) * wt;
              g += float(n[1]) * wt;
              b += float(n[2]) * wt;
              wsum += wt;
            }
          }
        }
        if (wsum > 1e-3f) break;
      }
      if (wsum > 1e-3f) {
        out_rgba[idx + 0] = uint8_t(std::clamp(std::lround(r / wsum), 0l, 255l));
        out_rgba[idx + 1] = uint8_t(std::clamp(std::lround(g / wsum), 0l, 255l));
        out_rgba[idx + 2] = uint8_t(std::clamp(std::lround(b / wsum), 0l, 255l));
      }
    }
  }
}

void UpscaleAlphaBilinearCpu(const uint8_t* rgba_in, uint32_t w, uint32_t h,
                             bool wrap, uint8_t* rgba_out) {
  const uint32_t dw = w * 2;
  const uint32_t dh = h * 2;
  auto resolve = [&](int coord, int limit) -> uint32_t {
    if (wrap) {
      int r = coord % limit;
      return uint32_t(r < 0 ? r + limit : r);
    }
    return uint32_t(std::clamp(coord, 0, limit - 1));
  };
  for (uint32_t y = 0; y < dh; ++y) {
    float sy = (float(y) + 0.5f) * 0.5f - 0.5f;
    int y0 = int(std::floor(sy));
    float fy = sy - float(y0);
    uint32_t ry0 = resolve(y0, int(h));
    uint32_t ry1 = resolve(y0 + 1, int(h));
    for (uint32_t x = 0; x < dw; ++x) {
      float sx = (float(x) + 0.5f) * 0.5f - 0.5f;
      int x0 = int(std::floor(sx));
      float fx = sx - float(x0);
      uint32_t rx0 = resolve(x0, int(w));
      uint32_t rx1 = resolve(x0 + 1, int(w));
      float a00 = float(rgba_in[(size_t(ry0) * w + rx0) * 4 + 3]);
      float a10 = float(rgba_in[(size_t(ry0) * w + rx1) * 4 + 3]);
      float a01 = float(rgba_in[(size_t(ry1) * w + rx0) * 4 + 3]);
      float a11 = float(rgba_in[(size_t(ry1) * w + rx1) * 4 + 3]);
      float a = (a00 * (1.0f - fx) + a10 * fx) * (1.0f - fy) +
                (a01 * (1.0f - fx) + a11 * fx) * fy;
      rgba_out[(size_t(y) * dw + x) * 4 + 3] =
          uint8_t(std::clamp(std::lround(a), 0l, 255l));
    }
  }
}

void StbiVectorWriter(void* context, void* data, int size) {
  auto* out = static_cast<std::vector<uint8_t>*>(context);
  const auto* bytes = static_cast<const uint8_t*>(data);
  out->insert(out->end(), bytes, bytes + size);
}

// The CoreML models to try, in order.
std::vector<std::filesystem::path> ModelCandidates(
    const std::filesystem::path& explicit_path) {
  @autoreleasepool {
    std::vector<std::filesystem::path> candidates;
    if (!explicit_path.empty()) {
      candidates.push_back(explicit_path);
    }
    // Auto-discover one-click installed models in ~/Library/Application
    // Support/macXenos/models.
    const auto models_dir = TextureUpscaler::DefaultModelsRoot();
    if (!models_dir.empty()) {
      candidates.push_back(models_dir / "PiperSR_2x.mlmodelc");
      candidates.push_back(models_dir / "2xLiveActionV1_SPAN.mlmodelc");
      candidates.push_back(models_dir / "RealPLKSR_2x.mlmodelc");
      candidates.push_back(models_dir / "RealPLKSR_4x.mlmodelc");
      candidates.push_back(models_dir / "4xNomos2_otf_esrgan.mlmodelc");
      candidates.push_back(models_dir / "4xNomos2_hq_dat2.mlmodelc");
      std::error_code ec;
      std::filesystem::directory_iterator it(models_dir, ec), end;
      for (; !ec && it != end; it.increment(ec)) {
        const auto ext = it->path().extension().string();
        if (ext == ".mlmodelc" || ext == ".mlpackage" || ext == ".mlmodel") {
          candidates.push_back(it->path());
        }
      }
    }
    if (NSURL* res = [[NSBundle mainBundle] resourceURL]) {
      std::filesystem::path res_dir(res.fileSystemRepresentation);
      candidates.push_back(res_dir / "PiperSR_2x.mlmodelc");
      candidates.push_back(res_dir / "RealESRGAN_x2plus.mlmodelc");
      candidates.push_back(res_dir / "RealESRGAN_x2plus.mlpackage");
      candidates.push_back(res_dir / "TextureUpscaler2x.mlmodelc");
      candidates.push_back(res_dir / "TextureUpscaler2x.mlpackage");
    }
    return candidates;
  }
}

}  // namespace

struct TextureUpscaler::Impl {
  std::mutex mutex;
  id<MTLDevice> device = nil;
  id<MTLCommandQueue> queue = nil;
  id<MTLComputePipelineState> alpha_bleed_pso = nil;
  id<MTLComputePipelineState> pack_pad_pso = nil;
  id<MTLComputePipelineState> lanczos_pso = nil;
  id<MTLComputePipelineState> rcas_pso = nil;
  id<MTLComputePipelineState> alpha_merge_pso = nil;

  bool metalfx_supported = false;
  // Cache MetalFX scalers by (w << 16 | h) to avoid per-texture recreation.
  std::unordered_map<uint64_t, id<MTLFXSpatialScaler>> metalfx_cache;

  // Optional native CoreML 2x model (loaded from .mlmodelc / .mlpackage).
  MLModel* coreml_model = nil;
  NSString* coreml_input_name = nil;
  NSString* coreml_output_name = nil;
  bool coreml_input_is_image = false;
  MLMultiArrayDataType coreml_input_dtype = MLMultiArrayDataTypeFloat32;
  uint32_t coreml_fixed_w = 0;
  uint32_t coreml_fixed_h = 0;

  ~Impl() {
    metalfx_cache.clear();
    coreml_model = nil;
    alpha_bleed_pso = nil;
    pack_pad_pso = nil;
    lanczos_pso = nil;
    rcas_pso = nil;
    alpha_merge_pso = nil;
    queue = nil;
    device = nil;
  }

  id<MTLTexture> MakeTexture(uint32_t w, uint32_t h, MTLTextureUsage usage,
                             MTLStorageMode storage = MTLStorageModeShared) {
    MTLTextureDescriptor* desc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:w
                                                          height:h
                                                       mipmapped:NO];
    desc.storageMode = storage;
    desc.usage = usage;
    return [device newTextureWithDescriptor:desc];
  }

  void Dispatch2D(id<MTLComputeCommandEncoder> enc,
                  id<MTLComputePipelineState> pso, uint32_t w, uint32_t h) {
    [enc setComputePipelineState:pso];
    MTLSize tg = MTLSizeMake(16, 16, 1);
    MTLSize grid = MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1);
    [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
  }

  static MLComputeUnits ComputeUnitsForModel(
      const std::filesystem::path& model_path) {
    // Allow an explicit sidecar file next to or inside the model directory.
    for (const auto& marker : {model_path / "compute_units.txt",
                               model_path.parent_path() /
                                   (model_path.stem().string() + ".compute_units")}) {
      std::ifstream in(marker);
      if (in) {
        std::string val;
        if (in >> val) {
          std::string lower;
          for (unsigned char c : val) lower.push_back(char(std::tolower(c)));
          if (lower == "cpu_and_gpu" || lower == "cpuandgpu") {
            return MLComputeUnitsCPUAndGPU;
          }
          if (lower == "cpu_and_ne" || lower == "cpuandne" ||
              lower == "cpu_and_neural_engine" ||
              lower == "cpuandneuralengine") {
            if (@available(macOS 13.0, *)) {
              return MLComputeUnitsCPUAndNeuralEngine;
            }
            return MLComputeUnitsAll;
          }
          if (lower == "cpu_only" || lower == "cpuonly") {
            return MLComputeUnitsCPUOnly;
          }
          if (lower == "all") {
            return MLComputeUnitsAll;
          }
        }
      }
    }
    // RealPLKSR, SPAN, and DAT2 CoreML checkpoints explicitly require CPU+GPU
    // (Neural Engine FP16 accumulation loses accuracy on those graphs).
    std::string lower;
    for (unsigned char c : model_path.filename().string()) {
      lower.push_back(char(std::tolower(c)));
    }
    if (lower.find("realplksr") != std::string::npos ||
        lower.find("span") != std::string::npos ||
        lower.find("dat2") != std::string::npos) {
      return MLComputeUnitsCPUAndGPU;
    }
    if (lower.find("nomos2") != std::string::npos) {
      if (@available(macOS 13.0, *)) {
        return MLComputeUnitsCPUAndNeuralEngine;
      }
    }
    return MLComputeUnitsAll;
  }

  std::filesystem::path model_path;

  bool LoadCoreML(const std::filesystem::path& explicit_path) {
    @autoreleasepool {
      for (const auto& candidate : ModelCandidates(explicit_path)) {
        std::error_code ec;
        if (!std::filesystem::exists(candidate, ec)) continue;
        NSURL* url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:candidate.c_str()]];
        NSURL* compiled_url = url;
        NSError* err = nil;
        if (candidate.extension() == ".mlpackage" ||
            candidate.extension() == ".mlmodel") {
          compiled_url = [MLModel compileModelAtURL:url error:&err];
          if (!compiled_url || err) {
            XELOGW("TextureUpscaler: CoreML compile failed for {}: {}",
                   candidate.string(),
                   err ? err.localizedDescription.UTF8String : "unknown");
            continue;
          }
        }
        MLModelConfiguration* cfg = [[MLModelConfiguration alloc] init];
        cfg.computeUnits = ComputeUnitsForModel(candidate);
        MLModel* model = [MLModel modelWithContentsOfURL:compiled_url
                                           configuration:cfg
                                                   error:&err];
        if (!model || err) {
          XELOGW("TextureUpscaler: CoreML load failed for {}: {}",
                 candidate.string(),
                 err ? err.localizedDescription.UTF8String : "unknown");
          continue;
        }
        NSDictionary<NSString*, MLFeatureDescription*>* inputs =
            model.modelDescription.inputDescriptionsByName;
        NSDictionary<NSString*, MLFeatureDescription*>* outputs =
            model.modelDescription.outputDescriptionsByName;
        if (inputs.count == 0 || outputs.count == 0) continue;

        NSString* in_name = inputs.allKeys.firstObject;
        NSString* out_name = outputs.allKeys.firstObject;
        MLFeatureDescription* in_desc = inputs[in_name];
        MLFeatureDescription* out_desc = outputs[out_name];
        const bool in_img = (in_desc.type == MLFeatureTypeImage);
        const bool out_img = (out_desc.type == MLFeatureTypeImage);
        if (!in_img && in_desc.type != MLFeatureTypeMultiArray) continue;
        if (!out_img && out_desc.type != MLFeatureTypeMultiArray) continue;

        uint32_t fw = 0, fh = 0;
        MLMultiArrayDataType in_dtype = MLMultiArrayDataTypeFloat32;
        if (in_img && in_desc.imageConstraint) {
          fw = uint32_t(in_desc.imageConstraint.pixelsWide);
          fh = uint32_t(in_desc.imageConstraint.pixelsHigh);
        } else if (!in_img && in_desc.multiArrayConstraint &&
                   in_desc.multiArrayConstraint.shape.count == 4) {
          // [1, 3, H, W]
          fh = uint32_t(in_desc.multiArrayConstraint.shape[2].unsignedIntValue);
          fw = uint32_t(in_desc.multiArrayConstraint.shape[3].unsignedIntValue);
          if (in_desc.multiArrayConstraint.dataType == MLMultiArrayDataTypeFloat16) {
            in_dtype = MLMultiArrayDataTypeFloat16;
          }
        }

        coreml_model = model;
        model_path = candidate;
        coreml_input_name = in_name;
        coreml_output_name = out_name;
        coreml_input_is_image = in_img;
        coreml_input_dtype = in_dtype;
        coreml_fixed_w = fw;
        coreml_fixed_h = fh;
        XELOGI("TextureUpscaler: loaded native CoreML model {} (in={} {}, out={} {}, fixed={}x{}, units={})",
               candidate.string(), in_name.UTF8String,
               in_img ? "image" : "multiarray", out_name.UTF8String,
               out_img ? "image" : "multiarray", fw, fh,
               cfg.computeUnits == MLComputeUnitsCPUAndGPU ? "cpu+gpu" : "all");
        return true;
      }
    }
    return false;
  }

  bool RunSharp2x(const uint8_t* rgba_in, uint32_t w, uint32_t h, bool wrap,
                  std::vector<uint8_t>& rgba_out) {
    @autoreleasepool {
      const uint32_t dw = w * 2;
      const uint32_t dh = h * 2;
      const bool has_alpha = HasVaryingAlpha(rgba_in, w, h);
      const bool eff_wrap =
          EffectiveWrapForAlpha(rgba_in, w, h, wrap, has_alpha);
      id<MTLTexture> src = MakeTexture(w, h, MTLTextureUsageShaderRead);
      id<MTLTexture> bleed =
          has_alpha
              ? MakeTexture(w, h,
                            MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                            MTLStorageModePrivate)
              : nil;
      id<MTLTexture> mid = MakeTexture(
          dw, dh, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
          MTLStorageModePrivate);
      id<MTLTexture> dst = MakeTexture(dw, dh, MTLTextureUsageShaderWrite);
      if (!src || (has_alpha && !bleed) || !mid || !dst) return false;

      [src replaceRegion:MTLRegionMake2D(0, 0, w, h)
             mipmapLevel:0
               withBytes:rgba_in
             bytesPerRow:size_t(w) * 4];

      UpscaleParams params{w, h, dw, dh, eff_wrap ? 1u : 0u, 0.85f, 0u,
                           has_alpha ? 1u : 0u};
      id<MTLCommandBuffer> cb = [queue commandBuffer];
      if (!cb) return false;

      id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
      id<MTLTexture> upsample_src = src;
      if (has_alpha) {
        [enc setTexture:src atIndex:0];
        [enc setTexture:bleed atIndex:1];
        [enc setBytes:&params length:sizeof(params) atIndex:0];
        Dispatch2D(enc, alpha_bleed_pso, w, h);
        upsample_src = bleed;
      }

      [enc setTexture:upsample_src atIndex:0];
      [enc setTexture:mid atIndex:1];
      [enc setBytes:&params length:sizeof(params) atIndex:0];
      Dispatch2D(enc, lanczos_pso, dw, dh);

      [enc setTexture:mid atIndex:0];
      [enc setTexture:dst atIndex:1];
      [enc setBytes:&params length:sizeof(params) atIndex:0];
      Dispatch2D(enc, rcas_pso, dw, dh);
      [enc endEncoding];

      [cb commit];
      [cb waitUntilCompleted];
      if (cb.status != MTLCommandBufferStatusCompleted) return false;

      rgba_out.resize(size_t(dw) * dh * 4);
      [dst getBytes:rgba_out.data()
          bytesPerRow:size_t(dw) * 4
           fromRegion:MTLRegionMake2D(0, 0, dw, dh)
          mipmapLevel:0];
      return true;
    }
  }

  bool RunMetalFX2x(const uint8_t* rgba_in, uint32_t w, uint32_t h, bool wrap,
                    std::vector<uint8_t>& rgba_out) {
    if (!metalfx_supported) {
      return RunSharp2x(rgba_in, w, h, wrap, rgba_out);
    }
    if (@available(macOS 13.0, *)) {
      @autoreleasepool {
        const uint32_t dw = w * 2;
        const uint32_t dh = h * 2;
        const bool has_alpha = HasVaryingAlpha(rgba_in, w, h);
        const bool eff_wrap =
            EffectiveWrapForAlpha(rgba_in, w, h, wrap, has_alpha);
        // Pad input by 4 px on each side when tiling wrap is active so seams
        // never appear at texture borders.
        const uint32_t pad = eff_wrap ? 4u : 0u;
        const uint32_t pw = w + pad * 2;
        const uint32_t ph = h + pad * 2;
        const uint32_t pdw = pw * 2;
        const uint32_t pdh = ph * 2;

        const uint64_t key = (uint64_t(pw) << 32) | uint64_t(ph);
        id<MTLFXSpatialScaler> scaler = nil;
        if (auto it = metalfx_cache.find(key); it != metalfx_cache.end()) {
          scaler = it->second;
        } else {
          MTLFXSpatialScalerDescriptor* desc =
              [[MTLFXSpatialScalerDescriptor alloc] init];
          desc.inputWidth = pw;
          desc.inputHeight = ph;
          desc.outputWidth = pdw;
          desc.outputHeight = pdh;
          desc.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
          desc.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
          desc.colorProcessingMode =
              MTLFXSpatialScalerColorProcessingModePerceptual;
          scaler = [desc newSpatialScalerWithDevice:device];
          if (!scaler) {
            return RunSharp2x(rgba_in, w, h, wrap, rgba_out);
          }
          if (metalfx_cache.size() >= 32) metalfx_cache.clear();
          metalfx_cache.emplace(key, scaler);
        }

        id<MTLTexture> src_orig =
            MakeTexture(w, h, MTLTextureUsageShaderRead);
        id<MTLTexture> bleed =
            has_alpha
                ? MakeTexture(w, h,
                              MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite,
                              MTLStorageModePrivate)
                : nil;
        const MTLTextureUsage pad_usage =
            MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite |
            scaler.colorTextureUsage;
        id<MTLTexture> src_rgb_pad =
            MakeTexture(pw, ph, pad_usage, MTLStorageModePrivate);
        id<MTLTexture> src_alpha_pad =
            has_alpha ? MakeTexture(pw, ph, pad_usage, MTLStorageModePrivate)
                      : nil;
        const MTLTextureUsage fx_usage =
            MTLTextureUsageShaderRead | scaler.outputTextureUsage;
        id<MTLTexture> fx_rgb_out =
            MakeTexture(pdw, pdh, fx_usage, MTLStorageModePrivate);
        id<MTLTexture> fx_alpha_out =
            has_alpha ? MakeTexture(pdw, pdh, fx_usage, MTLStorageModePrivate)
                      : nil;
        id<MTLTexture> dst = MakeTexture(dw, dh, MTLTextureUsageShaderWrite);
        if (!src_orig || (has_alpha && (!bleed || !src_alpha_pad || !fx_alpha_out)) ||
            !src_rgb_pad || !fx_rgb_out || !dst) {
          return RunSharp2x(rgba_in, w, h, wrap, rgba_out);
        }

        [src_orig replaceRegion:MTLRegionMake2D(0, 0, w, h)
                    mipmapLevel:0
                      withBytes:rgba_in
                    bytesPerRow:size_t(w) * 4];

        id<MTLCommandBuffer> cb = [queue commandBuffer];
        if (!cb) return RunSharp2x(rgba_in, w, h, wrap, rgba_out);

        UpscaleParams params{w, h, dw, dh, eff_wrap ? 1u : 0u, 0.0f, pad,
                             has_alpha ? 1u : 0u};
        id<MTLComputeCommandEncoder> pre = [cb computeCommandEncoder];
        id<MTLTexture> pack_src = src_orig;
        if (has_alpha) {
          // Dilate opaque RGB into transparent borders so MetalFX never
          // pulls black/garbage texels into sprite/UI silhouettes.
          [pre setTexture:src_orig atIndex:0];
          [pre setTexture:bleed atIndex:1];
          [pre setBytes:&params length:sizeof(params) atIndex:0];
          Dispatch2D(pre, alpha_bleed_pso, w, h);
          pack_src = bleed;
        }
        [pre setTexture:pack_src atIndex:0];
        [pre setTexture:src_rgb_pad atIndex:1];
        [pre setTexture:(has_alpha ? src_alpha_pad : src_rgb_pad) atIndex:2];
        [pre setBytes:&params length:sizeof(params) atIndex:0];
        Dispatch2D(pre, pack_pad_pso, pw, ph);
        [pre endEncoding];

        scaler.colorTexture = src_rgb_pad;
        scaler.outputTexture = fx_rgb_out;
        scaler.inputContentWidth = pw;
        scaler.inputContentHeight = ph;
        [scaler encodeToCommandBuffer:cb];

        if (has_alpha) {
          // Run edge-directed MetalFX spatial scaling on the alpha mask too so
          // UI logos, text, and cutouts stay smooth instead of 1x stair-stepped.
          scaler.colorTexture = src_alpha_pad;
          scaler.outputTexture = fx_alpha_out;
          scaler.inputContentWidth = pw;
          scaler.inputContentHeight = ph;
          [scaler encodeToCommandBuffer:cb];
        }

        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setTexture:fx_rgb_out atIndex:0];
        [enc setTexture:(has_alpha ? fx_alpha_out : fx_rgb_out) atIndex:1];
        [enc setTexture:dst atIndex:2];
        [enc setBytes:&params length:sizeof(params) atIndex:0];
        Dispatch2D(enc, alpha_merge_pso, dw, dh);
        [enc endEncoding];

        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
          return RunSharp2x(rgba_in, w, h, wrap, rgba_out);
        }

        rgba_out.resize(size_t(dw) * dh * 4);
        [dst getBytes:rgba_out.data()
            bytesPerRow:size_t(dw) * 4
             fromRegion:MTLRegionMake2D(0, 0, dw, dh)
            mipmapLevel:0];
        return true;
      }
    }
    return RunSharp2x(rgba_in, w, h, wrap, rgba_out);
  }

  bool UpscaleAlphaEdgeAwareGpu(const uint8_t* rgba_in, uint32_t w, uint32_t h,
                                bool wrap, uint8_t* rgba_out) {
    // Pack alpha as grayscale RGB and reuse MetalFX (or Sharp Lanczos+RCAS) so
    // CoreML-upscaled UI/sprite textures get crisp anti-aliased alpha edges too.
    std::vector<uint8_t> alpha_rgb(size_t(w) * h * 4, 255);
    const size_t n = size_t(w) * h;
    for (size_t i = 0; i < n; ++i) {
      const uint8_t a = rgba_in[i * 4 + 3];
      alpha_rgb[i * 4 + 0] = a;
      alpha_rgb[i * 4 + 1] = a;
      alpha_rgb[i * 4 + 2] = a;
    }
    std::vector<uint8_t> alpha_up;
    const bool ok = metalfx_supported
                        ? RunMetalFX2x(alpha_rgb.data(), w, h, wrap, alpha_up)
                        : RunSharp2x(alpha_rgb.data(), w, h, wrap, alpha_up);
    if (!ok || alpha_up.size() != size_t(w) * 2 * h * 2 * 4) {
      return false;
    }
    const size_t dn = size_t(w) * 2 * h * 2;
    for (size_t i = 0; i < dn; ++i) {
      rgba_out[i * 4 + 3] = alpha_up[i * 4 + 0];
    }
    return true;
  }

  bool RunCoreMLTileMultiArray(const uint8_t* patch_rgb, uint32_t pw,
                               uint32_t ph, std::vector<uint8_t>& out_rgb) {
    NSError* err = nil;
    NSArray<NSNumber*>* shape = @[ @1, @3, @(ph), @(pw) ];
    MLMultiArray* input_arr =
        [[MLMultiArray alloc] initWithShape:shape
                                   dataType:coreml_input_dtype
                                      error:&err];
    if (!input_arr || err) return false;
    const size_t in_sc = input_arr.strides[1].unsignedLongValue;
    const size_t in_sy = input_arr.strides[2].unsignedLongValue;
    const size_t in_sx = input_arr.strides[3].unsignedLongValue;
    if (coreml_input_dtype == MLMultiArrayDataTypeFloat16) {
      __fp16* dst = static_cast<__fp16*>(input_arr.dataPointer);
      for (uint32_t y = 0; y < ph; ++y) {
        for (uint32_t x = 0; x < pw; ++x) {
          const size_t si = (size_t(y) * pw + x) * 3;
          const size_t base = size_t(y) * in_sy + size_t(x) * in_sx;
          dst[base] = __fp16(float(patch_rgb[si + 0]) * (1.0f / 255.0f));
          dst[in_sc + base] = __fp16(float(patch_rgb[si + 1]) * (1.0f / 255.0f));
          dst[in_sc * 2 + base] = __fp16(float(patch_rgb[si + 2]) * (1.0f / 255.0f));
        }
      }
    } else {
      float* dst = static_cast<float*>(input_arr.dataPointer);
      for (uint32_t y = 0; y < ph; ++y) {
        for (uint32_t x = 0; x < pw; ++x) {
          const size_t si = (size_t(y) * pw + x) * 3;
          const size_t base = size_t(y) * in_sy + size_t(x) * in_sx;
          dst[base] = float(patch_rgb[si + 0]) * (1.0f / 255.0f);
          dst[in_sc + base] = float(patch_rgb[si + 1]) * (1.0f / 255.0f);
          dst[in_sc * 2 + base] = float(patch_rgb[si + 2]) * (1.0f / 255.0f);
        }
      }
    }
    MLDictionaryFeatureProvider* provider = [[MLDictionaryFeatureProvider alloc]
        initWithDictionary:@{coreml_input_name : input_arr}
                     error:&err];
    if (!provider || err) return false;
    id<MLFeatureProvider> result =
        [coreml_model predictionFromFeatures:provider error:&err];
    if (!result || err) return false;
    MLMultiArray* out_arr =
        [result featureValueForName:coreml_output_name].multiArrayValue;
    if (!out_arr || out_arr.shape.count != 4) return false;
    const uint32_t oh = out_arr.shape[2].unsignedIntValue;
    const uint32_t ow = out_arr.shape[3].unsignedIntValue;
    const uint32_t scale =
        (ow == pw * 2 && oh == ph * 2)
            ? 2u
            : ((ow == pw * 4 && oh == ph * 4) ? 4u : 0u);
    if (!scale) return false;
    const size_t out_sc = out_arr.strides[1].unsignedLongValue;
    const size_t out_sy = out_arr.strides[2].unsignedLongValue;
    const size_t out_sx = out_arr.strides[3].unsignedLongValue;
    const uint32_t rw = pw * 2;
    const uint32_t rh = ph * 2;
    out_rgb.resize(size_t(rw) * rh * 3);
    auto read_channel = [&](const auto* src_ptr, uint32_t y, uint32_t x,
                            int c) -> float {
      if (scale == 2u) {
        return std::clamp(
            float(src_ptr[size_t(c) * out_sc + size_t(y) * out_sy +
                          size_t(x) * out_sx]),
            0.0f, 1.0f);
      }
      // 4x->2x supersampled area average (2x2 box in 4x space).
      const uint32_t sy0 = y * 2u;
      const uint32_t sx0 = x * 2u;
      const size_t c_off = size_t(c) * out_sc;
      const float v00 = std::clamp(
          float(src_ptr[c_off + size_t(sy0) * out_sy + size_t(sx0) * out_sx]),
          0.0f, 1.0f);
      const float v10 = std::clamp(
          float(src_ptr[c_off + size_t(sy0) * out_sy +
                        size_t(sx0 + 1u) * out_sx]),
          0.0f, 1.0f);
      const float v01 = std::clamp(
          float(src_ptr[c_off + size_t(sy0 + 1u) * out_sy +
                        size_t(sx0) * out_sx]),
          0.0f, 1.0f);
      const float v11 = std::clamp(
          float(src_ptr[c_off + size_t(sy0 + 1u) * out_sy +
                        size_t(sx0 + 1u) * out_sx]),
          0.0f, 1.0f);
      return 0.25f * (v00 + v10 + v01 + v11);
    };
    if (out_arr.dataType == MLMultiArrayDataTypeFloat32) {
      const float* src = static_cast<const float*>(out_arr.dataPointer);
      for (uint32_t y = 0; y < rh; ++y) {
        for (uint32_t x = 0; x < rw; ++x) {
          const size_t di = (size_t(y) * rw + x) * 3;
          for (int c = 0; c < 3; ++c) {
            out_rgb[di + c] =
                uint8_t(std::lround(read_channel(src, y, x, c) * 255.0f));
          }
        }
      }
    } else if (out_arr.dataType == MLMultiArrayDataTypeFloat16) {
      const __fp16* src = static_cast<const __fp16*>(out_arr.dataPointer);
      for (uint32_t y = 0; y < rh; ++y) {
        for (uint32_t x = 0; x < rw; ++x) {
          const size_t di = (size_t(y) * rw + x) * 3;
          for (int c = 0; c < 3; ++c) {
            out_rgb[di + c] =
                uint8_t(std::lround(read_channel(src, y, x, c) * 255.0f));
          }
        }
      }
    } else {
      return false;
    }
    return true;
  }

  bool RunCoreMLTileImage(const uint8_t* patch_rgb, uint32_t pw, uint32_t ph,
                          std::vector<uint8_t>& out_rgb) {
    CVPixelBufferRef pb = nullptr;
    NSDictionary* attrs = @{
      (id)kCVPixelBufferCGImageCompatibilityKey : @YES,
      (id)kCVPixelBufferCGBitmapContextCompatibilityKey : @YES,
      (id)kCVPixelBufferMetalCompatibilityKey : @YES,
    };
    if (CVPixelBufferCreate(kCFAllocatorDefault, pw, ph,
                            kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess ||
        !pb) {
      return false;
    }
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t* base = static_cast<uint8_t*>(CVPixelBufferGetBaseAddress(pb));
    size_t stride = CVPixelBufferGetBytesPerRow(pb);
    for (uint32_t y = 0; y < ph; ++y) {
      uint8_t* row = base + y * stride;
      for (uint32_t x = 0; x < pw; ++x) {
        size_t i = (size_t(y) * pw + x) * 3;
        row[x * 4 + 0] = patch_rgb[i + 2];  // B
        row[x * 4 + 1] = patch_rgb[i + 1];  // G
        row[x * 4 + 2] = patch_rgb[i + 0];  // R
        row[x * 4 + 3] = 255;
      }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);

    NSError* err = nil;
    MLFeatureValue* fv = [MLFeatureValue featureValueWithPixelBuffer:pb];
    MLDictionaryFeatureProvider* provider = [[MLDictionaryFeatureProvider alloc]
        initWithDictionary:@{coreml_input_name : fv}
                     error:&err];
    id<MLFeatureProvider> result =
        (provider && !err)
            ? [coreml_model predictionFromFeatures:provider error:&err]
            : nil;
    CVPixelBufferRelease(pb);
    if (!result || err) return false;

    CVPixelBufferRef out_pb =
        [result featureValueForName:coreml_output_name].imageBufferValue;
    if (!out_pb) return false;
    const uint32_t ow = uint32_t(CVPixelBufferGetWidth(out_pb));
    const uint32_t oh = uint32_t(CVPixelBufferGetHeight(out_pb));
    const uint32_t scale =
        (ow == pw * 2 && oh == ph * 2)
            ? 2u
            : ((ow == pw * 4 && oh == ph * 4) ? 4u : 0u);
    if (!scale) return false;

    const OSType fmt = CVPixelBufferGetPixelFormatType(out_pb);
    int r_idx = 2, g_idx = 1, b_idx = 0;  // kCVPixelFormatType_32BGRA
    if (fmt == kCVPixelFormatType_32ARGB) {
      r_idx = 1; g_idx = 2; b_idx = 3;
    } else if (fmt == kCVPixelFormatType_32RGBA) {
      r_idx = 0; g_idx = 1; b_idx = 2;
    } else if (fmt == kCVPixelFormatType_32ABGR) {
      r_idx = 3; g_idx = 2; b_idx = 1;
    }

    const uint32_t rw = pw * 2;
    const uint32_t rh = ph * 2;
    out_rgb.resize(size_t(rw) * rh * 3);
    CVPixelBufferLockBaseAddress(out_pb, kCVPixelBufferLock_ReadOnly);
    const uint8_t* obase =
        static_cast<const uint8_t*>(CVPixelBufferGetBaseAddress(out_pb));
    size_t ostride = CVPixelBufferGetBytesPerRow(out_pb);
    if (scale == 2u) {
      for (uint32_t y = 0; y < rh; ++y) {
        const uint8_t* row = obase + y * ostride;
        for (uint32_t x = 0; x < rw; ++x) {
          size_t i = (size_t(y) * rw + x) * 3;
          out_rgb[i + 0] = row[x * 4 + r_idx];
          out_rgb[i + 1] = row[x * 4 + g_idx];
          out_rgb[i + 2] = row[x * 4 + b_idx];
        }
      }
    } else {
      for (uint32_t y = 0; y < rh; ++y) {
        const uint8_t* row0 = obase + size_t(y * 2u) * ostride;
        const uint8_t* row1 = obase + size_t(y * 2u + 1u) * ostride;
        for (uint32_t x = 0; x < rw; ++x) {
          const size_t x0 = size_t(x * 2u) * 4u;
          const size_t x1 = size_t(x * 2u + 1u) * 4u;
          const size_t i = (size_t(y) * rw + x) * 3u;
          out_rgb[i + 0] = uint8_t((uint32_t(row0[x0 + r_idx]) + row0[x1 + r_idx] +
                                    row1[x0 + r_idx] + row1[x1 + r_idx] + 2u) >>
                                   2u);
          out_rgb[i + 1] = uint8_t((uint32_t(row0[x0 + g_idx]) + row0[x1 + g_idx] +
                                    row1[x0 + g_idx] + row1[x1 + g_idx] + 2u) >>
                                   2u);
          out_rgb[i + 2] = uint8_t((uint32_t(row0[x0 + b_idx]) + row0[x1 + b_idx] +
                                    row1[x0 + b_idx] + row1[x1 + b_idx] + 2u) >>
                                   2u);
        }
      }
    }
    CVPixelBufferUnlockBaseAddress(out_pb, kCVPixelBufferLock_ReadOnly);
    return true;
  }

  bool RunCoreML2x(const uint8_t* rgba_in, uint32_t w, uint32_t h, bool wrap,
                   std::vector<uint8_t>& rgba_out) {
    if (!coreml_model) {
      return RunMetalFX2x(rgba_in, w, h, wrap, rgba_out);
    }
    @autoreleasepool {
      const uint32_t dw = w * 2;
      const uint32_t dh = h * 2;
      const bool has_alpha = HasVaryingAlpha(rgba_in, w, h);
      const bool eff_wrap =
          EffectiveWrapForAlpha(rgba_in, w, h, wrap, has_alpha);
      const uint32_t pad = (coreml_fixed_w >= 256 && coreml_fixed_h >= 256) ? 16u : 8u;
      // Match fixed model input shape if the CoreML model is static-shaped;
      // otherwise tile at 128x128 (or smaller) with overlap padding.
      const uint32_t tile_w =
          (coreml_fixed_w > pad * 2) ? (coreml_fixed_w - pad * 2) : 128u;
      const uint32_t tile_h =
          (coreml_fixed_h > pad * 2) ? (coreml_fixed_h - pad * 2) : 128u;

      auto resolve = [&](int coord, int limit) -> uint32_t {
        if (eff_wrap) {
          int r = coord % limit;
          return uint32_t(r < 0 ? r + limit : r);
        }
        return uint32_t(std::clamp(coord, 0, limit - 1));
      };

      std::vector<uint8_t> bled_rgba;
      const uint8_t* rgb_src = rgba_in;
      if (has_alpha) {
        BleedTransparentRgbCpu(rgba_in, w, h, eff_wrap, bled_rgba);
        rgb_src = bled_rgba.data();
      }

      rgba_out.assign(size_t(dw) * dh * 4, 255);
      std::vector<uint8_t> patch_rgb;
      std::vector<uint8_t> out_rgb;

      for (uint32_t ty = 0; ty < h; ty += tile_h) {
        for (uint32_t tx = 0; tx < w; tx += tile_w) {
          const uint32_t tw = std::min(tile_w, w - tx);
          const uint32_t th = std::min(tile_h, h - ty);
          const uint32_t pw = (coreml_fixed_w > pad * 2) ? coreml_fixed_w
                                                         : (tw + pad * 2);
          const uint32_t ph = (coreml_fixed_h > pad * 2) ? coreml_fixed_h
                                                         : (th + pad * 2);
          patch_rgb.resize(size_t(pw) * ph * 3);
          for (uint32_t y = 0; y < ph; ++y) {
            uint32_t sy = resolve(int(ty) + int(y) - int(pad), int(h));
            for (uint32_t x = 0; x < pw; ++x) {
              uint32_t sx = resolve(int(tx) + int(x) - int(pad), int(w));
              const uint8_t* src = &rgb_src[(size_t(sy) * w + sx) * 4];
              uint8_t* dst = &patch_rgb[(size_t(y) * pw + x) * 3];
              dst[0] = src[0];
              dst[1] = src[1];
              dst[2] = src[2];
            }
          }
          bool ok = coreml_input_is_image
                        ? RunCoreMLTileImage(patch_rgb.data(), pw, ph, out_rgb)
                        : RunCoreMLTileMultiArray(patch_rgb.data(), pw, ph,
                                                  out_rgb);
          if (!ok) {
            XELOGW("TextureUpscaler: CoreML inference failed on {}x{} tile; falling back to MetalFX",
                   pw, ph);
            return RunMetalFX2x(rgba_in, w, h, wrap, rgba_out);
          }
          const uint32_t ow = pw * 2;
          for (uint32_t y = 0; y < th * 2; ++y) {
            for (uint32_t x = 0; x < tw * 2; ++x) {
              const uint8_t* src =
                  &out_rgb[(size_t(y + pad * 2) * ow + (x + pad * 2)) * 3];
              uint8_t* dst =
                  &rgba_out[(size_t(ty * 2 + y) * dw + (tx * 2 + x)) * 4];
              dst[0] = src[0];
              dst[1] = src[1];
              dst[2] = src[2];
            }
          }
        }
      }
      if (has_alpha &&
          !UpscaleAlphaEdgeAwareGpu(rgba_in, w, h, eff_wrap, rgba_out.data())) {
        UpscaleAlphaBilinearCpu(rgba_in, w, h, eff_wrap, rgba_out.data());
      }
      return true;
    }
  }
};

TextureUpscaler::TextureUpscaler() : impl_(std::make_unique<Impl>()) {}
TextureUpscaler::~TextureUpscaler() = default;

UpscalerFilter TextureUpscaler::ParseFilter(const std::string& name) {
  std::string lower;
  lower.reserve(name.size());
  for (unsigned char c : name) {
    lower.push_back(static_cast<char>(std::tolower(c)));
  }
  if (lower == "sharp-2x" || lower == "sharp") return UpscalerFilter::kSharp2x;
  if (lower == "metalfx-2x" || lower == "metalfx") {
    return UpscalerFilter::kMetalFX2x;
  }
  if (lower == "coreml-2x" || lower == "coreml" || lower == "realesrgan-2x") {
    return UpscalerFilter::kCoreML2x;
  }
  return UpscalerFilter::kNone;
}

std::string TextureUpscaler::CanonicalFilterName(UpscalerFilter filter) {
  switch (filter) {
    case UpscalerFilter::kSharp2x:
      return "sharp-2x";
    case UpscalerFilter::kMetalFX2x:
      return "metalfx-2x";
    case UpscalerFilter::kCoreML2x:
      return "coreml-2x";
    default:
      return "";
  }
}

std::filesystem::path TextureUpscaler::DefaultTexturePackRoot() {
  @autoreleasepool {
    NSString* home = NSHomeDirectory();
    if (!home.length) return {};
    return std::filesystem::path(home.fileSystemRepresentation) / "Library" /
           "Application Support" / "macXenos" / "textures";
  }
}

std::filesystem::path TextureUpscaler::DefaultModelsRoot() {
  @autoreleasepool {
    NSString* home = NSHomeDirectory();
    if (!home.length) return {};
    return std::filesystem::path(home.fileSystemRepresentation) / "Library" /
           "Application Support" / "macXenos" / "models";
  }
}

std::filesystem::path TextureUpscaler::EffectiveTexturePackRoot(
    const std::filesystem::path& configured) {
  return configured.empty() ? DefaultTexturePackRoot() : configured;
}

bool TextureUpscaler::Initialize(void* mtl_device,
                                 const std::filesystem::path& coreml_model_path) {
  std::lock_guard lock(impl_->mutex);
  if (impl_->queue) return true;
  @autoreleasepool {
    impl_->device = mtl_device ? (__bridge id<MTLDevice>)mtl_device
                               : MTLCreateSystemDefaultDevice();
    if (!impl_->device) {
      XELOGE("TextureUpscaler: no Metal device available");
      return false;
    }
    impl_->queue = [impl_->device newCommandQueue];
    if (!impl_->queue) {
      XELOGE("TextureUpscaler: failed to create dedicated Metal command queue");
      return false;
    }
    NSError* err = nil;
    id<MTLLibrary> lib = [impl_->device newLibraryWithSource:kUpscalerMetalSource
                                                     options:nil
                                                       error:&err];
    if (!lib || err) {
      XELOGE("TextureUpscaler: failed to compile MSL upscaler shaders: {}",
             err ? err.localizedDescription.UTF8String : "unknown");
      impl_->queue = nil;
      return false;
    }
    auto make_pso = [&](NSString* name) -> id<MTLComputePipelineState> {
      id<MTLFunction> fn = [lib newFunctionWithName:name];
      if (!fn) return nil;
      NSError* perr = nil;
      id<MTLComputePipelineState> pso =
          [impl_->device newComputePipelineStateWithFunction:fn error:&perr];
      if (!pso || perr) {
        XELOGE("TextureUpscaler: failed to build PSO {}: {}",
               name.UTF8String,
               perr ? perr.localizedDescription.UTF8String : "unknown");
      }
      return pso;
    };
    impl_->alpha_bleed_pso = make_pso(@"alpha_bleed_dilate");
    impl_->pack_pad_pso = make_pso(@"pack_padded_rgb_and_alpha");
    impl_->lanczos_pso = make_pso(@"lanczos3_2x");
    impl_->rcas_pso = make_pso(@"rcas_sharpen");
    impl_->alpha_merge_pso = make_pso(@"metalfx_alpha_merge");
    if (!impl_->alpha_bleed_pso || !impl_->pack_pad_pso || !impl_->lanczos_pso ||
        !impl_->rcas_pso || !impl_->alpha_merge_pso) {
      impl_->queue = nil;
      return false;
    }
    if (@available(macOS 13.0, *)) {
      impl_->metalfx_supported =
          [MTLFXSpatialScalerDescriptor supportsDevice:impl_->device];
    }
    impl_->LoadCoreML(coreml_model_path);
    XELOGI("TextureUpscaler: initialized on {} (sharp-2x=yes, metalfx-2x={}, coreml-2x={})",
           impl_->device.name.UTF8String,
           impl_->metalfx_supported ? "yes" : "fallback",
           impl_->coreml_model ? "yes" : "no-model");
    return true;
  }
}

bool TextureUpscaler::IsInitialized() const {
  return impl_->queue != nil;
}

bool TextureUpscaler::HasCoreMLModel() const {
  return impl_->coreml_model != nil;
}

const std::filesystem::path& TextureUpscaler::ModelPath() const {
  return impl_->model_path;
}

std::filesystem::path TextureUpscaler::ResolveModelPath(
    const std::filesystem::path& configured) {
  std::error_code ec;
  for (const auto& candidate : ModelCandidates(configured)) {
    if (std::filesystem::exists(candidate, ec)) {
      return candidate;
    }
  }
  return {};
}

bool TextureUpscaler::Upscale2x(const uint8_t* rgba_in, uint32_t width,
                                uint32_t height, bool wrap,
                                UpscalerFilter filter,
                                std::vector<uint8_t>& rgba_out) {
  if (!rgba_in || width == 0 || height == 0 || width > 2048 || height > 2048) {
    return false;
  }
  std::lock_guard lock(impl_->mutex);
  if (!impl_->queue) return false;
  switch (filter) {
    case UpscalerFilter::kSharp2x:
      return impl_->RunSharp2x(rgba_in, width, height, wrap, rgba_out);
    case UpscalerFilter::kMetalFX2x:
      return impl_->RunMetalFX2x(rgba_in, width, height, wrap, rgba_out);
    case UpscalerFilter::kCoreML2x:
      return impl_->RunCoreML2x(rgba_in, width, height, wrap, rgba_out);
    default:
      return false;
  }
}

bool TextureUpscaler::WritePngAtomic(const std::filesystem::path& path,
                                     const uint8_t* rgba, uint32_t width,
                                     uint32_t height) {
  if (!rgba || width == 0 || height == 0) return false;
  std::vector<uint8_t> encoded;
  encoded.reserve(size_t(width) * height);
  if (!stbi_write_png_to_func(StbiVectorWriter, &encoded, int(width),
                              int(height), 4, rgba, int(width * 4))) {
    return false;
  }
  std::error_code ec;
  std::filesystem::create_directories(path.parent_path(), ec);
  if (ec) return false;
  auto tmp = path;
  tmp += ".tmp";
  {
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    out.write(reinterpret_cast<const char*>(encoded.data()),
              std::streamsize(encoded.size()));
    out.close();
    if (!out) {
      std::filesystem::remove(tmp, ec);
      return false;
    }
  }
  std::filesystem::rename(tmp, path, ec);
  if (ec) {
    std::filesystem::remove(tmp, ec);
    return false;
  }
  return true;
}

}  // namespace xe::gpu::metal
