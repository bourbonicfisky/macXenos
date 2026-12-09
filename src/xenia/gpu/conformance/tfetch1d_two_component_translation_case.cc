/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Shader-translation conformance for two-component tfetch1D coordinates
// (upstream Canary PR #1129, fixes 545407D4 Amped 3 UI/menus/text/map).
//
// 545407D4's UI pixel shader emits a k1D kTextureFetch with raw dword0
// 0x90000001 (src_swiz = 0x24 -> x, y, z) targeting a 2D fetch constant.
// Scalar tfetch1D (e.g. src_swiz = 0x00 -> x, x, x) must remain 1D, while a
// k1D kTextureFetch whose swizzle selects a distinct Y or Z component must
// preserve XY coordinates and translate as a 2D coordinate fetch in DXBC.

#include <cstdint>
#include <string>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/base/string_buffer.h"
#include "xenia/gpu/dxbc.h"
#include "xenia/gpu/dxbc_shader_translator.h"
#include "xenia/gpu/shader.h"
#include "xenia/gpu/ucode.h"
#include "xenia/gpu/xenos.h"
#include "xenia/ui/graphics_provider.h"

namespace xe {
namespace gpu {
namespace test {
namespace {

std::vector<uint32_t> BuildPixelTextureFetchUcode(
    xenos::FetchOpDimension dimension, uint32_t src_swiz,
    bool unnormalized_coordinates) {
  const uint32_t kExecAddress = 1;
  const uint32_t kExecCount = 1;
  const uint32_t kSequenceFetch = 0b01;
  uint32_t cf0_dword0 = (kExecAddress & 0xFFF) | ((kExecCount & 0x7) << 12) |
                        ((kSequenceFetch & 0xFFF) << 16);
  uint32_t cf0_dword1 =
      (uint32_t(ucode::ControlFlowOpcode::kExecEnd) & 0xF) << 12;

  uint32_t fetch_dword0 =
      (uint32_t(ucode::FetchOpcode::kTextureFetch) & 0x1F) |
      ((0u & 0x3F) << 5) |   // src_reg r0
      ((0u & 0x3F) << 12) |  // dst_reg r0
      ((0u & 0x1F) << 20) |  // const_index tf0
      ((unnormalized_coordinates ? 1u : 0u) << 25) |
      ((src_swiz & 0x3F) << 26);
  const uint32_t kDstSwizzleIdentity =
      (0u << 0) | (1u << 3) | (2u << 6) | (3u << 9);  // x, y, z, w
  uint32_t fetch_dword1 =
      (kDstSwizzleIdentity & 0xFFF) |
      (uint32_t(xenos::TextureFilter::kUseFetchConst) << 12) |
      (uint32_t(xenos::TextureFilter::kUseFetchConst) << 14) |
      (uint32_t(xenos::TextureFilter::kBaseMap) << 16) |
      (uint32_t(xenos::AnisoFilter::kUseFetchConst) << 18) |
      (uint32_t(xenos::ArbitraryFilter::kUseFetchConst) << 21) |
      (uint32_t(xenos::TextureFilter::kUseFetchConst) << 24) |
      (uint32_t(xenos::TextureFilter::kUseFetchConst) << 26);
  uint32_t fetch_dword2 = (uint32_t(dimension) & 0x3) << 14;
  return {cf0_dword0, cf0_dword1, 0u, fetch_dword0, fetch_dword1, fetch_dword2};
}

std::vector<uint8_t> TranslatePixelFetch(xenos::FetchOpDimension dimension,
                                         uint32_t src_swiz,
                                         bool unnormalized_coordinates,
                                         std::string* disasm_out) {
  std::vector<uint32_t> ucode = BuildPixelTextureFetchUcode(
      dimension, src_swiz, unnormalized_coordinates);
  Shader shader(xenos::ShaderType::kPixel, 0, ucode.data(), ucode.size(),
                std::endian::little);
  StringBuffer disasm;
  shader.AnalyzeUcode(disasm);
  *disasm_out = disasm.to_string();

  DxbcShaderTranslator translator(ui::GraphicsProvider::GpuVendorID::kApple,
                                  /*bindless_resources_used=*/true,
                                  /*edram_rov_used=*/false,
                                  /*gamma_render_target_as_unorm8=*/true);
  uint64_t modification = translator.GetDefaultPixelShaderModification(
      shader.GetDynamicAddressableRegisterCount(xenos::kMaxShaderTempRegisters));
  Shader::Translation* translation = shader.GetOrCreateTranslation(modification);
  REQUIRE(translator.TranslateAnalyzedShader(*translation));
  CHECK(translation->errors().empty());
  return translation->translated_binary();
}

}  // namespace

TEST_CASE("Two-component tfetch1D preserves XY coordinates (545407D4 UI)",
          "[tfetch1d][translation]") {
  // Scalar tfetch1D (src_swiz = 0x00 -> x, x, x) stays 1-component.
  std::string scalar_disasm;
  std::vector<uint8_t> scalar_dxbc = TranslatePixelFetch(
      xenos::FetchOpDimension::k1D, /*src_swiz=*/0x00,
      /*unnormalized_coordinates=*/true, &scalar_disasm);
  INFO("scalar:\n" << scalar_disasm);
  CHECK(scalar_disasm.find("tfetch1D r0, r0.x, tf0") != std::string::npos);

  // Amped 3 UI shader form: raw dword0 0x90000001 has src_swiz = 0x24 (x, y, z)
  // on k1D kTextureFetch. Must parse as r0.xy and emit 2D-coordinate DXBC.
  std::string two_comp_disasm;
  std::vector<uint8_t> two_comp_dxbc = TranslatePixelFetch(
      xenos::FetchOpDimension::k1D, /*src_swiz=*/0x24,
      /*unnormalized_coordinates=*/true, &two_comp_disasm);
  INFO("two-component:\n" << two_comp_disasm);
  CHECK(two_comp_disasm.find("tfetch1D r0, r0.xy, tf0") != std::string::npos);
  CHECK(two_comp_dxbc != scalar_dxbc);

  // Explicit tfetch2D with the same swizzle produces identical DXBC when
  // texture_point_snap is off.
  std::string fetch2d_disasm;
  std::vector<uint8_t> fetch2d_dxbc = TranslatePixelFetch(
      xenos::FetchOpDimension::k2D, /*src_swiz=*/0x24,
      /*unnormalized_coordinates=*/true, &fetch2d_disasm);
  INFO("tfetch2D:\n" << fetch2d_disasm);
  CHECK(fetch2d_disasm.find("tfetch2D r0, r0.xy, tf0") != std::string::npos);
  CHECK(two_comp_dxbc == fetch2d_dxbc);
}

}  // namespace test
}  // namespace gpu
}  // namespace xe
