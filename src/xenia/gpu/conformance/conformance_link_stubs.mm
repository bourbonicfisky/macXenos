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
#include "xenia/gpu/metal/metal_texture_enhancement.h"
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
// Read by metal4_pipelines.mm.
DEFINE_bool(metal4, false, "Conformance stub; see metal_provider.mm.", "GPU");

namespace xe {
namespace gpu {

// The guest RAM write watch is a live diagnostic; no test arms it.
bool GuestRamWatchOverlaps(uint32_t base, uint32_t length) { return false; }

namespace metal {

// Experimental texture enhancement is inactive in L0/L1 GPU conformance.
struct TextureEnhancement::Impl {};
TextureEnhancement::TextureEnhancement() = default;
TextureEnhancement::~TextureEnhancement() = default;
void TextureEnhancement::SetTitle(uint32_t, const std::string&) {}
bool TextureEnhancement::Candidate(const xenos::xe_gpu_texture_fetch_t&,
                                   bool) const {
  return false;
}
void TextureEnhancement::Observe(uint32_t, const xenos::xe_gpu_texture_fetch_t&,
                                 void*) {}
void TextureEnhancement::ForgetSlot(uint32_t) {}
bool TextureEnhancement::HasReplacement(uint32_t) const { return false; }
void TextureEnhancement::NoteSamplingRejected(
    uint32_t, const xenos::xe_gpu_texture_fetch_t&) {}
void TextureEnhancement::SetRetire(std::function<void(uint32_t, void*)>) {}
uint32_t TextureEnhancement::Select(uint32_t original,
                                    const xenos::xe_gpu_texture_fetch_t&, void*,
                                    const std::function<uint32_t(void*)>&,
                                    std::vector<void*>&, bool) {
  return original;
}
void TextureEnhancement::AppendTextures(std::vector<void*>&) const {}
void TextureEnhancement::Clear(const std::function<void(uint32_t)>&,
                               const std::function<void(void*)>&) {}

}  // namespace metal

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
