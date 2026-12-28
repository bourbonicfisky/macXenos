/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Which draws may sample an upscaled texture, and the sampler they then need.

#include <cmath>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/metal/metal_texture_enhancement.h"

TEST_CASE("Only plain texture fetches take an upscaled texture",
          "[texture_pack]") {
  using namespace xe::gpu;
  xenos::xe_gpu_texture_fetch_t f{};
  f.mag_filter = f.min_filter = f.mip_filter = xenos::TextureFilter::kLinear;
  f.size_2d.width = f.size_2d.height = 63;
  f.mip_max_level = 15;
  Shader::TextureBinding b{};
  b.fetch_constant = 2;
  b.fetch_instr.opcode = ucode::FetchOpcode::kTextureFetch;
  b.fetch_instr.dimension = xenos::FetchOpDimension::k2D;
  std::vector<Shader::TextureBinding> bindings{b};
  auto eligible = [&] {
    return metal::EnhancementSamplingEligible(xenos::ShaderType::kPixel,
                                              bindings, 2, f);
  };
  CHECK(eligible());
  CHECK(!metal::EnhancementSamplingEligible(xenos::ShaderType::kVertex,
                                            bindings, 2, f));
  CHECK(!metal::EnhancementSamplingEligible(xenos::ShaderType::kPixel, bindings,
                                            3, f));
  f.mip_max_level = 6;
  CHECK(eligible());
  // A chain that stops short, as Unreal Engine 3 stores them.
  f.mip_max_level = 5;
  CHECK(eligible());
  f.mip_max_level = 15;
  f.mip_min_level = 1;
  CHECK(!eligible());
  f.mip_min_level = 0;
  f.mag_filter = xenos::TextureFilter::kPoint;
  CHECK(!eligible());
  f.mag_filter = xenos::TextureFilter::kLinear;
  f.lod_bias = 1;
  CHECK(!eligible());
  f.lod_bias = 0;
  auto& a = bindings[0].fetch_instr.attributes;
  a.use_register_lod = true;
  CHECK(!eligible());
  a.use_register_lod = false;
  a.use_register_gradients = true;
  CHECK(!eligible());
  a.use_register_gradients = false;
  a.unnormalized_coordinates = true;
  CHECK(!eligible());
  a.unnormalized_coordinates = false;
  a.offset_x = 0.5f;
  CHECK(!eligible());
  a.offset_x = 0;
  a.use_computed_lod = false;
  CHECK(!eligible());
  a.use_computed_lod = true;
  CHECK(eligible());
  // A second incompatible use of the same constant must reject the whole
  // binding.
  bindings.push_back(b);
  bindings.back().fetch_instr.attributes.min_filter =
      xenos::TextureFilter::kPoint;
  CHECK(!eligible());
  bindings = {b};
  bindings[0].fetch_instr.opcode = ucode::FetchOpcode::kGetTextureComputedLod;
  CHECK(!eligible());
  bindings = {b};
  bindings[0].fetch_instr.dimension = xenos::FetchOpDimension::k3DOrStacked;
  CHECK(!eligible());
  bindings = {b};
  f.mip_max_level = 0;
  bindings[0].fetch_instr.attributes.use_computed_lod = false;
  CHECK(eligible());
  f.lod_bias = -16;
  CHECK(eligible());
  bindings[0].fetch_instr.attributes.use_computed_lod = true;
  CHECK(eligible());
  bindings[0].fetch_instr.attributes.lod_bias = -0.5f;
  CHECK(!eligible());
  bindings[0].fetch_instr.attributes.lod_bias = 0;
  f.lod_bias = 1;
  CHECK(!eligible());
  f.lod_bias = -16;
  f.mip_max_level = 6;
  CHECK(eligible());
  f.mip_max_level = 0;
  bindings[0].fetch_instr.attributes.use_register_lod = true;
  CHECK(!eligible());
  // Normalized point-filtered menu images may use an enhanced base-only
  // resource.
  bindings = {b};
  f.mip_max_level = 0;
  f.lod_bias = -16;
  auto& menu = bindings[0].fetch_instr.attributes;
  menu.mag_filter = menu.min_filter = xenos::TextureFilter::kPoint;
  CHECK(eligible());
  CHECK(!metal::EnhancementSamplingEligible(xenos::ShaderType::kPixel, bindings,
                                            2, f, true));
  f.mip_max_level = 6;
  CHECK(!eligible());
  f.mip_max_level = 0;
  menu.offset_x = 0.5f;
  CHECK(!eligible());
  menu.offset_x = 0;
  menu.unnormalized_coordinates = true;
  CHECK(!eligible());
  menu.unnormalized_coordinates = false;
  menu.use_register_lod = true;
  CHECK(!eligible());
  menu.use_register_lod = false;
  bindings[0].fetch_instr.opcode = ucode::FetchOpcode::kGetTextureComputedLod;
  CHECK(!eligible());
  // SF4 Juri: full stored chain, base-map sampler, negative fetch bias.
  bindings = {b};
  auto& j = bindings[0].fetch_instr.attributes;
  j.mag_filter = j.min_filter = j.mip_filter =
      xenos::TextureFilter::kUseFetchConst;
  f.mip_max_level = 6;
  f.lod_bias = -16;
  f.mag_filter = xenos::TextureFilter::kLinear;
  f.min_filter = xenos::TextureFilter::kPoint;
  f.mip_filter = xenos::TextureFilter::kBaseMap;
  CHECK(eligible());
  f.mag_filter = xenos::TextureFilter::kPoint;
  CHECK(!eligible());
  f.mag_filter = xenos::TextureFilter::kLinear;
  j.mip_filter = xenos::TextureFilter::kLinear;
  CHECK(!eligible());
  j.mip_filter = xenos::TextureFilter::kUseFetchConst;
  j.offset_x = 0.5f;
  CHECK(!eligible());
  j.offset_x = 0;
  j.use_register_lod = true;
  CHECK(!eligible());
  j.use_register_lod = false;
  j.use_computed_lod = false;
  CHECK(!eligible());
  j.use_computed_lod = true;
  f.mip_min_level = 1;
  CHECK(!eligible());
  f.mip_min_level = 0;
  // Instruction overrides are authoritative, even if raw fetch filters differ.
  f.lod_bias = 0;
  f.mip_filter = xenos::TextureFilter::kPoint;
  j.mag_filter = j.min_filter = j.mip_filter = xenos::TextureFilter::kLinear;
  CHECK(eligible());
  // Full-chain negative fetch bias keeps the original lower-level mapping.
  f.lod_bias = -16;
  f.mip_max_level = 6;
  f.mip_filter = xenos::TextureFilter::kLinear;
  f.min_filter = xenos::TextureFilter::kLinear;
  CHECK(eligible());
  for (int bias : {-1, -16, -32, -512}) {
    f.lod_bias = bias;
    CHECK(eligible());
    for (double footprint : {4.0, 16.0, 64.0, 1024.0}) {
      double old_lod = std::log2(footprint) + double(bias) / 32.0;
      double new_lod = std::log2(2.0 * footprint) + double(bias) / 32.0;
      CHECK(new_lod - 1.0 == Approx(old_lod));
    }
  }
  f.lod_bias = -16;
  f.mip_max_level = 5;
  CHECK(eligible());
  f.mip_max_level = 6;
  j.use_register_gradients = true;
  CHECK(!eligible());
  j.use_register_gradients = false;
  j.use_register_lod = true;
  CHECK(!eligible());
  j.use_register_lod = false;
  j.unnormalized_coordinates = true;
  CHECK(!eligible());
  j.unnormalized_coordinates = false;
  j.lod_bias = -0.5f;
  CHECK(!eligible());
  j.lod_bias = 0;
  bindings[0].fetch_instr.opcode = ucode::FetchOpcode::kGetTextureComputedLod;
  CHECK(!eligible());
  bindings[0].fetch_instr.opcode = ucode::FetchOpcode::kTextureFetch;
  f.lod_bias = 1;
  CHECK(!eligible());
  // Call of Duty 4: linear texels, the nearest level. One more level on top
  // moves the rounded level by one.
  f.lod_bias = 0;
  f.mip_filter = xenos::TextureFilter::kPoint;
  bindings = {b};
  CHECK(eligible());
  CHECK(metal::EnhancementSamplerMax(8, true) == 9);
  CHECK(metal::EnhancementSamplerMax(10, true) == 11);
  CHECK(metal::EnhancementSamplerMax(8, false) == 8);
  CHECK(metal::EnhancementSamplerMax(0, true) == 0);
  CHECK(metal::EnhancementResidentLevels(2) == 1);
  CHECK(metal::EnhancementResidentLevels(8) == 8);
}
