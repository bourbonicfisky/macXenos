/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Shader-translation conformance for integer texture scaling
// (openspec/changes/implement-unsigned-integer-texture-scaling, task 6.5).
//
// This is the structural gate on the shader ABI itself. Everything else proves
// the VALUES are right — the L0 packing cases, the on-device sampler oracle, the
// live publication probe. None of them can see what the translator actually
// EMITTED, and the emitted code is what a cached metallib freezes.
//
// A real pixel shader is assembled from guest microcode (a single tfetch2D on
// fetch constant 6, the slot the engaged Just Cause 2 consumers use), run
// through DxbcShaderTranslator, and the resulting DXBC token stream is walked
// narrowly for:
//
//   1. the scale metadata is read from the right constant-buffer slot, computed
//      from the ABI offset and the fetch index rather than assumed;
//   2. the conversion block is guarded by the packed value with the texel
//      snap bit (26) masked off, so zero metadata leaves the sample untouched;
//   3. inside it, the normalized (bit 24) and integer num_format paths are
//      separate branches, and rounding is emitted;
//   4. the unsigned-biased decode unpacks a PER-COMPONENT field (fetch ABI 8,
//      Canary's packed fixed conversion, d11950528..c3cd8617b).
//
// The microcode is assembled here rather than pinned as a byte blob so the
// assertions read against named fields, and the disassembly is checked first so
// a mis-assembled shader fails as "bad test input" rather than as a bad ABI.

#include <algorithm>
#include <cmath>
#include <cstddef>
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

using SC = DxbcShaderTranslator::SystemConstants;

// Fetch constant the engaged Just Cause 2 consumers use. Deliberately not 0:
// a slot-indexing bug that always read the first entry would be invisible at 0.
constexpr uint32_t kFetchConstant = 6;

// Guest microcode: one exec-end block containing a single tfetch2D writing all
// four components of r1 from r0's coordinates.
//
// Layout, per Shader::AnalyzeUcode: control-flow instructions are packed two
// per three dwords at the top, and the first exec's address (in those 3-dword
// units) bounds the control-flow section. With address 1, dwords 0..2 hold the
// control flow and the instruction lives at dwords 3..5.
std::vector<uint32_t> BuildTextureFetchUcode(uint32_t fetch_constant) {
  // Control-flow slot 0: kExecEnd, address 1, count 1, sequence 0b01 (fetch).
  const uint32_t kExecAddress = 1;
  const uint32_t kExecCount = 1;
  const uint32_t kSequenceFetch = 0b01;
  uint32_t cf0_dword0 = (kExecAddress & 0xFFF) | ((kExecCount & 0x7) << 12) |
                        ((kSequenceFetch & 0xFFF) << 16);
  uint32_t cf0_dword1 =
      (uint32_t(ucode::ControlFlowOpcode::kExecEnd) & 0xF) << 12;

  // tfetch2D r1, r0.xy, tf<fetch_constant>, all components written.
  const uint32_t kDstSwizzleIdentity =
      (0u << 0) | (1u << 3) | (2u << 6) | (3u << 9);  // x, y, z, w
  uint32_t fetch_dword0 = (uint32_t(ucode::FetchOpcode::kTextureFetch) & 0x1F) |
                          ((0u & 0x3F) << 5) |                 // src_reg r0
                          ((1u & 0x3F) << 12) |                // dst_reg r1
                          ((fetch_constant & 0x1F) << 20) |    // const_index
                          ((0b010001u & 0x3F) << 26);          // src_swiz x,y
  uint32_t fetch_dword1 = kDstSwizzleIdentity & 0xFFF;
  uint32_t fetch_dword2 =
      (uint32_t(xenos::FetchOpDimension::k2D) & 0x3) << 14;

  return {cf0_dword0, cf0_dword1, 0u, fetch_dword0, fetch_dword1, fetch_dword2};
}

// One decoded DXBC instruction: its opcode and the raw operand dwords.
struct DxbcInstruction {
  dxbc::Opcode opcode;
  std::vector<uint32_t> dwords;  // the whole instruction, opcode token first
};

