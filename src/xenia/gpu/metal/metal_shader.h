/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_SHADER_H_
#define XENIA_GPU_METAL_METAL_SHADER_H_

#include <atomic>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <vector>

#include "third_party/xxhash/xxhash.h"
#include "xenia/gpu/dxbc_shader.h"
#include "xenia/gpu/xenos.h"

namespace xe {
namespace gpu {
namespace metal {

// A guest shader on the Metal backend. Reuses the DXBC front half (the Xbox-360
// microcode -> DXBC translator lives in DxbcShader), then each translation adds
// the DXIL -> metallib -> MTLFunction back half via the Metal Shader Converter
// chain. Mirrors D3D12Shader/DxbcShader; the ObjC Metal objects are opaque
// pointers so this header stays plain C++.
class MetalShader : public DxbcShader {
 public:
  class MetalTranslation : public DxbcTranslation {
   public:
    MetalTranslation(MetalShader& shader, uint64_t modification)
        : DxbcTranslation(shader, modification) {}
    ~MetalTranslation();

    // id<MTLLibrary> / id<MTLFunction>, retained; set once the metallib has been
    // produced and loaded onto the device.
    void* metal_library() const { return metal_library_; }
    void* metal_function() const { return metal_function_; }
    bool has_metal_function() const { return metal_function_ != nullptr; }

    // Builds the MTLLibrary + entry MTLFunction from a metallib blob on the given
    // id<MTLDevice>. Returns false on failure. Takes ownership of nothing; the
    // caller supplies the metallib bytes.
    bool CreateMetalFunction(void* device, const std::vector<uint8_t>& metallib);

    // True once MetalPipelineCache::TranslateShader has run every stage for
    // this translation, whatever the outcome. is_translated() turns true at
    // the end of the DXBC stage, while DXBC->DXIL->metallib may still be
    // running on another thread, so code that reads the result without the
    // shader's translate mutex must check this instead.
    bool is_metal_translated() const {
      return metal_translated_.load(std::memory_order_acquire);
    }
    void MarkMetalTranslated() {
      metal_translated_.store(true, std::memory_order_release);
    }

    // Held for the whole of MetalPipelineCache::TranslateShader.
    std::mutex& metal_translate_mutex() { return metal_translate_mutex_; }

   private:
    std::mutex metal_translate_mutex_;
    void* metal_library_ = nullptr;   // id<MTLLibrary> (retained)
    void* metal_function_ = nullptr;  // id<MTLFunction> (retained)
    std::atomic<bool> metal_translated_{false};
  };

  // Held while any of this shader's translations goes from microcode to DXBC
  // (MetalPipelineCache::TranslateToDxbc): the first one also fills the
  // shader's texture and sampler bindings. The slow stages after it hold only
  // the translation's own mutex, so the GPU thread doesn't wait for them.
  std::mutex& translate_mutex() { return translate_mutex_; }

  MetalShader(xenos::ShaderType shader_type, uint64_t ucode_data_hash,
              const uint32_t* ucode_dwords, size_t ucode_dword_count,
              std::endian ucode_source_endian = std::endian::big);

