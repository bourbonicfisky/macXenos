/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_GPU_SHADER_PIXEL_POSITION_H_
#define XENIA_GPU_SHADER_PIXEL_POSITION_H_

#include <array>
#include <cstdint>

#include "xenia/gpu/shader.h"

namespace xe {
namespace gpu {

// Follows the pixel position of PsParamGen through plain copies between
// registers, in the order of the code, so that a texture fetch at exactly that
// position can be told from one at any other coordinates. Whatever isn't
// certain, such as the registers after a label, is not the pixel position.
class ShaderPixelPosition {
 public:
  // At the start, only the register of PsParamGen has it, if there is one.
  void Start(uint32_t param_gen_register) {
    Forget();
    if (param_gen_register < registers_.size()) {
      registers_[param_gen_register] = {kX, kY, kOther, kOther};
    }
  }
  void Forget() { registers_ = {}; }
  // What a block that may be skipped copies is not known after it.
  void StartExec(bool always_executed) { always_executed_ = always_executed; }

  void Alu(const ParsedAluInstruction& instr) {
    // The assembler's mov is max of a register and itself, and its movs is maxs
    // of a component and itself. Both operations read their operands before
    // either stores its result.
    std::array<Value, 4> vector = {}, scalar = {};
    if (always_executed_ && !instr.is_predicated) {
      const InstructionOperand& source = instr.vector_operands[0];
      if (instr.vector_opcode == ucode::AluVectorOpcode::kMax &&
          !instr.vector_and_constant_result.is_clamped && !source.is_negated &&
          source.GetIdenticalComponents(instr.vector_operands[1]) == 0b1111) {
        for (uint32_t i = 0; i < 4; ++i) {
          vector[i] = Get(source, i);
        }
      }
      const InstructionOperand& scalar_source = instr.scalar_operands[0];
      if (instr.scalar_opcode == ucode::AluScalarOpcode::kMaxs &&
          !instr.scalar_result.is_clamped && !scalar_source.is_negated &&
          scalar_source.GetComponent(0) == scalar_source.GetComponent(1)) {
        scalar.fill(Get(scalar_source, 0));
      }
    }
    Store(instr.vector_and_constant_result, vector);
    Store(instr.scalar_result, scalar);
  }
  void Fetch(const InstructionResult& result) { Store(result, {}); }

  // Whether the first two components are X and Y of the pixel position.
  bool IsAt(const InstructionOperand& operand) const {
    return !operand.is_negated && Get(operand, 0) == kX && Get(operand, 1) == kY;
  }

 private:
  enum Value : uint8_t { kOther, kX, kY };

  Value Get(const InstructionOperand& operand, uint32_t component) const {
    const SwizzleSource swizzle = operand.GetComponent(component);
    if (operand.storage_source != InstructionStorageSource::kRegister ||
        operand.storage_addressing_mode != InstructionStorageAddressingMode::kAbsolute ||
        operand.storage_index >= registers_.size() || swizzle > SwizzleSource::kW) {
      return kOther;
    }
    return registers_[operand.storage_index][uint32_t(swizzle)];
  }

  void Store(const InstructionResult& result, const std::array<Value, 4>& values) {
    if (result.storage_target != InstructionStorageTarget::kRegister ||
        !result.GetUsedWriteMask()) {
      return;
    }
    if (result.storage_addressing_mode != InstructionStorageAddressingMode::kAbsolute ||
        result.storage_index >= registers_.size()) {
      Forget();
      return;
    }
    for (uint32_t i = 0; i < 4; ++i) {
      if (result.GetUsedWriteMask() & (1u << i)) {
        const SwizzleSource swizzle = result.components[i];
        registers_[result.storage_index][i] =
            swizzle <= SwizzleSource::kW ? values[uint32_t(swizzle)] : kOther;
      }
    }
  }

  std::array<std::array<Value, 4>, 64> registers_ = {};
  bool always_executed_ = true;
};

}  // namespace gpu
}  // namespace xe

#endif  // XENIA_GPU_SHADER_PIXEL_POSITION_H_