// Walks the emitted shader token stream. The translated binary is a full DXBC
// container; the shader code chunk is located by its FourCC.
std::vector<DxbcInstruction> DecodeShaderInstructions(
    const std::vector<uint8_t>& binary) {
  std::vector<DxbcInstruction> out;
  REQUIRE(binary.size() > sizeof(uint32_t) * 8);
  const uint32_t* words = reinterpret_cast<const uint32_t*>(binary.data());
  const size_t word_count = binary.size() / sizeof(uint32_t);

  // Container header: magic, 4 hash dwords, version, total size, chunk count.
  const uint32_t chunk_count = words[7];
  REQUIRE(chunk_count > 0);
  REQUIRE(8 + chunk_count <= word_count);

  const uint32_t kShexFourCC = 'S' | ('H' << 8) | ('E' << 16) | ('X' << 24);
  const uint32_t kShdrFourCC = 'S' | ('H' << 8) | ('D' << 16) | ('R' << 24);

  for (uint32_t chunk = 0; chunk < chunk_count; ++chunk) {
    const uint32_t offset_bytes = words[8 + chunk];
    const size_t offset_words = offset_bytes / sizeof(uint32_t);
    REQUIRE(offset_words + 2 < word_count);
    const uint32_t fourcc = words[offset_words];
    if (fourcc != kShexFourCC && fourcc != kShdrFourCC) {
      continue;
    }
    // Chunk: fourcc, byte size, then version token and dword-count token.
    const uint32_t chunk_size_bytes = words[offset_words + 1];
    const size_t body_start = offset_words + 2;
    const size_t body_words = chunk_size_bytes / sizeof(uint32_t);
    REQUIRE(body_start + body_words <= word_count);
    // body[0] = version, body[1] = total dword count of the shader blob.
    size_t i = body_start + 2;
    const size_t end = body_start + body_words;
    while (i < end) {
      uint32_t token = words[i];
      uint32_t length = dxbc::GetOpcodeTokenInstructionLength(token);
      if (length == 0) {
        // Custom-data blocks carry their length in the next dword.
        if (i + 1 >= end) {
          break;
        }
        length = words[i + 1];
        if (length == 0) {
          break;
        }
      }
      if (i + length > end) {
        break;
      }
      DxbcInstruction instruction;
      instruction.opcode = dxbc::Opcode(token & 0x7FF);
      instruction.dwords.assign(words + i, words + i + length);
      out.push_back(std::move(instruction));
      i += length;
    }
    break;
  }
  return out;
}

// Byte offset of one fetch constant's scale within the system constants, and
// the cbuffer register / component it therefore lands in. Computed, never
// hard-coded, so the assertions track the ABI rather than restating it.
uint32_t ScaleConstantRegister(uint32_t fetch_constant) {
  return uint32_t((offsetof(SC, texture_integer_scale_bits) +
                   sizeof(uint32_t) * fetch_constant) /
                  16);
}
uint32_t ScaleConstantComponent(uint32_t fetch_constant) {
  return uint32_t(((offsetof(SC, texture_integer_scale_bits) +
                    sizeof(uint32_t) * fetch_constant) %
                   16) /
                  4);
}

// True when the instruction reads a constant buffer at cbuffer register `reg`.
//
// An operand token carries its type in bits 12:19 and its index dimension in
// bits 20:21; the immediate index dwords follow, and the LAST of them is the
// register within the buffer. The dimension is read from the token rather than
// assumed, because the bindless configuration this backend uses indexes the
// constant buffer with more dimensions than the plain one does — assuming two
// silently finds nothing, which would make this whole suite vacuously green.
bool ReadsConstantBufferRegister(const DxbcInstruction& instruction,
                                 uint32_t reg) {
  for (size_t i = 1; i < instruction.dwords.size(); ++i) {
    uint32_t operand_token = instruction.dwords[i];
    uint32_t operand_type = (operand_token >> 12) & 0xFF;
    if (operand_type != uint32_t(dxbc::OperandType::kConstantBuffer)) {
      continue;
    }
    uint32_t index_dimension = (operand_token >> 20) & 0x3;
    if (!index_dimension || i + index_dimension >= instruction.dwords.size()) {
      continue;
    }
    if (instruction.dwords[i + index_dimension] == reg) {
      return true;
    }
  }
  return false;
}

