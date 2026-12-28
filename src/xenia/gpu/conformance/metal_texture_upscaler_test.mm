/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Reseachannels Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// TextureUpscaler on the device: filter names, both upscalers, the PNG it saves.

#define STB_IMAGE_IMPLEMENTATION
#define STB_IMAGE_STATIC
#include "third_party/stb/stb_image.h"

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/metal/metal_texture_upscaler.h"

#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <vector>

using namespace xe::gpu::metal;

namespace {

int AbsDiff(uint8_t a, uint8_t b) { return a > b ? int(a - b) : int(b - a); }

std::vector<uint8_t> MakeTestImage(uint32_t w, uint32_t h) {
  std::vector<uint8_t> img(size_t(w) * h * 4);
  for (uint32_t y = 0; y < h; ++y) {
    for (uint32_t x = 0; x < w; ++x) {
      size_t idx = (size_t(y) * w + x) * 4;
      // Left half: flat orange-red; right half: crisp vertical stripes.
      if (x < w / 2) {
        img[idx + 0] = 200;
        img[idx + 1] = 100;
        img[idx + 2] = 50;
      } else {
        bool bright = ((x / 4) + (y / 4)) % 2 == 0;
        img[idx + 0] = bright ? 240 : 20;
        img[idx + 1] = bright ? 230 : 30;
        img[idx + 2] = bright ? 220 : 40;
      }
      // Top half opaque, bottom half transparent (tests non-premultiplied RGB!).
      img[idx + 3] = (y < h / 2) ? 255 : 0;
    }
  }
  return img;
}

void VerifyUpscaledImage(const std::vector<uint8_t>& out, uint32_t ow,
                         uint32_t oh, const char* label) {
  CAPTURE(label);
  REQUIRE(out.size() == size_t(ow) * oh * 4);

  // 1) Flat interior (top-left quadrant, opaque) must preserve color & alpha=255.
  {
    const uint32_t x = ow / 8;
    const uint32_t y = oh / 8;
    const size_t idx = (size_t(y) * ow + x) * 4;
    REQUIRE(AbsDiff(out[idx + 0], 200) <= 3);
    REQUIRE(AbsDiff(out[idx + 1], 100) <= 3);
    REQUIRE(AbsDiff(out[idx + 2], 50) <= 3);
    REQUIRE(out[idx + 3] == 255);
  }

  // 2) Flat interior (bottom-left quadrant, alpha=0) MUST preserve RGB without
  //    premultiplied alpha zeroing!
  {
    const uint32_t x = ow / 8;
    const uint32_t y = (oh * 3) / 4;
    const size_t idx = (size_t(y) * ow + x) * 4;
    REQUIRE(AbsDiff(out[idx + 0], 200) <= 3);
    REQUIRE(AbsDiff(out[idx + 1], 100) <= 3);
    REQUIRE(AbsDiff(out[idx + 2], 50) <= 3);
    REQUIRE(out[idx + 3] == 0);
  }

  // 3) Right-half checker must retain high dynamic range (not washed out).
  uint8_t min_r = 255, max_r = 0;
  for (uint32_t y = 8; y < oh - 8; ++y) {
    for (uint32_t x = (ow * 5) / 8; x < ow - 8; ++x) {
      uint8_t r = out[(size_t(y) * ow + x) * 4];
      min_r = std::min(min_r, r);
      max_r = std::max(max_r, r);
    }
  }
  REQUIRE(max_r >= 210);
  REQUIRE(min_r <= 45);
}

}  // namespace

TEST_CASE("Texture upscaler filters keep colour, alpha and detail",
          "[texture_pack][device]") {
  // 1) Filter name parsing.
  REQUIRE(TextureUpscaler::ParseFilter("metalfx-2x") == UpscalerFilter::kMetalFX2x);
  REQUIRE(TextureUpscaler::ParseFilter("MetalFX-2X") == UpscalerFilter::kMetalFX2x);
  REQUIRE(TextureUpscaler::ParseFilter("metalfx") == UpscalerFilter::kMetalFX2x);
  REQUIRE(TextureUpscaler::ParseFilter("sharp-2x") == UpscalerFilter::kSharp2x);
  REQUIRE(TextureUpscaler::ParseFilter("coreml-2x") == UpscalerFilter::kCoreML2x);
  REQUIRE(TextureUpscaler::ParseFilter("") == UpscalerFilter::kNone);
  REQUIRE(TextureUpscaler::ParseFilter("realesrgan-x2plus") == UpscalerFilter::kNone);
  REQUIRE(TextureUpscaler::CanonicalFilterName(UpscalerFilter::kMetalFX2x) == "metalfx-2x");
  REQUIRE(TextureUpscaler::CanonicalFilterName(UpscalerFilter::kSharp2x) == "sharp-2x");
  REQUIRE(TextureUpscaler::CanonicalFilterName(UpscalerFilter::kCoreML2x) == "coreml-2x");

  // 2) Initialize Metal device & pipelines.
  TextureUpscaler upscaler;
  REQUIRE(upscaler.Initialize());
  REQUIRE(upscaler.IsInitialized());
  REQUIRE(!upscaler.HasCoreMLModel());

  // 3) Sharp 2x (wrap=true and wrap=false, 64x64 -> 128x128).
  const auto src64 = MakeTestImage(64, 64);
  std::vector<uint8_t> out;
  REQUIRE(upscaler.Upscale2x(src64.data(), 64, 64, true, UpscalerFilter::kSharp2x, out));
  VerifyUpscaledImage(out, 128, 128, "sharp-2x wrap=true");

  REQUIRE(upscaler.Upscale2x(src64.data(), 64, 64, false, UpscalerFilter::kSharp2x, out));
  VerifyUpscaledImage(out, 128, 128, "sharp-2x wrap=false");

  // 4) MetalFX 2x (64x64 wrap=true, and non-pow2 100x80 UI wrap=false).
  REQUIRE(upscaler.Upscale2x(src64.data(), 64, 64, true, UpscalerFilter::kMetalFX2x, out));
  VerifyUpscaledImage(out, 128, 128, "metalfx-2x 64x64 wrap=true");

  const auto src_ui = MakeTestImage(100, 80);
  REQUIRE(upscaler.Upscale2x(src_ui.data(), 100, 80, false, UpscalerFilter::kMetalFX2x, out));
  VerifyUpscaledImage(out, 200, 160, "metalfx-2x 100x80 UI wrap=false");

  // 5) CoreML graceful fallback when no model is loaded.
  REQUIRE(upscaler.Upscale2x(src64.data(), 64, 64, true, UpscalerFilter::kCoreML2x, out));
  VerifyUpscaledImage(out, 128, 128, "coreml-2x fallback without model");

  // 6) The saved PNG reads back unchanged.
  auto temp_dir = std::filesystem::temp_directory_path() /
      ("macxenos-upscaler-test-" +
       std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
  auto png_path = temp_dir / "generated" / "metalfx-2x" / "test.png";
  REQUIRE(TextureUpscaler::WritePngAtomic(png_path, out.data(), 128, 128));
  REQUIRE(std::filesystem::exists(png_path));
  REQUIRE(!std::filesystem::exists(png_path.string() + ".tmp"));

  int rw = 0, rh = 0, channels = 0;
  auto* reloaded = stbi_load(png_path.string().c_str(), &rw, &rh, &channels, 4);
  REQUIRE(reloaded != nullptr);
  REQUIRE(rw == 128);
  REQUIRE(rh == 128);
  REQUIRE(std::memcmp(reloaded, out.data(), out.size()) == 0);
  stbi_image_free(reloaded);
  std::filesystem::remove_all(temp_dir);

}