 public:
  // Fetch-plain patterns (see Shader::GetFetchPlainPattern). Returns the
  // 1-based index of `mask`, adding it while the table has room (15), else
  // 0 (full decode). Patterns are stable per material, so a shader sees few.
  // Fetch-plain patterns (see Shader::GetFetchStaticInfo): per pattern, the
  // static record of every fetch constant the shader samples (others zero).
  struct FetchPattern {
    uint32_t fetch_mask;
    FetchStaticInfo info[32];
    bool operator==(const FetchPattern& other) const {
      return fetch_mask == other.fetch_mask &&
             std::memcmp(info, other.info, sizeof(info)) == 0;
    }
  };
  static uint64_t HashFetchPatternActive(uint32_t fetch_mask,
                                         const FetchStaticInfo* info) {
    uint64_t h = (0xcbf29ce484222325ull ^ uint64_t(fetch_mask)) *
                 0x100000001b3ull;
    uint32_t bits = fetch_mask;
    uint32_t slot;
    while (xe::bit_scan_forward(bits, &slot)) {
      bits = xe::clear_lowest_bit(bits);
      const FetchStaticInfo& s = info[slot];
      const uint64_t packed =
          (uint64_t(s.integer_scale_bits) << 16) |
          (uint64_t(uint8_t(s.exp_adjust)) << 8) |
          uint64_t(s.swizzled_signs);
      h = (h ^ packed) * 0x100000001b3ull;
    }
    return h;
  }
  static bool FetchPatternActiveEquals(const FetchPattern& stored,
                                       uint32_t fetch_mask,
                                       const FetchStaticInfo* info) {
    if (stored.fetch_mask != fetch_mask) {
      return false;
    }
    uint32_t bits = fetch_mask;
    uint32_t slot;
    while (xe::bit_scan_forward(bits, &slot)) {
      bits = xe::clear_lowest_bit(bits);
      const FetchStaticInfo& a = stored.info[slot];
      const FetchStaticInfo& b = info[slot];
      if (a.swizzled_signs != b.swizzled_signs ||
          a.exp_adjust != b.exp_adjust ||
          a.integer_scale_bits != b.integer_scale_bits) {
        return false;
      }
    }
    return true;
  }
  // Fast draw-path lookup: hashes and compares only the bits in `fetch_mask`
  // directly from `info[32]`, avoiding a 256-byte zero-fill and up to 15 full
  // memcmps per draw (especially when the 15-entry table is full).
  uint32_t FindOrAddFetchPatternActive(uint32_t fetch_mask,
                                       const FetchStaticInfo* info) {
    const uint64_t h = HashFetchPatternActive(fetch_mask, info);
    const size_t n = fetch_patterns_.size();
    for (size_t i = 0; i < n; ++i) {
      if (fetch_pattern_hashes_[i] == h &&
          FetchPatternActiveEquals(fetch_patterns_[i], fetch_mask, info)) {
        return uint32_t(i + 1);
      }
    }
    if (n >= 15) {
      return 0;
    }
    // Never reallocates: translations read entries from other threads.
    fetch_patterns_.reserve(15);
    FetchPattern fp = {};
    fp.fetch_mask = fetch_mask;
    uint32_t bits = fetch_mask;
    uint32_t slot;
    while (xe::bit_scan_forward(bits, &slot)) {
      bits = xe::clear_lowest_bit(bits);
      fp.info[slot] = info[slot];
    }
    fetch_pattern_hashes_[n] = h;
    fetch_patterns_.push_back(fp);
    return uint32_t(fetch_patterns_.size());
  }
  // Returns the 1-based index of `pattern`, adding it while the table has
  // room (15), else 0 (fully dynamic translation). Patterns are stable per
  // material, so a shader sees few.
  uint32_t FindOrAddFetchPattern(const FetchPattern& pattern) {
    return FindOrAddFetchPatternActive(pattern.fetch_mask, pattern.info);
  }
  // The pattern behind a 1-based index, or null.
  const FetchPattern* GetFetchPattern(uint32_t pattern_index) const {
    if (!pattern_index || pattern_index > fetch_patterns_.size()) {
      return nullptr;
    }
    return &fetch_patterns_[pattern_index - 1];
  }
  // Content hash of a pattern (0 for none). The index is session-local
  // (discovery order), so the durable metallib key carries this instead:
  // keyed on the index, a warm cache served shaders compiled with another
  // session's sign / scale / bias literals.
  uint64_t FetchPatternContentHash(uint32_t pattern_index) const {
    if (!pattern_index || pattern_index > fetch_patterns_.size()) {
      return 0;
    }
    const FetchPattern& p = fetch_patterns_[pattern_index - 1];
    struct Entry {
      uint32_t slot;
      uint32_t integer_scale_bits;
      uint32_t swizzled_signs;
      int32_t exp_adjust;
    };
    Entry entries[32];
    uint32_t count = 0;
    for (uint32_t i = 0; i < 32; ++i) {
      if (p.fetch_mask & (1u << i)) {
        entries[count++] = {i, p.info[i].integer_scale_bits,
                            p.info[i].swizzled_signs, p.info[i].exp_adjust};
      }
    }
    return XXH3_64bits(entries, sizeof(Entry) * count) | 1;
  }
  uint32_t GetFetchPlainPattern(uint32_t pattern_index) const override {
    if (!pattern_index || pattern_index > fetch_patterns_.size()) {
      return 0;
    }
    const FetchPattern& p = fetch_patterns_[pattern_index - 1];
    uint32_t plain = 0;
    for (uint32_t i = 0; i < 32; ++i) {
      if (!(p.fetch_mask & (1u << i))) {
        continue;
      }
      const uint8_t signs = p.info[i].swizzled_signs;
      bool ok = true;
      for (uint32_t c = 0; c < 4; ++c) {
        const uint32_t sign = (signs >> (c * 2)) & 3;
        if (sign == uint32_t(xenos::TextureSign::kUnsignedBiased) ||
            sign == uint32_t(xenos::TextureSign::kGamma)) {
          ok = false;
        }
      }
      if (ok) {
        plain |= 1u << i;
      }
    }
    return plain;
  }
  bool GetFetchStaticInfo(uint32_t pattern_index, uint32_t tfetch_index,
                          FetchStaticInfo* out) const override {
    if (!pattern_index || pattern_index > fetch_patterns_.size() ||
        tfetch_index >= 32) {
      return false;
    }
    const FetchPattern& p = fetch_patterns_[pattern_index - 1];
    if (!(p.fetch_mask & (1u << tfetch_index))) {
      return false;
    }
    *out = p.info[tfetch_index];
    return true;
  }
  uint32_t GetTextureBindingsFetchMask() {
    if (cached_ucode_fetch_mask_valid_) {
      return cached_ucode_fetch_mask_;
    }
    uint32_t mask = 0;
    for (const auto& binding : texture_bindings()) {
      if (binding.fetch_constant < 32) {
        mask |= 1u << binding.fetch_constant;
      }
    }
    cached_ucode_fetch_mask_ = mask;
    cached_ucode_fetch_mask_valid_ = true;
    return mask;
  }
  uint32_t GetPostTranslationTextureFetchMask() {
    const auto& bindings = GetTextureBindingsAfterTranslation();
    const size_t n = bindings.size();
    if (cached_post_xlat_fetch_mask_count_ == n) {
      return cached_post_xlat_fetch_mask_;
    }
    uint32_t mask = 0;
    for (const auto& binding : bindings) {
      if (binding.fetch_constant < 32) {
        mask |= 1u << binding.fetch_constant;
      }
    }
    cached_post_xlat_fetch_mask_ = mask;
    cached_post_xlat_fetch_mask_count_ = n;
    return mask;
  }

 protected:
  Translation* CreateTranslationInstance(uint64_t modification) override;

 private:
  std::mutex translate_mutex_;
  std::vector<FetchPattern> fetch_patterns_;
  uint64_t fetch_pattern_hashes_[15] = {};
  uint32_t cached_ucode_fetch_mask_ = 0;
  bool cached_ucode_fetch_mask_valid_ = false;
  uint32_t cached_post_xlat_fetch_mask_ = 0;
  size_t cached_post_xlat_fetch_mask_count_ = ~size_t(0);
};

}  // namespace metal
}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_METAL_METAL_SHADER_H_