std::vector<dxbc::Opcode> OpcodesBetweenScaleGuard(
    const std::vector<DxbcInstruction>& instructions, size_t if_index) {
  std::vector<dxbc::Opcode> body;
  int depth = 0;
  for (size_t i = if_index; i < instructions.size(); ++i) {
    dxbc::Opcode op = instructions[i].opcode;
    if (op == dxbc::Opcode::kIf) {
      ++depth;
      if (depth == 1) {
        continue;
      }
    }
    if (op == dxbc::Opcode::kEndIf) {
      --depth;
      if (depth == 0) {
        return body;
      }
    }
    body.push_back(op);
  }
  return body;
}

std::vector<DxbcInstruction> TranslateUcode(xenos::ShaderType type,
                                            const std::vector<uint32_t>& ucode,
                                            std::string* disasm_out,
                                            uint64_t modification_bits = 0) {
  Shader shader(type, 0, ucode.data(), ucode.size(), std::endian::little);
  StringBuffer disasm;
  shader.AnalyzeUcode(disasm);
  *disasm_out = disasm.to_string();

  DxbcShaderTranslator translator(ui::GraphicsProvider::GpuVendorID::kApple,
                                  /*bindless_resources_used=*/true,
                                  /*edram_rov_used=*/false,
                                  /*gamma_render_target_as_unorm8=*/true);
  const uint32_t registers =
      shader.GetDynamicAddressableRegisterCount(xenos::kMaxShaderTempRegisters);
  uint64_t modification =
      type == xenos::ShaderType::kPixel
          ? translator.GetDefaultPixelShaderModification(registers)
          : translator.GetDefaultVertexShaderModification(registers);
  Shader::Translation* translation =
      shader.GetOrCreateTranslation(modification | modification_bits);
  REQUIRE(translator.TranslateAnalyzedShader(*translation));
  return DecodeShaderInstructions(translation->translated_binary());
}

// Translates the fetch shader and returns its DXBC instructions.
std::vector<DxbcInstruction> TranslateFetchShader(uint32_t fetch_constant,
                                                  std::string* disasm_out) {
  return TranslateUcode(xenos::ShaderType::kPixel,
                        BuildTextureFetchUcode(fetch_constant), disasm_out);
}

// `r3 = opcode(r0, r1, r2)` in one exec-end block.
std::vector<uint32_t> BuildVectorAluUcode(ucode::AluVectorOpcode opcode) {
  const uint32_t control_flow_0 = 1u | (1u << 12);
  const uint32_t control_flow_1 =
      (uint32_t(ucode::ControlFlowOpcode::kExecEnd) & 0xF) << 12;
  const uint32_t alu_0 =
      3u | (0xFu << 16) | (uint32_t(ucode::AluScalarOpcode::kRetainPrev) << 26);
  // Source 1 is the highest byte. All are temporary registers.
  const uint32_t alu_2 =
      2u | (1u << 8) | (0u << 16) | (uint32_t(opcode) << 24) | (7u << 29);
  return {control_flow_0, control_flow_1, 0u, alu_0, 0u, alu_2};
}

}  // namespace

TEST_CASE("The assembled fetch shader is what the test intends",
          "[integer_scale][translation]") {
  // Checked FIRST so a mis-assembled shader fails as bad test input rather than
  // masquerading as an ABI failure.
  std::string disasm;
  std::vector<DxbcInstruction> instructions =
      TranslateFetchShader(kFetchConstant, &disasm);
  INFO(disasm);
  CHECK(disasm.find("tfetch2D") != std::string::npos);
  CHECK(disasm.find("tf" + std::to_string(kFetchConstant)) !=
        std::string::npos);
  CHECK_FALSE(instructions.empty());
}

