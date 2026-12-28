/**
 * Experimental offline Madden texture enhancement. BSD license; see LICENSE.
 */
#ifndef XENIA_GPU_METAL_METAL_TEXTURE_ENHANCEMENT_H_
#define XENIA_GPU_METAL_METAL_TEXTURE_ENHANCEMENT_H_
#include <algorithm>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>
#include "xenia/gpu/shader.h"
#include "xenia/gpu/xenos.h"
namespace xe::gpu::metal {
// Inspect every instruction using the constant, including queries. The host
// resource has an extra top mip; full chains require normalized derivatives.
// Base-only UI may also use unbiased constant level zero. A negative fetch
// bias is harmless with linear min/mag and a one-level enhanced resource.
// Top-mip-pinned base-map sampling also retains its original filters and bias.
// Negative fetch bias is preserved for complete normalized mip chains: the
// doubled dimensions and shifted original levels both add one to host LOD.
// Positive fetch bias and instruction bias remain excluded.
// The nearest mip level is as good as a blend of two: adding one to the LOD
// moves the rounded level by exactly one as well.
inline bool EnhancementSamplingEligible(
    xenos::ShaderType type, const std::vector<Shader::TextureBinding>& bindings,
    uint32_t fc, const xenos::xe_gpu_texture_fetch_t& f,
    bool point_snap = false) {
  const bool base_only = f.mip_min_level == 0 && f.mip_max_level == 0;
  if (type != xenos::ShaderType::kPixel || f.mip_min_level != 0) {
    return false;
  }
  bool found = false;
  for (const auto& b : bindings) {
    if (b.fetch_constant != fc) {
      continue;
    }
    found = true;
    const auto& i = b.fetch_instr;
    const auto& a = i.attributes;
    auto effective = [](xenos::TextureFilter instruction,
                        xenos::TextureFilter fetch) {
      return instruction == xenos::TextureFilter::kUseFetchConst ? fetch
                                                                 : instruction;
    };
    const auto mag = effective(a.mag_filter, f.mag_filter);
    const auto min = effective(a.min_filter, f.min_filter);
    const auto mip = effective(a.mip_filter, f.mip_filter);
    // Base-map samplers clamp to mip zero even when the source stores a full
    // chain. Retain their linear magnification / point minification behavior;
    // no texel snapping, explicit LOD or texture queries admitted.
    const bool pinned_base = mip == xenos::TextureFilter::kBaseMap;
    const bool base_filters = base_only && !point_snap &&
                              (mag == xenos::TextureFilter::kPoint ||
                               mag == xenos::TextureFilter::kLinear) &&
                              (min == xenos::TextureFilter::kPoint ||
                               min == xenos::TextureFilter::kLinear);
    if ((!base_filters && mag != xenos::TextureFilter::kLinear) ||
        (!base_filters && min != xenos::TextureFilter::kLinear &&
         !(pinned_base && min == xenos::TextureFilter::kPoint)) ||
        (!base_only && !pinned_base && mip != xenos::TextureFilter::kLinear &&
         mip != xenos::TextureFilter::kPoint) ||
        f.lod_bias > 0) {
      return false;
    }
    if (i.opcode != ucode::FetchOpcode::kTextureFetch ||
        i.dimension != xenos::FetchOpDimension::k2D ||
        a.unnormalized_coordinates || (!base_only && !a.use_computed_lod) ||
        a.use_register_lod || a.use_register_gradients || a.lod_bias != 0 ||
        a.offset_x != 0 || a.offset_y != 0 || a.offset_z != 0) {
      return false;
    }
  }
  return found;
}
inline bool EnhancementSamplingEligible(const Shader& shader, uint32_t fc,
                                        const xenos::xe_gpu_texture_fetch_t& f,
                                        bool point_snap = false) {
  return EnhancementSamplingEligible(shader.type(), shader.texture_bindings(),
                                     fc, f, point_snap);
}
// The enhanced resource adds mip 0; preserve access to the original last mip.
// The chain may stop short of 1x1; its last level stays the last.
inline uint32_t EnhancementSamplerMax(uint32_t original_max, bool enhanced) {
  return enhanced && original_max ? original_max + 1u : original_max;
}
// Two stored levels denote a base-only source plus its enhanced top.
// Keep the original in the file, but expose only the enhanced level to sampling.
inline uint32_t EnhancementResidentLevels(uint32_t stored_levels) {
  return stored_levels == 2 ? 1 : stored_levels;
}
class TextureEnhancement {
 public:
  TextureEnhancement();
  ~TextureEnhancement();
  void SetTitle(uint32_t title, const std::string& title_name = {});
  bool Candidate(const xenos::xe_gpu_texture_fetch_t& fetch, bool signed_view) const;
  // CPU-authored Shared texture only; compressed bytes never require GPU waits.
  void Observe(uint32_t slot, const xenos::xe_gpu_texture_fetch_t& fetch,
               void* texture);
  void ForgetSlot(uint32_t slot);
  bool HasReplacement(uint32_t original_slot) const;
  void NoteSamplingRejected(uint32_t slot,
                            const xenos::xe_gpu_texture_fetch_t& fetch);
  // Takes over a published slot and its retained texture that no new draw will
  // use; frames in flight may still.
  void SetRetire(std::function<void(uint32_t slot, void* texture)> retire);
  uint32_t Select(uint32_t original, const xenos::xe_gpu_texture_fetch_t& fetch,
                  void* device, const std::function<uint32_t(void*)>& publish,
                  std::vector<void*>& active, bool base_only = false);
  void AppendTextures(std::vector<void*>& out) const;
  // Caller must have quiesced the GPU, just as MetalTextureCache::ClearCache.
  void Clear(const std::function<void(uint32_t)>& release_slot,
             const std::function<void(void*)>& release_texture = {});
 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};
}
#endif
