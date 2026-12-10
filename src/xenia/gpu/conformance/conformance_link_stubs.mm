/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Definitions the lean conformance closure needs from translation units it
// does not link (command_processor.cc and metal_provider.mm each pull the
// monolithic GPU and UI closures).

#import <Metal/Metal.h>

#include "xenia/gpu/command_processor.h"
#include "xenia/ui/metal/metal_provider.h"

// Translator cvars the durable cache identity (metal_pipeline_storage.mm)
// reads. Their owners (render_target_cache.cc, dxbc_shader_translator*.cc) are
// not in this closure; defaults match production.
DEFINE_bool(draw_resolution_scaled_texture_offsets, true,
            "Conformance stub; see render_target_cache.cc.", "GPU");
DEFINE_bool(use_fuzzy_alpha_epsilon, false,
            "Conformance stub; see dxbc_shader_translator_om.cc.", "GPU");
DEFINE_bool(dxbc_assume_unsigned_fetches, false,
            "Conformance stub; see dxbc_shader_translator.cc.", "GPU");
DEFINE_bool(dxbc_switch, true,
            "Conformance stub; see dxbc_shader_translator.cc.", "GPU");

namespace xe {
namespace gpu {

// The guest RAM write watch is a live diagnostic; no test arms it.
bool GuestRamWatchOverlaps(uint32_t base, uint32_t length) { return false; }

}  // namespace gpu

namespace ui {
namespace metal {

// The tests run on the system default device (no metal_device selection).
void* MetalProvider::SelectedDevice() {
  static id<MTLDevice> s_device = MTLCreateSystemDefaultDevice();
  return (__bridge void*)s_device;
}

}  // namespace metal
}  // namespace ui
}  // namespace xe