TEST_CASE("The fetch reads its scale from the correct constant slot",
          "[integer_scale][translation]") {
  std::string disasm;
  std::vector<DxbcInstruction> instructions =
      TranslateFetchShader(kFetchConstant, &disasm);
  INFO(disasm);

  const uint32_t expected_register = ScaleConstantRegister(kFetchConstant);
  // The whole point of a per-fetch-constant array: slot 6 must not resolve to
  // the register slot 0 lives in.
  REQUIRE(expected_register != ScaleConstantRegister(0));

  bool reads_expected = false;
  for (const DxbcInstruction& instruction : instructions) {
    if (ReadsConstantBufferRegister(instruction, expected_register)) {
      reads_expected = true;
      break;
    }
  }
  INFO("expected cb register " << expected_register << " component "
                               << ScaleConstantComponent(kFetchConstant));
  CHECK(reads_expected);
}

TEST_CASE("The conversion block is guarded without the snap bit",
          "[integer_scale][translation]") {
  std::string disasm;
  std::vector<DxbcInstruction> instructions =
      TranslateFetchShader(kFetchConstant, &disasm);
  INFO(disasm);

  const uint32_t expected_register = ScaleConstantRegister(kFetchConstant);
  const uint32_t kNoSnapMask = (UINT32_C(1) << 26) - 1;

  // The guard: `and` of the scale slot with every bit below the snap bit,
  // immediately followed by the `if` on that result. Zero metadata (or only
  // the snap bit) must leave the sampled value untouched.
  size_t guard_index = SIZE_MAX;
  for (size_t i = 0; i + 1 < instructions.size(); ++i) {
    const DxbcInstruction& instruction = instructions[i];
    if (instruction.opcode != dxbc::Opcode::kAnd ||
        !ReadsConstantBufferRegister(instruction, expected_register)) {
      continue;
    }
    bool masks_snap = false;
    for (uint32_t dword : instruction.dwords) {
      masks_snap |= dword == kNoSnapMask;
    }
    if (masks_snap && instructions[i + 1].opcode == dxbc::Opcode::kIf) {
      guard_index = i + 1;
      break;
    }
  }
  REQUIRE(guard_index != SIZE_MAX);

  std::vector<dxbc::Opcode> body =
      OpcodesBetweenScaleGuard(instructions, guard_index);
  INFO("guarded body size " << body.size());
  auto count = [&](dxbc::Opcode op) {
    size_t n = 0;
    for (dxbc::Opcode b : body) {
      n += b == op;
    }
    return n;
  };
  // Normalized (bit 24) and integer num_format are two branches of one `if`.
  CHECK(count(dxbc::Opcode::kElse) >= 1);
  // Q16 rounding and point sampled integer rounding.
  CHECK(count(dxbc::Opcode::kRoundNE) >= 2);
  // Per-component width and sign fields.
  CHECK(count(dxbc::Opcode::kUBFE) >= 2);
  CHECK(count(dxbc::Opcode::kUToF) >= 1);
}

TEST_CASE("The unsigned-biased decode reads each component's field",
          "[integer_scale][translation][biased]") {
  std::string disasm;
  std::vector<DxbcInstruction> instructions =
      TranslateFetchShader(kFetchConstant, &disasm);
  INFO(disasm);

  const uint32_t expected_register = ScaleConstantRegister(kFetchConstant);
  // One `ubfe` of the slot per written component inside the sign switch (the
  // offset-binary width), before the conversion block's own unpacks.
  size_t switch_index = SIZE_MAX;
  for (size_t i = 0; i < instructions.size(); ++i) {
    if (instructions[i].opcode == dxbc::Opcode::kSwitch) {
      switch_index = i;
      break;
    }
  }
  REQUIRE(switch_index != SIZE_MAX);
  size_t biased_unpacks = 0;
  size_t divides = 0;
  for (size_t i = switch_index; i < instructions.size(); ++i) {
    const DxbcInstruction& instruction = instructions[i];
    if (instruction.opcode == dxbc::Opcode::kUBFE &&
        ReadsConstantBufferRegister(instruction, expected_register)) {
      ++biased_unpacks;
    }
    if (instruction.opcode == dxbc::Opcode::kDiv) {
      ++divides;
    }
    if (instruction.opcode == dxbc::Opcode::kAnd &&
        ReadsConstantBufferRegister(instruction, expected_register)) {
      // The point snap tests bit 26 with its own `and` before sampling; stop
      // only at the conversion block guard, which masks every bit below it.
      bool is_guard = false;
      for (uint32_t dword : instruction.dwords) {
        is_guard |= dword == (UINT32_C(1) << 26) - 1;
      }
      if (is_guard) {
        break;
      }
    }
  }
  CHECK(biased_unpacks == 4);
  CHECK(divides >= 4);
}

