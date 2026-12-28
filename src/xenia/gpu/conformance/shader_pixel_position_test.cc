/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Which registers the translator takes for the pixel position, so that a scaled
// fetch at it reads the pixel's own texel and any other fetch is left alone.

#include "xenia/gpu/shader_pixel_position.h"

#include "third_party/catch/include/catch.hpp"

namespace xe {
namespace gpu {
namespace test {
namespace {

using S = SwizzleSource;

InstructionOperand Register(uint32_t index, S x, S y, bool absolute = true) {
  InstructionOperand operand;
  operand.storage_index = index;
  operand.is_absolute_value = absolute;
  operand.component_count = 2;
  operand.components[0] = x;
  operand.components[1] = y;
  return operand;
}

InstructionResult To(uint32_t index, uint32_t mask) {
  InstructionResult result;
  result.storage_target = InstructionStorageTarget::kRegister;
  result.storage_index = index;
  result.original_write_mask = mask;
  return result;
}

ParsedAluInstruction Mov(uint32_t to, uint32_t mask, InstructionOperand from) {
  ParsedAluInstruction instr;
  instr.vector_opcode = ucode::AluVectorOpcode::kMax;
  instr.vector_and_constant_result = To(to, mask);
  instr.vector_operand_count = 2;
  instr.vector_operands[0] = instr.vector_operands[1] = from;
  return instr;
}

ParsedAluInstruction Movs(uint32_t to, uint32_t mask, uint32_t from, S component) {
  ParsedAluInstruction instr;
  instr.scalar_opcode = ucode::AluScalarOpcode::kMaxs;
  instr.scalar_result = To(to, mask);
  instr.scalar_operand_count = 1;
  instr.scalar_operands[0] = Register(from, component, component);
  return instr;
}

constexpr uint32_t kParamGen = 6;

ShaderPixelPosition Started() {
  ShaderPixelPosition position;
  position.Start(kParamGen);
  return position;
}

}  // namespace

TEST_CASE("Pixel position: only the PsParamGen register at the start",
          "[shader][draw_resolution_scale]") {
  ShaderPixelPosition position = Started();
  CHECK(position.IsAt(Register(kParamGen, S::kX, S::kY)));
  CHECK_FALSE(position.IsAt(Register(kParamGen, S::kY, S::kX)));
  // ZW are the point coordinates.
  CHECK_FALSE(position.IsAt(Register(kParamGen, S::kZ, S::kW)));
  CHECK_FALSE(position.IsAt(Register(0, S::kX, S::kY)));
  position.Start(UINT32_MAX);
  CHECK_FALSE(position.IsAt(Register(kParamGen, S::kX, S::kY)));
}

TEST_CASE("Pixel position: followed through the copies of Halo: Reach",
          "[shader][draw_resolution_scale]") {
  // max r0.xy__, r_abs[6].xyyy and tfetch2D r1, r0.xy
  ShaderPixelPosition position = Started();
  position.Alu(Mov(0, 0b0011, Register(kParamGen, S::kX, S::kY)));
  CHECK(position.IsAt(Register(0, S::kX, S::kY)));
  // maxs r1.x___, r_abs[6].yy, maxs r1._y__, r_abs[6].xx and tfetch2D r7, r1.yx
  position.Alu(Movs(1, 0b0001, kParamGen, S::kY));
  CHECK_FALSE(position.IsAt(Register(1, S::kY, S::kX)));
  position.Alu(Movs(1, 0b0010, kParamGen, S::kX));
  CHECK(position.IsAt(Register(1, S::kY, S::kX)));
  // A fetch may replace its own coordinates.
  position.Fetch(To(1, 0b1001));
  CHECK_FALSE(position.IsAt(Register(1, S::kY, S::kX)));
  CHECK(position.IsAt(Register(0, S::kX, S::kY)));
}

TEST_CASE("Pixel position: lost with any other operation",
          "[shader][draw_resolution_scale]") {
  const InstructionOperand source = Register(kParamGen, S::kX, S::kY);
  ParsedAluInstruction other = Mov(0, 0b0011, source);
  SECTION("max of two registers") { other.vector_operands[1].storage_index = 2; }
  SECTION("add") { other.vector_opcode = ucode::AluVectorOpcode::kAdd; }
  SECTION("clamped") { other.vector_and_constant_result.is_clamped = true; }
  SECTION("negated") {
    other.vector_operands[0].is_negated = other.vector_operands[1].is_negated = true;
  }
  SECTION("predicated") { other.is_predicated = true; }
  SECTION("to a relative register") {
    other.vector_and_constant_result.storage_addressing_mode =
        InstructionStorageAddressingMode::kLoopRelative;
  }
  ShaderPixelPosition position = Started();
  position.Alu(Mov(0, 0b0011, source));
  REQUIRE(position.IsAt(Register(0, S::kX, S::kY)));
  position.Alu(other);
  CHECK_FALSE(position.IsAt(Register(0, S::kX, S::kY)));
}

TEST_CASE("Pixel position: not known after code that may be skipped",
          "[shader][draw_resolution_scale]") {
  const ParsedAluInstruction copy = Mov(0, 0b0011, Register(kParamGen, S::kX, S::kY));
  ShaderPixelPosition position = Started();
  position.StartExec(false);
  position.Alu(copy);
  CHECK_FALSE(position.IsAt(Register(0, S::kX, S::kY)));
  position.StartExec(true);
  position.Alu(copy);
  CHECK(position.IsAt(Register(0, S::kX, S::kY)));
  // A label or a loop.
  position.Forget();
  CHECK_FALSE(position.IsAt(Register(0, S::kX, S::kY)));
  CHECK_FALSE(position.IsAt(Register(kParamGen, S::kX, S::kY)));
}

}  // namespace test
}  // namespace gpu
}  // namespace xe
