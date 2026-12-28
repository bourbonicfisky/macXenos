/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_METAL_METAL_TEXTURE_UPSCALER_H_
#define XENIA_GPU_METAL_METAL_TEXTURE_UPSCALER_H_

#include <cstdint>
#include <filesystem>
#include <memory>
#include <string>
#include <vector>

namespace xe::gpu::metal {

enum class UpscalerFilter {
  kNone,       // Pre-populated folder only; do not generate at runtime.
  kSharp2x,    // Built-in Metal compute Lanczos-3 + adaptive RCAS 2x.
  kMetalFX2x,  // Built-in Apple MetalFX spatial 2x (falls back to Sharp2x).
  kCoreML2x,   // Native Apple CoreML 2x RGB model (ANE/GPU, zero Python).
};

// Zero-dependency native 2x texture upscaler backed by Metal compute shaders,
// Apple MetalFX spatial scaling, and optional Apple CoreML models.
// Thread-safe; uses its own Metal command queue so background upscaling never
// stalls or synchronizes against the main rendering command buffer.
class TextureUpscaler {
 public:
  TextureUpscaler();
  ~TextureUpscaler();

  static UpscalerFilter ParseFilter(const std::string& name);
  static std::string CanonicalFilterName(UpscalerFilter filter);

  // Default persistent storage roots under
  // ~/Library/Application Support/macXenos/{textures,models}.
  static std::filesystem::path DefaultTexturePackRoot();
  static std::filesystem::path DefaultModelsRoot();
  static std::filesystem::path EffectiveTexturePackRoot(
      const std::filesystem::path& configured);

  // The CoreML model Initialize tries first for this setting: the configured
  // one, or an installed one when there is none. Empty without any.
  static std::filesystem::path ResolveModelPath(
      const std::filesystem::path& configured);

  // Initializes Metal compute + optional MetalFX + optional CoreML model.
  // Passing mtl_device == nullptr uses MTLCreateSystemDefaultDevice().
  bool Initialize(void* mtl_device = nullptr,
                  const std::filesystem::path& coreml_model_path = {});

  bool IsInitialized() const;
  bool HasCoreMLModel() const;
  // The model that loaded, or empty.
  const std::filesystem::path& ModelPath() const;

  // Upscales an RGBA8 texture (width x height) to 2*width x 2*height.
  // RGB and alpha are processed independently (no premultiplied alpha bleed).
  // `wrap` controls whether border taps wrap (tiling world textures) or clamp
  // to edge (UI / atlases / single-level artwork).
  bool Upscale2x(const uint8_t* rgba_in, uint32_t width, uint32_t height,
                 bool wrap, UpscalerFilter filter,
                 std::vector<uint8_t>& rgba_out);

  // Atomically writes an RGBA8 image as a PNG file (temp file + rename).
  static bool WritePngAtomic(const std::filesystem::path& path,
                             const uint8_t* rgba, uint32_t width,
                             uint32_t height);

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace xe::gpu::metal

#endif  // XENIA_GPU_METAL_METAL_TEXTURE_UPSCALER_H_