TEST_CASE("Only pixel shaders skip the zero rule and fuse mad",
          "[alu][translation]") {
  auto count = [](xenos::ShaderType type, ucode::AluVectorOpcode guest,
                  dxbc::Opcode host) {
    std::string disasm;
    std::vector<DxbcInstruction> instructions =
        TranslateUcode(type, BuildVectorAluUcode(guest), &disasm);
    INFO(disasm);
    CHECK(disasm.find(guest == ucode::AluVectorOpcode::kMad ? "mad" : "add") !=
          std::string::npos);
    return std::count_if(
        instructions.begin(), instructions.end(),
        [host](const DxbcInstruction& i) { return i.opcode == host; });
  };
  // What the guest mad adds over an add, which has neither.
  auto added = [&count](xenos::ShaderType type, dxbc::Opcode host) {
    return count(type, ucode::AluVectorOpcode::kMad, host) -
           count(type, ucode::AluVectorOpcode::kAdd, host);
  };
  // Positions must come out the same in every pass, and 0 * infinity is 0.
  CHECK(added(xenos::ShaderType::kVertex, dxbc::Opcode::kMAd) == 0);
  CHECK(added(xenos::ShaderType::kVertex, dxbc::Opcode::kMul) == 1);
  CHECK(added(xenos::ShaderType::kVertex, dxbc::Opcode::kMovC) == 1);
  CHECK(added(xenos::ShaderType::kPixel, dxbc::Opcode::kMAd) == 1);
  CHECK(added(xenos::ShaderType::kPixel, dxbc::Opcode::kMul) == 0);
  CHECK(added(xenos::ShaderType::kPixel, dxbc::Opcode::kMovC) == 0);
}

