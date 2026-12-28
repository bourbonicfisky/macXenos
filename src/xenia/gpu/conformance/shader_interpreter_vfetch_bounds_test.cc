/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/conformance/test_shared_physical_memory.h"
#include "xenia/gpu/shader_interpreter.h"

#include <cstdint>
#include <cstring>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/register_file.h"
#include "xenia/gpu/shared_memory.h"
#include "xenia/gpu/ucode.h"
#include "xenia/gpu/xenos.h"
#include "xenia/memory.h"

namespace xe {
namespace gpu {
namespace test {

namespace {

// Minimal vertex shader with one kExecEnd containing one vfetch_full:
//   vfetch r1.xyzw, r0.x, vf0, format=32_32_32_32_FLOAT, stride=4
void BuildSingleVfetchShader(uint32_t ucode[6], uint32_t stride_dwords) {
  std::memset(ucode, 0, sizeof(uint32_t) * 6);
  // CF 0: kExecEnd (opcode=2), address=1, count=1, sequence=0b01 (fetch).
  ucode[0] = 1u | (1u << 12) | (1u << 16);
  ucode[1] = static_cast<uint32_t>(ucode::ControlFlowOpcode::kExecEnd) << 12;
  ucode[2] = 0u;

  // Instruction 1 (dwords 3..5): VertexFetchInstruction.
  const uint32_t dst_swiz_xyzw = 0u | (1u << 3) | (2u << 6) | (3u << 9);
  ucode[3] = static_cast<uint32_t>(ucode::FetchOpcode::kVertexFetch) |
             (1u << 12) |  // dst_reg = r1
             (1u << 19);   // must_be_one
  ucode[4] = dst_swiz_xyzw |
             (static_cast<uint32_t>(
                  xenos::VertexFormat::k_32_32_32_32_FLOAT)
              << 16);
  ucode[5] = stride_dwords & 0xFFu;
}

void SetVertexFetchConstant(RegisterFile& regs, uint32_t byte_address,
                            uint32_t size_dwords) {
  xenos::xe_gpu_vertex_fetch_t vf = {};
  vf.type = xenos::FetchConstantType::kVertex;
  vf.address = byte_address >> 2;
  vf.endian = xenos::Endian::kNone;
  vf.size = size_dwords;
  regs[XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0] = vf.dword_0;
  regs[XE_GPU_REG_SHADER_CONSTANT_FETCH_00_1] = vf.dword_1;
}

}  // namespace

TEST_CASE("ShaderInterpreter clamps vertex fetches to 512 MiB physical memory",
          "[gpu][shader_interpreter]") {
  // The process has one Memory: a second one can't install its fault handler.
  Memory* const memory_ptr = conformance::TestPhysicalMemory();
  REQUIRE(memory_ptr);
  Memory& memory = *memory_ptr;

  RegisterFile regs;
  uint32_t ucode[6];
  BuildSingleVfetchShader(ucode, 4);

  ShaderInterpreter interpreter(regs, memory);
  interpreter.SetShader(xenos::ShaderType::kVertex, ucode);

  SECTION("Out-of-range fetch constant address returns zeros without faulting") {
    // Regression for Viva Pinata 2x crash: fetch constant pointing to
    // 0x8A000000 (past 512 MiB physical memory) during ComputeDrawOverwrite.
    SetVertexFetchConstant(regs, 0x8A000000u, 64u);
    interpreter.temp_registers()[0] = 0.0f;
    interpreter.temp_registers()[4] = 99.0f;
    interpreter.temp_registers()[5] = 99.0f;
    interpreter.temp_registers()[6] = 99.0f;
    interpreter.temp_registers()[7] = 99.0f;

    interpreter.Execute();

    REQUIRE(interpreter.temp_registers()[4] == 0.0f);
    REQUIRE(interpreter.temp_registers()[5] == 0.0f);
    REQUIRE(interpreter.temp_registers()[6] == 0.0f);
    REQUIRE(interpreter.temp_registers()[7] == 0.0f);
  }

  SECTION("Fetch straddling 512 MiB boundary reads valid prefix and zeroes tail") {
    const uint32_t base = SharedMemory::kBufferSize - 8u;
    float* tail = memory.TranslatePhysical<float*>(base);
    const float saved[2] = {tail[0], tail[1]};
    tail[0] = 1.25f;
    tail[1] = -3.5f;

    SetVertexFetchConstant(regs, base, 16u);
    interpreter.temp_registers()[0] = 0.0f;
    interpreter.Execute();
    tail[0] = saved[0];
    tail[1] = saved[1];

    REQUIRE(interpreter.temp_registers()[4] == 1.25f);
    REQUIRE(interpreter.temp_registers()[5] == -3.5f);
    REQUIRE(interpreter.temp_registers()[6] == 0.0f);
    REQUIRE(interpreter.temp_registers()[7] == 0.0f);
  }
}

}  // namespace test
}  // namespace gpu
}  // namespace xe