namespace {

// Runs the straight-line code between the first multiplication by 2^24 and the
// move to oDepth on `depth`, for instructions on one temporary register.
float RunDepthExport(const std::vector<DxbcInstruction>& code, float depth) {
  union Value {
    uint32_t u;
    float f;
  } r[4] = {};
  r[0].f = depth;
  size_t i = 0;
  auto is_scale = [](const DxbcInstruction& c) {
    Value scale;
    scale.f = 16777216.0f;
    return c.opcode == dxbc::Opcode::kMul && c.dwords.back() == scale.u;
  };
  while (i < code.size() && !is_scale(code[i])) {
    ++i;
  }
  for (; i < code.size(); ++i) {
    const std::vector<uint32_t>& d = code[i].dwords;
    size_t at = 1;
    auto type = [&] { return (d[at] >> 12) & 0xFF; };
    if (code[i].opcode == dxbc::Opcode::kMov &&
        type() != uint32_t(dxbc::OperandType::kTemp)) {
      return r[0].f;
    }
    REQUIRE(type() == uint32_t(dxbc::OperandType::kTemp));
    uint32_t dest = 0;
    while (!((d[at] >> (4 + dest)) & 1)) {
      ++dest;
    }
    at += 2;
    Value s[3] = {};
    for (uint32_t j = 0; at < d.size(); ++j) {
      REQUIRE(j < 3);
      const uint32_t operand = d[at];
      const bool temp = type() == uint32_t(dxbc::OperandType::kTemp);
      const bool vector = (operand & 3) == 2;
      const bool negate = (operand >> 31) && ((d[at + 1] >> 6) & 1);
      at += (operand >> 31) ? 2 : 1;
      if (temp) {
        s[j] = r[(operand >> 4) & 3];
        ++at;
      } else {
        s[j].u = d[at + (vector ? dest : 0)];
        at += vector ? 4 : 1;
      }
      if (negate) {
        s[j].u = code[i].opcode == dxbc::Opcode::kIAdd ? 0u - s[j].u
                                                       : s[j].u ^ 0x80000000u;
      }
    }
    Value& o = r[dest];
    switch (code[i].opcode) {
      case dxbc::Opcode::kMul:
        o.f = s[0].f * s[1].f;
        break;
      case dxbc::Opcode::kAdd:
        o.f = s[0].f + s[1].f;
        break;
      case dxbc::Opcode::kIAdd:
        o.u = s[0].u + s[1].u;
        break;
      case dxbc::Opcode::kRoundNE:
        o.f = std::nearbyintf(s[0].f);
        break;
      case dxbc::Opcode::kEq:
        o.u = s[0].f == s[1].f ? UINT32_MAX : 0;
        break;
      case dxbc::Opcode::kLT:
        o.u = s[0].f < s[1].f ? UINT32_MAX : 0;
        break;
      case dxbc::Opcode::kMovC:
        o = s[0].u ? s[1] : s[2];
        break;
      default:
        FAIL("unexpected opcode " << uint32_t(code[i].opcode));
    }
  }
  FAIL("no depth output");
  return 0.0f;
}

// xe_f32_to_unorm24 and xe_unorm24_to_f32 (metal_edram_msl.cc).
uint32_t PackUnorm24(float depth) {
  uint32_t t = uint32_t(std::nearbyintf(depth * 16777216.0f));
  return t > 0x800000 ? t - 1 : t;
}
float UnpackUnorm24(uint32_t n) {
  return float(n + (n >> 23)) * (1.0f / 16777216.0f);
}

}  // namespace

TEST_CASE("A copied unorm24 depth passes against the depth it came from",
          "[depth_threshold][translation]") {
  // oDepth = max(r0, r0): the export register instead of r3.
  std::vector<uint32_t> ucode =
      BuildVectorAluUcode(ucode::AluVectorOpcode::kMax);
  ucode[3] = uint32_t(ucode::ExportRegister::kPSDepth) | (1u << 15) |
             (1u << 16) | (uint32_t(ucode::AluScalarOpcode::kRetainPrev) << 26);
  DxbcShaderTranslator::Modification mode(0);
  mode.pixel.depth_stencil_mode =
      DxbcShaderTranslator::Modification::DepthStencilMode::kUnorm24Threshold;
  std::string disasm;
  std::vector<DxbcInstruction> code =
      TranslateUcode(xenos::ShaderType::kPixel, ucode, &disasm, mode.value);
  INFO(disasm);
  uint32_t checked = 0;
  auto check = [&](uint32_t n) {
    const float exported = RunDepthExport(code, UnpackUnorm24(n));
    INFO("unorm24 " << n << " exported " << exported);
    // The value itself is kept, and nothing smaller rounds to it - so
    // "exported <= host depth" is "n <= the host depth's unorm24".
    REQUIRE(PackUnorm24(exported) == n);
    if (n) {
      REQUIRE(PackUnorm24(std::nextafterf(exported, 0.0f)) < n);
    }
    ++checked;
  };
  for (uint32_t edge : {0u, 0x200000u, 0x400000u, 0x800000u, 0xFFFFFFu}) {
    for (int32_t n = int32_t(edge) - 40; n <= int32_t(edge) + 40; ++n) {
      if (n >= 0 && n <= 0xFFFFFF) {
        check(uint32_t(n));
      }
    }
  }
  for (uint32_t n = 0; n < 0xFFFFFF; n += 4099) {
    check(n);
  }
  CHECK(checked > 4000);
}

}  // namespace test
}  // namespace gpu
}  // namespace xe
