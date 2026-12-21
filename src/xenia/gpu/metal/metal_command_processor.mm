/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */


#include <dispatch/dispatch.h>

#include "xenia/gpu/metal/metal_cp_internal.h"

DEFINE_bool(
    metal_present_format_convert, true,
    "When the selected swap source's pixel format differs from the guest "
    "output format, convert it per-channel instead of replicating the red "
    "channel. Enabled by default: the red-replication path was a debug "
    "visualization that a real title reaches -- Halo 3 presents an "
    "RGBA16Float source for every swap, and its guest image is fully "
    "chromatic, so it was being flattened to grey. Set false to restore the "
    "previous output exactly.",
    "GPU");
// Without this, the flip above reaches NOBODY who has already launched Xenia:
// the config file persists every cvar, so a stored `false` -- written while
// false was the default -- wins over the new compiled default. Measured, not
// assumed: the first default-on run still reported the cvar as false.
//
// UPDATE_from_bool migrates configs that still hold the OLD DEFAULT while
// preserving any value a user chose deliberately, which is exactly the intent
// here: adopt the fix, but never override someone who turned it off on purpose.
UPDATE_from_bool(metal_present_format_convert, 2026, 7, 29, 13, false);

DEFINE_bool(
    metal_pass_attachments_by_use, true,
    "Bind a Metal draw pass's colour, depth and stencil attachments only when "
    "a draw in the pass can read or write them, so the Apple GPU skips the "
    "tile load and store of untouched attachments (mostly the stencil plane "
    "of passes that never test stencil). The set is learned per pass so pass "
    "boundaries stay where they were; attachment contents are unchanged. "
    "Promoted 2026-10-03 (Just Cause 2 at 2x2 draw scale 10.5 -> 10.8 fps on "
    "an M4, corpus identical). XE_METAL_PASS_ATTACHMENTS=0/1 overrides this "
    "setting; XE_METAL_PASS_ATTACHMENTS_LEGACY=1 forces the bind-everything "
    "policy.",
    "GPU");

DEFINE_string(
    metal_memexport_raster_mode, "auto",
    "Experimental: route memory exports from vertex shaders that also "
    "rasterize (the exports of a draw that has a render target bound). "
    "Required by titles that copy data through such draws, for example Child "
    "of Eden's video decoder; costs about 13% more GPU submissions per frame "
    "on Viva Pinata. auto: only for titles that set metal_memexport_raster "
    "(their built-in config). on: every title. off: none. "
    "XE_METAL_MEMEXPORT_RASTER=0/1 overrides.",
    "GPU");
DEFINE_uint32(
    metal_max_in_flight, 0,
    "Metal: cap on command-buffer submissions in flight (0 = default 16). "
    "The XE_METAL_MAX_IN_FLIGHT environment variable overrides it, and "
    "metal_serialize_submissions forces 1.",
    "GPU");
DEFINE_bool(
    metal_serialize_submissions, false,
    "Metal: finish each GPU submission before the next one starts (one in "
    "flight). Diagnostic; costs frame rate wherever the GPU and CPU would "
    "otherwise overlap (M1 Max Rise of the Tomb Raider 30 -> 21 fps).",
    "GPU");
DEFINE_bool(
    metal_completion_wait_exports, false,
    "Metal: before the guest sees a completion signal (interrupt or "
    "end-of-pipe event), wait for the GPU when memory exports are still "
    "pending in the open submission. Made Rise of the Tomb Raider's "
    "whole-frame flashes rarer on M4 Macs but not on an M5 Max or M2 Max; "
    "that title now uses metal_eager_publish_title instead. M4 Macs keep 30 "
    "fps there, an M1 Max drops from 30 to about 22.",
    "GPU");

DEFINE_bool(
    metal_memexport_pixel, true,
    "Route memory exports from pixel shaders (Halo: Reach). They write "
    "through the same shared-memory buffer as vertex exports and only cost "
    "anything on draws whose pixel shader exports. A draw whose vertex shader "
    "also exports additionally needs metal_memexport_raster_mode. "
    "XE_METAL_MEMEXPORT_PIXEL=0/1 overrides.",
    "GPU");

DEFINE_transient_bool(
    metal_memexport_raster, false,
    "Per-title hint for metal_memexport_raster_mode = auto, set by the "
    "built-in config of titles that need rasterizing memory exports (Child "
    "of Eden).",
    "GPU");
DEFINE_bool(
    metal_quad_lists_as_triangles, true,
    "Draw quad lists as triangle lists (two triangles per quad) instead of "
    "through the Metal "
    "object+mesh geometry pipelines. On the M1 Max with macOS 27 the mesh "
    "quad pipelines made the GPU abort Red Dead Redemption's command buffers "
    "(\"Insufficient Memory\") about a thousand times a session. Turn off "
    "only to troubleshoot a rendering problem. XE_METAL_QUAD_CONVERT=0/1 "
    "overrides this setting.",
    "GPU");
DEFINE_bool(
    metal_point_sprite_vs_expansion, true,
    "Draw point sprites by expanding each point into two triangles in the "
    "vertex shader instead of through the Metal object+mesh geometry "
    "pipelines. On the M1 Max with macOS 27 the mesh pipelines made the GPU "
    "abort command buffers (\"Insufficient Memory\") and cost Banjo-Kazooie "
    "a third of its frame rate. Turn off only to troubleshoot a rendering "
    "problem. XE_METAL_POINT_VS=0/1 overrides this setting.",
    "GPU");
DEFINE_bool(
    metal_geometry_payload_guard, true,
    "On Apple GPUs older than Apple9 (M1, M2), give the Metal object+mesh "
    "geometry emulation (rectangle lists) fewer primitives per object "
    "threadgroup when their vertices would fill the 16 KB payload to the top. "
    "A full payload drew 2006 FIFA World Cup's crowd as long green and black "
    "streaks on an M1 Max. Turn off only to troubleshoot a rendering "
    "problem. XE_METAL_GEO_PAYLOAD_GUARD=0/1 overrides this setting.",
    "GPU");
DEFINE_bool(
    metal_msaa_clear_fold, true,
    "Draw the Xbox 360's 2x/4x MSAA fast clears straight into the matching "
    "1x view of the same EDRAM instead of copying the whole surface out and "
    "back for each clear. Large speedup in titles that clear MSAA buffers "
    "often (Gears of War 3: 18 -> 30 fps on an M4); no visual change is "
    "intended - clears it cannot prove identical take the old path. Turn off "
    "only to troubleshoot a rendering problem. XE_METAL_MSAA_CLEAR_FOLD=0/1 "
    "overrides this setting.",
    "GPU");

DEFINE_string(
    metal_unwritten_interpolators, "auto",
    "What a pixel shader reads from an interpolator its vertex shader never "
    "wrote, for draws whose vertex shader writes none (a position-only quad "
    "drawn with a leftover pixel shader). The Xbox 360 leaves the value "
    "undefined. off: zero, as the reference renderer does. on: 0.5, which "
    "fixes Resident Evil 5's flickering shadows but changes Halo 3's "
    "lighting. auto: 0.5 only for titles whose built-in config sets "
    "metal_unwritten_interpolators_title.",
    "GPU");
DEFINE_transient_bool(
    metal_unwritten_interpolators_title, false,
    "Per-title hint for metal_unwritten_interpolators = auto, set by the "
    "built-in config of titles that need the 0.5 fill (Resident Evil 5).",
    "GPU");

DEFINE_string(
    metal_completion_wait, "auto",
    "Wait for the GPU to finish pending resolves before the guest sees a "
    "completion signal (interrupt or end-of-pipe event), instead of only "
    "submitting them. Fixes Mass Effect's one-frame colour wrap on the Earth "
    "shot, but stops the CPU and GPU from overlapping, which cost most titles "
    "a third of their frame rate (Red Dead Redemption 27 -> 12 fps on an M1 "
    "Max). auto: only for titles whose built-in config sets "
    "metal_completion_wait_title. on: every title. off: none. "
    "XE_METAL_EXPOSURE_WAIT=0/1 overrides.",
    "GPU");
DEFINE_transient_bool(
    metal_eager_publish_title, false,
    "Per-title hint, set by the built-in config of titles that need it (Rise "
    "of the Tomb Raider): copy GPU-written memory back to guest RAM at swaps "
    "and fence packets instead of on first access, the same state as "
    "XE_METAL_LAZY_PUBLISH=0. Applied when the title starts.",
    "GPU");
DEFINE_transient_bool(
    metal_completion_wait_title, false,
    "Per-title hint for metal_completion_wait = auto, set by the built-in "
    "config of titles that need it (Mass Effect).",
    "GPU");
DEFINE_transient_bool(
    metal_rect_vs_title_off, false,
    "Per-title hint: skip rectangle lists instead of expanding them in the "
    "vertex shader on GPUs without Metal 3 (Radeon Pro 580X), for a title's "
    "built-in config. No title sets it since the RDR 580X hang was fixed "
    "(MSAA depth pack stencil). XE_METAL_RECT_VS=1 overrides.",
    "GPU");
DEFINE_transient_bool(
    metal_rect_vs_discrete_title_on, false,
    "Per-title hint: expand rectangle lists in the vertex shader instead of "
    "MSC object+mesh geometry pipelines on non-Apple (AMD) GPUs even when "
    "Metal 3 is supported (fixes AMD GFX10 driver Internal Error / SIGBUS "
    "crashes in Grand Theft Auto V). No effect on Apple Silicon. "
    "XE_METAL_RECT_VS=0/1 overrides.",
    "GPU");

DEFINE_bool(
    metal_texture_integer_scale, true,
    "Restore the guest's integer range for texture fetches whose fetch "
    "constant declares an integer num_format on a fixed-point format. The host "
    "view samples normalized, so without this the guest receives [0, 1] where "
    "it asked for unnormalized units. Enabled by default: Just Cause 2 fetches "
    "a per-texel light/material index table this way and truncates the result "
    "into the address register, so normalized delivery collapsed every index "
    "to 0 and pinned the whole per-texel selection to one constant. Also "
    "carries the rest of upstream's fixed texture conversion: unsigned-biased "
    "components decode as offset binary (an 8-bit 128 returns 0), normalized "
    "unsigned components round to 16 fractional bits, and point sampled "
    "fetches snap to texel centers and reconstruct 4 to 7 bit components. Set "
    "false to restore the behavior before any of these exactly.",
    "GPU");
// Same hazard the presentation flip hit and measured: the config persists every
// cvar, so a stored `false` -- written while false was the default -- beats a
// new compiled default, and the flip would reach nobody who has already
// launched. UPDATE_from_bool migrates configs still holding the OLD DEFAULT
// while preserving a value the user chose deliberately.
UPDATE_from_bool(metal_texture_integer_scale, 2026, 7, 30, 13, false);

DEFINE_bool(
    metal_guest_gamma_ramp, true,
    "Apply the guest's standard 256-entry gamma ramp to the presented guest "
    "output on Metal. Enabled by default: five calibrated titles program a "
    "complete non-identity ramp that is present at every swap, and ignoring it "
    "presented an untransformed image. Set false to restore the previous "
    "output exactly -- no ramp buffer is created, no upload occurs, and the "
    "swap source reaches the mailbox by the same blit as before.",
    "GPU");
// The compiled default alone reaches nobody who has already launched Xenia --
// measured during the C2-a promotion, where a persisted `false` beat a new
// `true` default. The hour is deliberately LATER than the C2-a update
// (2026-07-29 13) so configs that recorded this cvar as false while it was
// experimental also adopt the promoted default; a value a user set on purpose
// is still preserved.
UPDATE_from_bool(metal_guest_gamma_ramp, 2026, 7, 29, 14, false);
DEFINE_bool(
    metal_pwl_gamma, true,
    "Apply the guest's piecewise-linear gamma ramp when DC_LUTA_CONTROL selects "
    "it (value 3, an 8-step increment over a 10-bit input; Halo 3). false "
    "presents those titles without a ramp, the pre-2026-10-10 behavior.",
    "GPU");

namespace xe {
namespace gpu {
namespace metal {


thread_local int tls_pacing_wait_site = -1;
std::atomic<uint64_t> g_pacing_wait_site_ns[kPacingWaitSiteCount];

namespace {
// Bytes per pixel (per sample) an attachment of this MTLPixelFormat loads or
// stores on a tile boundary. Combined depth/stencil counts its depth plane
// here; the stencil plane is 1 byte and accounted separately (Apple GPUs store
// the two planes apart, and Metal binds them apart).
inline uint32_t AttachmentBytesPerPixel(MTLPixelFormat format) {
  switch (format) {
    case MTLPixelFormatA8Unorm:
    case MTLPixelFormatR8Unorm:
    case MTLPixelFormatR8Snorm:
    case MTLPixelFormatR8Uint:
    case MTLPixelFormatR8Sint:
    case MTLPixelFormatStencil8:
      return 1;
    case MTLPixelFormatR16Unorm:
    case MTLPixelFormatR16Snorm:
    case MTLPixelFormatR16Uint:
    case MTLPixelFormatR16Sint:
    case MTLPixelFormatR16Float:
    case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatRG8Snorm:
    case MTLPixelFormatRG8Uint:
    case MTLPixelFormatRG8Sint:
    case MTLPixelFormatB5G6R5Unorm:
    case MTLPixelFormatA1BGR5Unorm:
    case MTLPixelFormatABGR4Unorm:
    case MTLPixelFormatBGR5A1Unorm:
    case MTLPixelFormatDepth16Unorm:
      return 2;
    case MTLPixelFormatRGBA16Unorm:
    case MTLPixelFormatRGBA16Snorm:
    case MTLPixelFormatRGBA16Uint:
    case MTLPixelFormatRGBA16Sint:
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRG32Uint:
    case MTLPixelFormatRG32Sint:
    case MTLPixelFormatRG32Float:
      return 8;
    case MTLPixelFormatRGBA32Uint:
    case MTLPixelFormatRGBA32Sint:
    case MTLPixelFormatRGBA32Float:
      return 16;
    default:
      // RGBA8/BGRA8 (+sRGB), RG16*, R32*, RGB10A2, RG11B10, RGB9E5,
      // Depth32Float, Depth32Float_Stencil8 (depth plane).
      return 4;
  }
}


constexpr uint32_t kSystemViewEntryCount = 3;

// Texture view slots: one per live host texture view (legacy cache entries,
// shared-cache swizzle/sign views, render-target and resolve views). 4096 was
// exhausted by GTA IV's streamed set once the shared route kept its textures
// alive (every legacy lookup then untiled with no slot to keep the result:
// 42 ms/frame); both caches shed LRU entries as the headroom goes, so the
// size bounds the resident working set, not correctness. 16 bytes a slot.
constexpr uint32_t kViewBindlessHeapSlots = 16384;
// Unique samplers (one slot each, never evicted; the space is bounded by the
// sampler parameters). D3D12's heap holds 2000 and rolls over; 256 was hit in
// long sessions, turning every later new sampler into a skipped draw. Clamped
// to the device's argument-buffer sampler limit at heap creation.
constexpr uint32_t kSamplerBindlessHeapSlots = 2048;
// Per-draw constants for a whole open submission must fit: a frame of ~10k
// draws (NBA 2K11's arena light show) filled 32 MB inside one submission and
// dropped ~700k draws a session (sysconst-alloc), since ArenaAllocate can only
// wait for committed submissions.
constexpr uint32_t kUploadArenaSize = 128u * 1024 * 1024;
constexpr uint32_t kUploadArenaSizeLowMemory = 64u * 1024 * 1024;
// XE_METAL_ARENA_SIZE=<bytes>: ring-stress override — a small ring forces
// constant wrapping/reclaim pressure in trace replay, turning any ring
// lifetime bug into a deterministic headless corruption vs the baselines.
// On 8 GB unified-memory Macs (recommendedMaxWorkingSetSize <= 6 GiB), default
// to 64 MiB to save 64 MiB of pinned write-combined unified RAM.
inline uint32_t UploadArenaSize(void* device_ptr) {
  if (const char* v = std::getenv("XE_METAL_ARENA_SIZE"); v && v[0]) {
    return uint32_t(strtoul(v, nullptr, 10));
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_ptr;
  constexpr uint64_t kSixGiB = 6ull * 1024ull * 1024ull * 1024ull;
  if (device && device.hasUnifiedMemory &&
      device.recommendedMaxWorkingSetSize > 0 &&
      device.recommendedMaxWorkingSetSize <= kSixGiB) {
    return kUploadArenaSizeLowMemory;
  }
  return kUploadArenaSize;
}


}  // namespace

MetalCommandProcessor::MetalCommandProcessor(
    MetalGraphicsSystem* graphics_system, kernel::KernelState* kernel_state)
    : CommandProcessor(graphics_system, kernel_state) {}
MetalCommandProcessor::~MetalCommandProcessor() = default;

bool MetalCommandProcessor::GetOrCreateSamplerSlot(uint64_t key, uint32_t* out_slot) {
  *out_slot = 0;
  for (uint32_t i = 0; i < kSamplerMruEntries; ++i) {
    if (sampler_mru_[i].slot && sampler_mru_[i].key == key) {
      *out_slot = sampler_mru_[i].slot;
      return true;
    }
  }
  auto it = sampler_slot_cache_.find(key);
  if (it != sampler_slot_cache_.end()) {
    const uint32_t slot = it->second;
    sampler_mru_[sampler_mru_next_++ & (kSamplerMruEntries - 1)] = {key, slot};
    *out_slot = slot;
    return true;
  }
  if (next_sampler_slot_ >= sampler_heap_slots_ || !sampler_bindless_heap_) {
    static bool s_full_logged = false;
    if (!s_full_logged) {
      s_full_logged = true;
      XELOGE("MetalCommandProcessor: sampler heap full ({} unique samplers)",
             sampler_heap_slots_);
    }
    return false;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)
      static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider())
          ->device();
  MTLSamplerDescriptor* d = [[MTLSamplerDescriptor alloc] init];
  const uint32_t aniso =
      ((draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1) &&
       !metal::MetalScaledAnisotropyEnabled())
          ? 0u
          : uint32_t((key >> 15) & 7);
  const uint32_t border =
      uint32_t((key >> metal::kMetalSamplerKeyBorderShift) & 3);
  const bool force_bc_w_to_max =
      ((key >> metal::kMetalSamplerKeyForceBcWShift) & 1) != 0;
  const uint32_t mip_min_level = uint32_t((key >> 20) & 15);
  const bool base_map = ((key >> 24) & 1) != 0;
  const bool legacy = ((key >> 25) & 1) != 0;
  // Maximum level (D3D12 MaxLOD); 0 = unset (the pre-MINMIP key).
  const uint32_t mip_max_level = uint32_t((key >> 26) & 15);
  auto minmag = [](uint32_t f) {
    // TextureFilter: 0=point, 1=linear, 2=base-map (no mip; min/mag linear
    // gives the least-surprising look), 3 resolved before packing.
    return f == 0 ? MTLSamplerMinMagFilterNearest
                  : MTLSamplerMinMagFilterLinear;
  };
  uint32_t mip = uint32_t((key >> 4) & 3);
  if (legacy) {
    d.magFilter = minmag(uint32_t(key & 3));
    d.minFilter = minmag(uint32_t((key >> 2) & 3));
    d.mipFilter = mip == 1 ? MTLSamplerMipFilterLinear
                           : (mip == 0 ? MTLSamplerMipFilterNearest
                                       : MTLSamplerMipFilterNotMipmapped);
    if (aniso) {
      d.maxAnisotropy = std::min(16u, 1u << (aniso - 1));
    }
  } else if (aniso) {
    // Shared contract: anisotropic filtering is always linear min/mag/mip.
    d.magFilter = MTLSamplerMinMagFilterLinear;
    d.minFilter = MTLSamplerMinMagFilterLinear;
    d.mipFilter = MTLSamplerMipFilterLinear;
    d.maxAnisotropy = std::min(16u, 1u << (aniso - 1));
  } else {
    d.magFilter = minmag(uint32_t(key & 3));
    d.minFilter = minmag(uint32_t((key >> 2) & 3));
    d.mipFilter = mip == 1 ? MTLSamplerMipFilterLinear
                           : MTLSamplerMipFilterNearest;
  }
  // LOD range: the host texture holds levels 0..max, so the guest's minimum
  // level is a sampler clamp (D3D12 MinLOD). Base-map pins sampling to that
  // level (D3D12 MaxLOD = MinLOD, +0.25 with point mip filtering so
  // magnification vs minification is preserved).
  d.lodMinClamp = legacy ? 0.0f : float(mip_min_level);
  if (base_map && !legacy) {
    d.lodMaxClamp = float(mip_min_level) + (aniso ? 0.0f : 0.25f);
    if (!aniso) {
      d.mipFilter = MTLSamplerMipFilterNearest;
    }
  } else if (!legacy && mip_max_level) {
    d.lodMaxClamp = float(mip_max_level);
  }
  // Border colour per the shared contract (metal_sampler_contract.h):
  // ABGR black/white and the force_bc_w_to_max alpha forcing are exact;
  // the YCbCr blacks decay to black luma with the contract's alpha (Metal
  // has no custom border colours) and are counted as approximated.
  {
    const metal::MetalSamplerBorderDecision decision =
        metal::DecideMetalSamplerBorder(xenos::BorderColor(border),
                                        force_bc_w_to_max);
    switch (decision.border) {
      case metal::MetalSamplerBorder::kOpaqueWhite:
        d.borderColor = MTLSamplerBorderColorOpaqueWhite;
        break;
      case metal::MetalSamplerBorder::kOpaqueBlack:
        d.borderColor = MTLSamplerBorderColorOpaqueBlack;
        break;
      case metal::MetalSamplerBorder::kTransparentBlack:
      default:
        d.borderColor = MTLSamplerBorderColorTransparentBlack;
        break;
    }
    if (decision.approximated) {
      static uint32_t s_approximated_logs = 0;
      if (s_approximated_logs++ < 8) {
        XELOGW(
            "MetalSamplerBorderApprox: YCbCr border colour {} has no Metal "
            "border colour; using {} black (alpha {}) for sampler key {:016X}",
            border, "luma", force_bc_w_to_max ? 1 : 0, key);
      }
    }
  }
  auto addr = [](uint32_t c) {
    switch (xenos::ClampMode(c)) {
      case xenos::ClampMode::kRepeat:
        return MTLSamplerAddressModeRepeat;
      case xenos::ClampMode::kMirroredRepeat:
        return MTLSamplerAddressModeMirrorRepeat;
      case xenos::ClampMode::kMirrorClampToEdge:
      case xenos::ClampMode::kMirrorClampToHalfway:
      case xenos::ClampMode::kMirrorClampToBorder:
        return MTLSamplerAddressModeMirrorClampToEdge;
      case xenos::ClampMode::kClampToBorder:
        return MTLSamplerAddressModeClampToBorderColor;
      case xenos::ClampMode::kClampToEdge:
      case xenos::ClampMode::kClampToHalfway:
      default:
        return MTLSamplerAddressModeClampToEdge;
    }
  };
  d.sAddressMode = addr(uint32_t((key >> 6) & 7));
  d.tAddressMode = addr(uint32_t((key >> 9) & 7));
  d.rAddressMode = addr(uint32_t((key >> 12) & 7));
  // Samplers live in the bindless argument-buffer heap.
  d.supportArgumentBuffers = YES;
  id<MTLSamplerState> state = [device newSamplerStateWithDescriptor:d];
  if (!state) {
    return false;
  }
  uint32_t slot = next_sampler_slot_++;
  id<MTLBuffer> sampler_heap = (__bridge id<MTLBuffer>)sampler_bindless_heap_;
  auto* entries =
      static_cast<IRDescriptorTableEntry*>([sampler_heap contents]);
  IRDescriptorTableSetSampler(&entries[slot], state, 0.0f);
  if (sampler_heap.storageMode == MTLStorageModeManaged) {
    [sampler_heap
        didModifyRange:NSMakeRange(size_t(slot) * sizeof(IRDescriptorTableEntry),
                                   sizeof(IRDescriptorTableEntry))];
  }
  sampler_states_.push_back((__bridge_retained void*)state);
  sampler_slot_cache_.emplace(key, slot);
  sampler_mru_[sampler_mru_next_++ & (kSamplerMruEntries - 1)] = {key, slot};
  *out_slot = slot;
  return true;
}

void MetalCommandProcessor::TracePlaybackWroteMemory(uint32_t base_ptr,
                                                     uint32_t length) {
  // Trace restore publishes bytes straight to RAM. Route the publication
  // through the typed task-3.1 seam: it invalidates the shared-memory pages
  // the trace stream just rewrote (so the next RequestConsumedRange
  // re-uploads them, mirroring the Vulkan backend) using the SAME
  // MemoryInvalidationCallback this call site used directly before.
  //
  // The direct MetalTextureCache::InvalidateRange call is durably RETAINED:
  // trace playback unregisters the legacy global watch, so the seam's policy
  // for kTraceRestore also requests legacy invalidation rather than relying on
  // watch fan-out. Task 5.3's writer-matrix comparison proved this leg is not
  // redundant (the legacy global-watch set is empty after SetTracePlayback), so
  // it stays by design. SetTracePlayback() must still run first regardless of
  // range count.
  if (texture_cache_) {
    texture_cache_->SetTracePlayback();
    if (shared_texture_cache_) {
      shared_texture_cache_->SetTracePlayback();
    }
  }
  auto publication = metal::DecideRamWritePublication(
      metal::WriterKind::kTraceRestore, base_ptr, length);
  if (publication) {
    MetalRamWritePublicationTarget target(shared_memory_.get(),
                                          texture_cache_.get());
    metal::PublishRamWrite(*publication, target);
  }
  // The capture's bytes for a range this replay's GPU already produced in the
  // frame are not this frame's output: a trace records what the CAPTURING
  // build had published when the capture read the range (SF4 10395: the
  // luminance pyramid at 19423000 is restored between draws 352 and 354,
  // after this replay's draw-351 resolve was drained, with the capture's
  // stale bytes -> the legacy RAM untile samples them -> streaked frame, while
  // the buffer-served route reads the replay's own resolve). Keep the
  // replay's GPU-written bytes, as the Vulkan backend does
  // (InvalidateRangeKeepingGpuWritten). Pending records need nothing here:
  // their drain publishes the buffer over RAM after the GPU runs them. For
  // records already drained this frame the shared buffer still holds their
  // bytes, because this hook runs right after the restore write and before
  // any upload. XE_METAL_TRACE_RESTORE_CLOBBER=1 restores the old behavior;
  // XE_METAL_TRACE_RESTORE_LOG=1 names each kept overlap.
  static const bool s_restore_clobber =
      std::getenv("XE_METAL_TRACE_RESTORE_CLOBBER") != nullptr;
  static const bool s_restore_log =
      std::getenv("XE_METAL_TRACE_RESTORE_LOG") != nullptr;
  if (s_restore_clobber || playback_gpu_written_.empty() || !shared_memory_ ||
      !memory_ || !length) {
    return;
  }
  id<MTLBuffer> buffer = (__bridge id<MTLBuffer>)shared_memory_->GetCpuBuffer();
  const uint8_t* contents =
      buffer ? static_cast<const uint8_t*>(buffer.contents) : nullptr;
  if (!contents) {
    return;
  }
  const uint64_t end = uint64_t(base_ptr) + length;
  auto pending_over = [&](uint64_t s0, uint64_t s1) {
    for (const PendingWriteback& wb : pending_writebacks_) {
      if (wb.gpu_current && !wb.staging && wb.guest_addr < s1 &&
          uint64_t(wb.guest_addr) + wb.range_bytes() > s0) {
        return true;
      }
    }
    for (const PendingMemexport& me : pending_memexports_) {
      if (me.base_address < s1 &&
          uint64_t(me.base_address) + me.size_bytes > s0) {
        return true;
      }
    }
    return false;
  };
  for (const auto& written : playback_gpu_written_) {
    uint64_t s0 = std::max<uint64_t>(written.first, base_ptr);
    uint64_t s1 =
        std::min<uint64_t>(uint64_t(written.first) + written.second, end);
    if (s0 >= s1 || pending_over(s0, s1)) {
      continue;
    }
    shared_memory_->EnsureCpuCurrent(uint32_t(s0), uint32_t(s1 - s0));
    uint8_t* ram = memory_->TranslatePhysical<uint8_t*>(uint32_t(s0));
    if (!ram) {
      continue;
    }
    uint32_t differing = 0;
    for (uint64_t i = 0; i < s1 - s0; ++i) {
      differing += ram[i] != contents[s0 + i] ? 1u : 0u;
    }
    if (!differing) {
      continue;
    }
    std::memcpy(ram, contents + s0, size_t(s1 - s0));
    if (s_restore_log) {
      XELOGW(
          "MetalTraceRestore before draw={} {:08X}+{:X}: kept {} differing "
          "bytes of this frame's GPU output at {:08X}+{:X}",
          trace_draw_index_, base_ptr, length, differing, uint32_t(s0),
          uint32_t(s1 - s0));
    }
  }
}

void MetalCommandProcessor::RestoreEdramSnapshot(const void* snapshot) {
  // Trace playback: seed the EDRAM ownership + contents captured before the
  // frame (JC2 resolves the previous frame's depth/color early in the frame).
  if (render_target_cache_) {
    render_target_cache_->RestoreEdramSnapshot(snapshot);
  }
}

bool MetalCommandProcessor::DumpEdramToBuffer(
    std::vector<uint8_t>& edram_out) {
  if (!render_target_cache_) {
    return false;
  }
  // Flush all pending GPU work so texture contents are final. Mid-frame this
  // is a commit + wait; the next draw's BeginFrameEncoder starts a fresh
  // command buffer and LOADs the (persistent) render-target contents.
  EndFrameEncoderAndWait(metal::SeamBoundaryReason::kEdramDump);
  auto* provider =
      static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider());
  if (!provider || !provider->command_queue()) {
    return false;
  }
  id<MTLCommandQueue> queue =
      (__bridge id<MTLCommandQueue>)provider->command_queue();
  // XE_METAL_DUMP_SNAPSHOT=<hexbase> at a --capture_edram_at draw: the GPU is
  if (render_target_cache_->sample_edram_enabled()) {
    // Canonical mode capture contract: snapshots, full dumps, and the base
    // command processor's per-tile/sample hashes all read the same private raw
    // physical-layout buffer. Attachment writes begin advancing it in tasks
    // 3.x; until then this intentionally exposes restored canonical state.
    if (!render_target_cache_->PrepareCanonicalEdramForReadback()) {
      return false;
    }
    // The pack operations above use the ordinary frame command buffer so they
    // remain ordered after the producing draws. Complete them before the dump
    // command buffer reads the private canonical buffer.
    EndFrameEncoderAndWait(metal::SeamBoundaryReason::kEdramDump);
    return render_target_cache_->DumpCanonicalEdram((__bridge void*)queue,
                                                     edram_out);
  }
  std::vector<MetalRenderTargetCache::EdramOwnerDump> owners;
  render_target_cache_->GetEdramOwnersForDump(owners);
  // The EDRAM image: 2048 tiles x 80x16 samples x 4 bytes, tile-major.
  constexpr uint32_t kTileBytes = 80 * 16 * 4;
  edram_out.assign(xenos::kEdramSizeBytes, 0);
  std::vector<uint8_t>& edram = edram_out;
  for (const auto& owner : owners) {
    if (owner.is_64bpp) {
      continue;  // 64bpp encode not implemented in the dump yet.
    }
    // Per-owner autorelease pool: with per-draw capture (--capture_edram_*)
    // this runs thousands of times on a pool-less replay thread; the
    // autoreleased command buffer/encoder otherwise retain the multi-MB
    // staging buffers until the process OOMs (SIGKILL ~2600 draws in).
    @autoreleasepool {
    id<MTLTexture> tex = (__bridge id<MTLTexture>)owner.texture;
    uint32_t tw = uint32_t(tex.width), th = uint32_t(tex.height);
    // Read the whole owner texture back once. Combined depth-stencil owners
    // read as two plane blits: depth floats (4B/px) + stencil bytes (1B/px,
    // appended after the depth plane in the staging buffer).
    bool combined_ds =
        owner.is_depth && tex.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
    id<MTLDevice> dev = tex.device;
    size_t depth_plane_bytes = size_t(tw) * th * 4;
    id<MTLBuffer> staging =
        [dev newBufferWithLength:depth_plane_bytes +
                                 (combined_ds ? size_t(tw) * th : 0)
                         options:MTLResourceStorageModeShared];
    if (!staging) {
      continue;
    }
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (combined_ds) {
      [blit copyFromTexture:tex
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(tw, th, 1)
                   toBuffer:staging
          destinationOffset:0
     destinationBytesPerRow:tw * 4
   destinationBytesPerImage:depth_plane_bytes
                    options:MTLBlitOptionDepthFromDepthStencil];
      [blit copyFromTexture:tex
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(tw, th, 1)
                   toBuffer:staging
          destinationOffset:depth_plane_bytes
     destinationBytesPerRow:tw
   destinationBytesPerImage:size_t(tw) * th
                    options:MTLBlitOptionStencilFromDepthStencil];
    } else {
      [blit copyFromTexture:tex
                sourceSlice:0
                sourceLevel:0
               sourceOrigin:MTLOriginMake(0, 0, 0)
                 sourceSize:MTLSizeMake(tw, th, 1)
                   toBuffer:staging
          destinationOffset:0
     destinationBytesPerRow:tw * 4
   destinationBytesPerImage:depth_plane_bytes];
    }
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    const uint8_t* pixels = static_cast<const uint8_t*>(staging.contents);
    const uint8_t* stencil_plane =
        combined_ds ? pixels + depth_plane_bytes : nullptr;
    // msaa_samples is the xenos::MsaaSamples ENUM (k1X=0, k2X=1, k4X=2), not a
    // sample count: 2x+ doubles vertical, 4x also doubles horizontal. The old
    // >=3/>=2 count-style thresholds read 4x owners with xs=0 — the right half
    // of every sample row fell out of bounds and dumped as zeros (the phantom
    // "half-screen" divergence at the 7282/6756 draw-25 MSAA clears).
    EdramMsaaShifts msaa_shifts = GetEdramMsaaShifts(owner.msaa_samples);
    // The rect covers full-EDRAM 16-tile rows [row_first, row_first+rows).
    for (uint32_t er = owner.row_first; er < owner.row_first + owner.rows;
         ++er) {
      for (uint32_t ec = 0; ec < 16; ++ec) {
        uint32_t tile = er * 16 + ec;
        if (tile < owner.base_tiles) {
          continue;
        }
        uint32_t local = tile - owner.base_tiles;
        if (owner.pitch_tiles == 0 || local / owner.pitch_tiles >= 100000) {
          continue;
        }
        uint8_t* tile_out = edram.data() + size_t(tile) * kTileBytes;
        // Per sample of the 80x16 tile: source pixel = sample >> shifts.
        // Depth EDRAM addressing swaps each tile's 40-sample column halves
        // (see the reference dump shader): word position sx holds the host
        // sample from the other half.
        for (uint32_t sy = 0; sy < 16; ++sy) {
          for (uint32_t sx = 0; sx < 80; ++sx) {
            uint32_t host_sx = owner.is_depth
                                   ? EdramDepthSwapX(
                                         sx, xenos::kEdramTileWidthSamples)
                                   : sx;
            uint32_t sample_x = (local % owner.pitch_tiles) * 80 + host_sx;
            uint32_t sample_y = (local / owner.pitch_tiles) * 16 + sy;
            uint32_t px = sample_x >> msaa_shifts.x;
            uint32_t py = sample_y >> msaa_shifts.y;
            uint32_t word = 0;
            if (px < tw && py < th) {
              const uint8_t* p = pixels + (size_t(py) * tw + px) * 4;
              if (owner.is_depth) {
                float d;
                std::memcpy(&d, p, 4);
                // unorm24 encode must be roundEven(d * 0xFFFFFF) to match
                // the guest-visible conversion (see the Vulkan dump shader:
                // +0.5-and-truncate is explicitly the WRONG conversion, and
                // biases the whole depth plane by up to 2 ULP24).
                uint32_t d24 =
                    owner.is_float24_depth
                        ? xenos::Float32To20e4(d, false)
                        : uint32_t(std::rint(
                              std::min(1.0f, std::max(0.0f, d)) *
                              16777215.0f));
                uint32_t stencil =
                    stencil_plane ? stencil_plane[size_t(py) * tw + px] : 0u;
                word = PackEdramDepthStencil(d24, stencil);
              } else if (owner.pixel_format == uint64_t(MTLPixelFormatR32Float)) {
                std::memcpy(&word, p, 4);
              } else {
                // Canonical RGBA8 storage: bytes ARE the guest EDRAM word.
                word = PackEdramColor8888(p[0], p[1], p[2], p[3]);
              }
            }
            std::memcpy(tile_out + (size_t(sy) * 80 + sx) * 4, &word, 4);
          }
        }
      }
    }
    }  // autoreleasepool
  }
  return true;
}

// Frame command buffers carry per-encoder execution status so a GPU fault
// names the encoder that caused it (labels are set at each encoder open). The
// alternative — a bare [queue commandBuffer] — reports only "Caused GPU
// Address Fault Error" with no attribution.
//
// Apple GPUs only by default: on the AMD driver every encoder of such a
// command buffer also opens a progress-tracking encoder whose pooled status
// resource costs a kernel round trip (IOAccelResourceSetPurgeable) -- 62% of
// the command-processor thread in Skate 2 on the Mac Pro, 2026-10-10.
// XE_METAL_ENCODER_STATUS=1/0 forces it on/off.
static bool MetalEncoderExecutionStatusEnabled(id<MTLDevice> device) {
  static const bool s_enabled = [device] {
    if (const char* v = std::getenv("XE_METAL_ENCODER_STATUS")) {
      return v[0] == '1';
    }
    return bool([device supportsFamily:MTLGPUFamilyApple7]);
  }();
  return s_enabled;
}

static id<MTLCommandBuffer> MakeAttributedCommandBuffer(
    id<MTLCommandQueue> queue) {
  if (!MetalEncoderExecutionStatusEnabled(queue.device)) {
    return [queue commandBuffer];
  }
  MTLCommandBufferDescriptor* desc = [[MTLCommandBufferDescriptor alloc] init];
  desc.errorOptions = MTLCommandBufferErrorOptionEncoderExecutionStatus;
  return [queue commandBufferWithDescriptor:desc];
}

// Per-encoder residency sweep for devices without an MTLResidencySet. On AMD
// (no residency sets) the sweep re-declared every cached texture on every
// render encoder -- ~1200 textures x 44 passes/frame in Skate 2, a third of the
// command-processor thread in amdMtl_HwCmdBufAddIndirectRsrc -- and skipping
// it doubled Skate 2 (10.3 -> 20.0 fps) with 0 faults across six titles. Its
// stale-slot guard dates from the sparse-b4 descriptor-index fault storm,
// fixed since. Default: on for Apple GPUs only (macOS 14, where residency sets
// are unavailable); per-draw useResource still covers each draw's fetches.
// XE_METAL_RESIDENT_SWEEP=1/0 overrides.
static bool ResidentSweepEnabled(id<MTLDevice> device) {
  static const bool s_enabled = [device] {
    if (const char* v = std::getenv("XE_METAL_RESIDENT_SWEEP")) {
      return v[0] == '1';
    }
    return bool([device supportsFamily:MTLGPUFamilyApple7]);
  }();
  return s_enabled;
}

// Logs the per-encoder execution status carried by a faulted command buffer
// (requires MakeAttributedCommandBuffer): which encoders faulted vs completed.
//
// `submission` is the SERIAL of this faulted command-buffer completion. It is
// the ATTRIBUTION unit -- which submission failed -- and NOT by itself an
// independent fault incident: one GPU failure or queue revocation makes every
// in-flight submission complete with an error, so distinct serials still
// over-count root events.
//
// Fault reporting therefore needs FOUR separate counts, none of which
// substitutes for another:
//   1. FAULT EPISODES        -- the first error observed while the queue is
//                               healthy, grouped through its revoke/recovery.
//                               The closest thing to "how many times did the
//                               GPU actually break".
//   2. DISTINCT FAILED SERIALS -- submissions that completed with an error.
//   3. FAULT-BEARING SWAPS   -- presentation boundaries carrying any error.
//   4. FAULTED ENCODER LINES -- per-encoder attributions inside those buffers.
//
// Measured on VP both_r1: 45 completion-error headers across 19 swaps, 5
// FAULTED encoder lines, and 2 queue revokes -- most plausibly ~2 episodes
// with a large collateral radius, certainly not 45 independent faults and not
// necessarily 5 either. `grep -c` on any single one of these is misleading.
// Diagnostic (XE_METAL_CB_ENCODER_RING=1): every encoder a command buffer
// creates -- render, compute or blit, from any of the backend's call sites --
// is recorded with its caller, and a faulted command buffer lists them (the
// draw sequence names draws only; AMD reports no encoder status).
namespace {
struct CbEncoderNote {
  void* command_buffer;
  void* encoder;
  void* caller;
  uint32_t seq;
  char kind;
};
struct CbDispatchNote {
  void* encoder;
  void* caller;
  // g_cb_encoder_next when issued: after its encoder's own seq.
  uint32_t seq;
  uint32_t groups[3];
  uint32_t threads[3];
  // 'G' dispatchThreadgroups, 'T' dispatchThreads, 'I' indirect.
  char kind;
};
constexpr uint32_t kCbEncoderRingSize = 16384;
constexpr uint32_t kCbDispatchRingSize = 32768;
CbEncoderNote g_cb_encoder_ring[kCbEncoderRingSize];
CbDispatchNote g_cb_dispatch_ring[kCbDispatchRingSize];
std::atomic<uint32_t> g_cb_encoder_next{0};
std::atomic<uint32_t> g_cb_dispatch_next{0};
IMP g_cb_render_imp, g_cb_compute_imp, g_cb_compute_type_imp, g_cb_blit_imp;
IMP g_enc_groups_imp, g_enc_threads_imp, g_enc_indirect_imp;
// XE_METAL_CB_BREADCRUMBS=1: before each encoder a one-byte blit marks its
// seq in a shared buffer (cleared by the CPU first), so after a timeout the
// encoders the GPU reached are known.
id<MTLBuffer> g_breadcrumbs;
uint8_t* g_breadcrumb_bytes;
constexpr uint32_t kBreadcrumbCount = 65536;

uint32_t BeginCbEncoder(id self) {
  const uint32_t seq =
      g_cb_encoder_next.fetch_add(1, std::memory_order_relaxed);
  if (g_breadcrumbs) {
    const uint32_t slot = seq % kBreadcrumbCount;
    g_breadcrumb_bytes[slot] = 0;
    id<MTLBlitCommandEncoder> blit =
        reinterpret_cast<id (*)(id, SEL)>(g_cb_blit_imp)(
            self, @selector(blitCommandEncoder));
    [blit fillBuffer:g_breadcrumbs range:NSMakeRange(slot, 1) value:1];
    [blit endEncoding];
  }
  return seq;
}

id NoteCbEncoder(id self, uint32_t seq, char kind, void* caller, id encoder) {
  CbEncoderNote& note = g_cb_encoder_ring[seq % kCbEncoderRingSize];
  note.seq = seq;
  note.command_buffer = (__bridge void*)self;
  note.encoder = (__bridge void*)encoder;
  note.caller = caller;
  note.kind = kind;
  return encoder;
}
void NoteDispatch(id encoder, char kind, void* caller, MTLSize groups,
                  MTLSize threads) {
  CbDispatchNote& note =
      g_cb_dispatch_ring[g_cb_dispatch_next.fetch_add(
                             1, std::memory_order_relaxed) %
                         kCbDispatchRingSize];
  note.encoder = (__bridge void*)encoder;
  note.caller = caller;
  note.seq = g_cb_encoder_next.load(std::memory_order_relaxed);
  note.groups[0] = uint32_t(groups.width);
  note.groups[1] = uint32_t(groups.height);
  note.groups[2] = uint32_t(groups.depth);
  note.threads[0] = uint32_t(threads.width);
  note.threads[1] = uint32_t(threads.height);
  note.threads[2] = uint32_t(threads.depth);
  note.kind = kind;
}
id CbRenderHook(id self, SEL sel, id desc) {
  const uint32_t seq = BeginCbEncoder(self);
  return NoteCbEncoder(
      self, seq, 'R', __builtin_return_address(0),
      reinterpret_cast<id (*)(id, SEL, id)>(g_cb_render_imp)(self, sel, desc));
}
id CbComputeHook(id self, SEL sel) {
  const uint32_t seq = BeginCbEncoder(self);
  return NoteCbEncoder(
      self, seq, 'C', __builtin_return_address(0),
      reinterpret_cast<id (*)(id, SEL)>(g_cb_compute_imp)(self, sel));
}
id CbComputeTypeHook(id self, SEL sel, NSUInteger type) {
  const uint32_t seq = BeginCbEncoder(self);
  return NoteCbEncoder(self, seq, 'C', __builtin_return_address(0),
                       reinterpret_cast<id (*)(id, SEL, NSUInteger)>(
                           g_cb_compute_type_imp)(self, sel, type));
}
id CbBlitHook(id self, SEL sel) {
  const uint32_t seq = BeginCbEncoder(self);
  return NoteCbEncoder(
      self, seq, 'B', __builtin_return_address(0),
      reinterpret_cast<id (*)(id, SEL)>(g_cb_blit_imp)(self, sel));
}
void EncGroupsHook(id self, SEL sel, MTLSize groups, MTLSize threads) {
  NoteDispatch(self, 'G', __builtin_return_address(0), groups, threads);
  reinterpret_cast<void (*)(id, SEL, MTLSize, MTLSize)>(g_enc_groups_imp)(
      self, sel, groups, threads);
}
void EncThreadsHook(id self, SEL sel, MTLSize grid, MTLSize threads) {
  NoteDispatch(self, 'T', __builtin_return_address(0), grid, threads);
  reinterpret_cast<void (*)(id, SEL, MTLSize, MTLSize)>(g_enc_threads_imp)(
      self, sel, grid, threads);
}
void EncIndirectHook(id self, SEL sel, id buffer, NSUInteger offset,
                     MTLSize threads) {
  NoteDispatch(self, 'I', __builtin_return_address(0),
               MTLSizeMake(NSUInteger(offset), 0, 0), threads);
  reinterpret_cast<void (*)(id, SEL, id, NSUInteger, MTLSize)>(
      g_enc_indirect_imp)(self, sel, buffer, offset, threads);
}

bool CbEncoderRingEnabled() {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_CB_ENCODER_RING");
    return v && v[0] == '1';
  }();
  return s_enabled;
}

void HookMethod(Class cls, SEL sel, IMP imp, const char* types,
                IMP* original) {
  Method m = class_getInstanceMethod(cls, sel);
  if (!m) {
    return;
  }
  *original = method_getImplementation(m);
  class_replaceMethod(cls, sel, imp, types);
}

void InstallCbEncoderRing(id<MTLCommandQueue> queue) {
  if (!CbEncoderRingEnabled() || !queue || g_cb_blit_imp) {
    return;
  }
  id<MTLCommandBuffer> probe = [queue commandBuffer];
  Class cls = object_getClass(probe);
  id<MTLComputeCommandEncoder> probe_encoder = [probe computeCommandEncoder];
  Class encoder_cls = object_getClass(probe_encoder);
  [probe_encoder endEncoding];
  HookMethod(cls, @selector(renderCommandEncoderWithDescriptor:),
             IMP(CbRenderHook), "@@:@", &g_cb_render_imp);
  HookMethod(cls, @selector(computeCommandEncoder), IMP(CbComputeHook), "@@:",
             &g_cb_compute_imp);
  HookMethod(cls, @selector(computeCommandEncoderWithDispatchType:),
             IMP(CbComputeTypeHook), "@@:Q", &g_cb_compute_type_imp);
  HookMethod(cls, @selector(blitCommandEncoder), IMP(CbBlitHook), "@@:",
             &g_cb_blit_imp);
  HookMethod(encoder_cls, @selector(dispatchThreadgroups:threadsPerThreadgroup:),
             IMP(EncGroupsHook), "v@:{MTLSize=QQQ}{MTLSize=QQQ}",
             &g_enc_groups_imp);
  HookMethod(encoder_cls, @selector(dispatchThreads:threadsPerThreadgroup:),
             IMP(EncThreadsHook), "v@:{MTLSize=QQQ}{MTLSize=QQQ}",
             &g_enc_threads_imp);
  HookMethod(encoder_cls,
             @selector(dispatchThreadgroupsWithIndirectBuffer:
                                          indirectBufferOffset:
                                         threadsPerThreadgroup:),
             IMP(EncIndirectHook), "v@:@Q{MTLSize=QQQ}", &g_enc_indirect_imp);
  if (const char* v = std::getenv("XE_METAL_CB_BREADCRUMBS");
      v && v[0] == '1') {
    g_breadcrumbs = [queue.device newBufferWithLength:kBreadcrumbCount
                                              options:MTLResourceStorageModeShared];
    g_breadcrumb_bytes = static_cast<uint8_t*>(g_breadcrumbs.contents);
  }
  Dl_info info = {};
  dladdr(reinterpret_cast<void*>(&InstallCbEncoderRing), &info);
  XELOGW("MetalCbEncoderRing: hooked {} + {} (image base {})",
         class_getName(cls), class_getName(encoder_cls), info.dli_fbase);
}

void LogCbEncoders(id<MTLCommandBuffer> command_buffer) {
  if (!CbEncoderRingEnabled()) {
    return;
  }
  void* cb = (__bridge void*)command_buffer;
  const uint32_t next = g_cb_encoder_next.load(std::memory_order_relaxed);
  const uint32_t dispatch_next =
      g_cb_dispatch_next.load(std::memory_order_relaxed);
  std::string line;
  uint32_t n = 0;
  for (uint32_t i = 0; i < kCbEncoderRingSize; ++i) {
    const CbEncoderNote& note =
        g_cb_encoder_ring[(next + i) % kCbEncoderRingSize];
    if (note.command_buffer != cb) {
      continue;
    }
    if (++n > 300) {
      line += " ...";
      break;
    }
    line += fmt::format(" {}{}{}", note.kind, note.caller,
                        !g_breadcrumbs ? ""
                        : g_breadcrumb_bytes[note.seq % kBreadcrumbCount]
                            ? "+"
                            : "-");
    if (note.kind != 'C' || !note.encoder) {
      continue;
    }
    // This encoder's dispatches: encoder objects are recycled, so only
    // those after its creation and before the pointer's next creation.
    uint32_t reuse_seq = UINT32_MAX;
    for (uint32_t j = 0; j < kCbEncoderRingSize; ++j) {
      const CbEncoderNote& other = g_cb_encoder_ring[j];
      if (other.encoder == note.encoder && other.seq > note.seq &&
          other.seq < reuse_seq) {
        reuse_seq = other.seq;
      }
    }
    uint32_t dispatches = 0;
    for (uint32_t j = 0; j < kCbDispatchRingSize; ++j) {
      const CbDispatchNote& d =
          g_cb_dispatch_ring[(dispatch_next + j) % kCbDispatchRingSize];
      if (d.encoder != note.encoder || d.seq <= note.seq ||
          d.seq > reuse_seq) {
        continue;
      }
      if (++dispatches > 4) {
        continue;
      }
      line += fmt::format("[{}{} {}x{}x{}/{}x{}x{}]", d.kind, d.caller,
                          d.groups[0], d.groups[1], d.groups[2], d.threads[0],
                          d.threads[1], d.threads[2]);
    }
    if (dispatches > 4) {
      line += fmt::format("[+{}]", dispatches - 4);
    }
  }
  XELOGE("  encoders ({}):{}", n, line);
}
}  // namespace

static void LogCommandBufferFault(id<MTLCommandBuffer> command_buffer,
                                  const char* site, uint32_t swap_count,
                                  uint64_t submission, uint64_t episode) {
  LogCbEncoders(command_buffer);
  NSError* err = command_buffer.error;
  XELOGE("Metal GPU FAULT ({}, swap#{}, episode={}, submission={}): {} "
         "(code {})", site,
         swap_count, episode, submission,
         err.localizedDescription ? err.localizedDescription.UTF8String
                                  : "(no description)",
         err ? long(err.code) : -1L);
  NSArray<id<MTLCommandBufferEncoderInfo>>* infos =
      err.userInfo[MTLCommandBufferEncoderInfoErrorKey];
  // The command buffer's label and the device-wide GPU allocation at the time
  // of the fault: an "Insufficient Memory" completion is a per-submission
  // allocation failure, and both the submission's size (encoder count) and the
  // process's GPU-resident volume are needed to tell a volume problem from a
  // transient one.
  XELOGE("  command buffer '{}': {} encoders, device allocated {} MB, "
         "kernel {:.3f}-{:.3f} s, GPU {:.3f}-{:.3f} s",
         command_buffer.label ? command_buffer.label.UTF8String
                              : "(unlabeled)",
         infos ? uint32_t(infos.count) : 0u,
         command_buffer.device
             ? uint64_t(command_buffer.device.currentAllocatedSize) >> 20
             : 0ull,
         command_buffer.kernelStartTime, command_buffer.kernelEndTime,
         command_buffer.GPUStartTime, command_buffer.GPUEndTime);
  // Every key the driver attached, in case it carries more than the encoder
  // status (e.g. a resource or address for a memory fault).
  for (NSString* key in err.userInfo) {
    if ([key isEqualToString:MTLCommandBufferEncoderInfoErrorKey]) {
      continue;
    }
    NSString* value = [err.userInfo[key] description];
    XELOGE("  userInfo[{}] = {}", key.UTF8String,
           value ? value.UTF8String : "(nil)");
  }
  auto state_name = [](id<MTLCommandBufferEncoderInfo> info) {
    switch (info.errorState) {
      case MTLCommandEncoderErrorStateCompleted: return "completed";
      case MTLCommandEncoderErrorStateAffected: return "AFFECTED";
      case MTLCommandEncoderErrorStateUnknown: return "unknown";
      case MTLCommandEncoderErrorStatePending: return "pending";
      case MTLCommandEncoderErrorStateFaulted: return "FAULTED";
    }
    return "unknown";
  };
  uint32_t index = 0;
  for (id<MTLCommandBufferEncoderInfo> info in infos) {
    // Only the interesting ones — a frame can have hundreds of completed
    // encoders. Each is logged with its position and the labels of the two
    // encoders before and after it, so an unlabeled faulted encoder can be
    // placed inside the submission.
    if (info.errorState != MTLCommandEncoderErrorStateCompleted) {
      // Carry the serial on every encoder line too, so encoder attributions
      // can be grouped by the submission they belong to without re-parsing
      // the surrounding header.
      XELOGE("  encoder '{}' [#{}/{}]: {} (episode={} submission={})",
             info.label ? info.label.UTF8String : "(unlabeled)", index,
             uint32_t(infos.count), state_name(info), episode, submission);
      const uint32_t lo = index >= 2 ? index - 2 : 0;
      const uint32_t hi = std::min<uint32_t>(uint32_t(infos.count), index + 3);
      for (uint32_t i = lo; i < hi; ++i) {
        if (i == index) {
          continue;
        }
        id<MTLCommandBufferEncoderInfo> near = infos[i];
        XELOGE("    neighbour #{} '{}': {}", i,
               near.label ? near.label.UTF8String : "(unlabeled)",
               state_name(near));
      }
    }
    ++index;
  }
}

// XE_METAL_MEMEXPORT_MERGE=0 restores whole-range memexport publication.
static bool MemexportMergeEnabled() {
  static const bool s_merge = metal::ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_MEMEXPORT_MERGE"), true);
  return s_merge;
}

uint64_t MetalCommandProcessor::StageHazardUpload(uint32_t offset,
                                                  uint32_t length,
                                                  bool allow_side,
                                                  bool* encoded_on_side_out) {
  if (encoded_on_side_out) {
    *encoded_on_side_out = false;
  }
  if (!length || !shared_memory_ || !memory_ || trace_writer_.is_open()) {
    return 0;
  }
  id<MTLBuffer> shared = (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
  if (!shared || uint64_t(offset) + length > shared.length) {
    return 0;
  }
  const void* source = memory_->TranslatePhysical(offset);
  if (!source) {
    return 0;
  }
  // XE_METAL_HAZARD_SIDE_CB=0 rolls back to closing the open render pass for
  // every staged hazard upload. When `allow_side` is true, only already-
  // committed earlier submissions consumed [offset, offset+length) — nothing
  // in `frame_command_buffer_` has read or written it yet — so encoding the
  // blit on `side_command_buffer_` (committed strictly before
  // `frame_command_buffer_`) preserves exact GPU ordering without splitting
  // an open 4K render pass and flushing/reloading tile memory.
  static const bool s_hazard_side_cb = metal::ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_HAZARD_SIDE_CB"), true);
  void* cb_ptr = nullptr;
  bool used_side = false;
  if (s_hazard_side_cb && allow_side && frame_command_buffer_) {
    cb_ptr = PrepareSideTransferCommandBuffer();
    used_side = cb_ptr != nullptr;
  }
  if (!cb_ptr) {
    cb_ptr = PrepareTransferCommandBuffer(
        uint32_t(metal::MetalTransferSite::kHazardUpload));
  }
  if (!cb_ptr) {
    return 0;
  }
  if (encoded_on_side_out) {
    *encoded_on_side_out = used_side;
  }
  id<MTLCommandBuffer> command_buffer = (__bridge id<MTLCommandBuffer>)cb_ptr;
  id<MTLBuffer> staging =
      [shared.device newBufferWithBytes:source
                                 length:length
                                options:MTLResourceStorageModeShared];
  if (!staging) {
    return 0;
  }
  id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
  if (!blit) {
    return 0;
  }
  blit.label = @"staged hazard upload";
  [blit copyFromBuffer:staging
          sourceOffset:0
              toBuffer:shared
     destinationOffset:offset
                  size:length];
  if (discrete_mirror_) {
    id<MTLBuffer> cpu = (__bridge id<MTLBuffer>)shared_memory_->GetCpuBuffer();
    if (cpu && cpu != shared && uint64_t(offset) + length <= cpu.length) {
      [blit copyFromBuffer:staging
              sourceOffset:0
                  toBuffer:cpu
         destinationOffset:offset
                      size:length];
      shared_memory_->NoteGpuWriteInFlight(offset, length,
                                           CurrentEncodingSubmission());
    }
  }
  [blit endEncoding];
  // The staging buffer lives until the blit has executed.
  [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
    (void)cb;
    (void)staging;
  }];
  if (MemexportMergeEnabled() && lazy_read_callback_handle_) {
    const uint64_t completed =
        completed_submission_.load(std::memory_order_acquire);
    while (!staged_upload_images_.empty() &&
           staged_upload_images_.front().submission <= completed) {
      staged_upload_images_.pop_front();
    }
    constexpr size_t kMaxStagedUploadImages = 1024;
    if (staged_upload_images_.size() >= kMaxStagedUploadImages) {
      staged_upload_images_dropped_through_ = std::max(
          staged_upload_images_dropped_through_,
          staged_upload_images_.front().submission);
      staged_upload_images_.pop_front();
    }
    const uint8_t* bytes = static_cast<const uint8_t*>(source);
    staged_upload_images_.push_back(StagedUploadImage{
        offset, CurrentEncodingSubmission(),
        std::make_shared<const std::vector<uint8_t>>(bytes, bytes + length)});
  }
  return CurrentEncodingSubmission();
}

void MetalCommandProcessor::EndDiscreteUploadBlit() {
  if (!discrete_upload_blit_) {
    return;
  }
  id<MTLBlitCommandEncoder> blit =
      (__bridge_transfer id<MTLBlitCommandEncoder>)discrete_upload_blit_;
  discrete_upload_blit_ = nullptr;
  [blit endEncoding];
}

// Blit copies on macOS need 4-byte aligned offsets and sizes. Uploads are
// page pieces and vfetch renames are 4-byte multiples; a stray unaligned
// edge widens to the enclosing words (the CPU mirror holds the same bytes
// the GPU copy should, outside GPU-produced spans).
static inline void AlignBlitRange(uint32_t& offset, uint32_t& length,
                                  uint64_t limit) {
  uint64_t start = offset & ~uint64_t(3);
  uint64_t end = (uint64_t(offset) + length + 3) & ~uint64_t(3);
  end = std::min(end, limit);
  offset = uint32_t(start);
  length = uint32_t(end - start);
}

void MetalCommandProcessor::EncodeDiscreteMirrorUpload(uint32_t offset,
                                                       uint32_t length) {
  id<MTLBuffer> cpu = (__bridge id<MTLBuffer>)shared_memory_->GetCpuBuffer();
  id<MTLBuffer> gpu = (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
  if (!cpu || !gpu || cpu == gpu) {
    return;
  }
  AlignBlitRange(offset, length, gpu.length);
  if (!length) {
    return;
  }
  if (!frame_command_buffer_ &&
      !PrepareTransferCommandBuffer(
          uint32_t(metal::MetalTransferSite::kHazardUpload))) {
    XELOGE("MetalSharedMemory: no command buffer for a VRAM upload");
    return;
  }
  if (!discrete_upload_blit_) {
    id<MTLCommandBuffer> side =
        (__bridge id<MTLCommandBuffer>)EnsureSideCommandBuffer();
    if (!side) {
      XELOGE("MetalSharedMemory: no side command buffer for a VRAM upload");
      return;
    }
    id<MTLBlitCommandEncoder> blit = [side blitCommandEncoder];
    if (!blit) {
      return;
    }
    blit.label = @"shared memory upload";
    discrete_upload_blit_ = (__bridge_retained void*)blit;
  }
  id<MTLBlitCommandEncoder> blit =
      (__bridge id<MTLBlitCommandEncoder>)discrete_upload_blit_;
  [blit copyFromBuffer:cpu
          sourceOffset:offset
              toBuffer:gpu
     destinationOffset:offset
                  size:length];
  ++discrete_upload_blits_;
  discrete_upload_bytes_ += length;
}

void MetalCommandProcessor::NoteDiscreteProducedResolve(uint32_t start,
                                                        uint32_t length) {
  if (!discrete_mirror_ || !length) {
    return;
  }
  if (MetalSharedMemory::OnDemandReadbackEnabled() && LazyPublishEnabled() &&
      !shared_memory_->IsVramHot(start)) {
    shared_memory_->MarkVramNewer(start, length, CurrentEncodingSubmission(),
                                  /*eager=*/false);
    ++discrete_deferred_ranges_;
    return;
  }
  discrete_produced_ranges_.emplace_back(start, length);
}

void MetalCommandProcessor::EncodeDiscreteMirrorReadback(void* command_buffer,
                                                         uint64_t submission) {
  if (discrete_produced_ranges_.empty()) {
    return;
  }
  id<MTLBuffer> cpu = (__bridge id<MTLBuffer>)shared_memory_->GetCpuBuffer();
  id<MTLBuffer> gpu = (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
  if (!cpu || !gpu || cpu == gpu) {
    discrete_produced_ranges_.clear();
    return;
  }
  // Merge overlapping and touching ranges (resolves to one target repeat).
  auto& ranges = discrete_produced_ranges_;
  std::sort(ranges.begin(), ranges.end());
  std::vector<std::pair<uint32_t, uint32_t>> merged;
  merged.reserve(ranges.size());
  for (const auto& r : ranges) {
    uint64_t start = r.first, end = uint64_t(r.first) + r.second;
    if (!merged.empty() &&
        start <= uint64_t(merged.back().first) + merged.back().second) {
      uint64_t back_end = uint64_t(merged.back().first) + merged.back().second;
      merged.back().second = uint32_t(std::max(back_end, end) - merged.back().first);
    } else {
      merged.emplace_back(uint32_t(start), uint32_t(end - start));
    }
  }
  ranges.clear();
  id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)command_buffer;
  id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
  if (!blit) {
    return;
  }
  blit.label = @"shared memory readback";
  for (auto r : merged) {
    uint32_t offset = r.first, length = r.second;
    AlignBlitRange(offset, length, gpu.length);
    if (!length) {
      continue;
    }
    [blit copyFromBuffer:gpu
            sourceOffset:offset
                toBuffer:cpu
       destinationOffset:offset
                    size:length];
    // An upload over these bytes while the readback is in flight must not
    // memcpy into the CPU mirror the blit is about to overwrite: as a
    // consumed range of this submission it takes the staged-blit path.
    shared_memory_->NoteGpuWriteInFlight(offset, length, submission);
    // An on-demand fetch overlapping it waits for this submission first.
    shared_memory_->MarkVramNewer(offset, length, submission, /*eager=*/true);
    ++discrete_readback_blits_;
    discrete_readback_bytes_ += length;
  }
  [blit endEncoding];
}

void* MetalCommandProcessor::PrepareTransferCommandBuffer(uint32_t site) {
  // A transfer is a pass boundary: close the open render encoder; ensure the
  // frame command buffer exists so the blits order before the next pass.
  EndRenderEncoder(metal::MetalPassEndReason::kTransfer, site);
  if (!frame_command_buffer_) {
    auto* provider =
        static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider());
    if (!provider || !provider->command_queue()) {
      return nullptr;
    }
    if (S7ArenaResetOff() && upload_arena_) {
      upload_arena_->Reset();
      ResetConstantAllocCache();
    }
    id<MTLCommandQueue> queue =
        (__bridge id<MTLCommandQueue>)provider->command_queue();
    id<MTLCommandBuffer> command_buffer = MakeAttributedCommandBuffer(queue);
    frame_command_buffer_ = (__bridge_retained void*)command_buffer;
  }
  return frame_command_buffer_;
}

void MetalCommandProcessor::ResetConstantAllocCache() {
  last_system_alloc_valid_ = false;
  last_vs_float_alloc_valid_ = false;
  last_ps_float_alloc_valid_ = false;
  last_bool_loop_alloc_valid_ = false;
  last_fetch_alloc_valid_ = false;
  last_ab_alloc_valid_ = false;
  last_empty_desc_alloc_valid_ = false;
  bind_memo_.alloc_valid = false;
  pipeline_fast_.valid = false;
  sysconst_fast_.valid = false;
  for (uint32_t i = 0; i < 4; ++i) {
    vs_float_dirty_bitmap_[i] = ~uint64_t(0);
    ps_float_dirty_bitmap_[i] = ~uint64_t(0);
  }
  bool_loop_constants_dirty_ = true;
  fetch_constants_dirty_ = true;
}

void MetalCommandProcessor::MarkShaderConstantRangeDirty(
    uint32_t first_register, uint32_t register_count) {
  if (!register_count) {
    return;
  }
  const uint32_t end = first_register + register_count;
  auto set_float_bits = [](uint64_t bitmap[4], uint32_t c0, uint32_t c1) {
    const uint32_t w0 = c0 >> 6;
    const uint32_t w1 = c1 >> 6;
    const uint64_t lo_mask = ~uint64_t(0) << (c0 & 63u);
    const uint64_t hi_mask = ~uint64_t(0) >> (63u - (c1 & 63u));
    if (w0 == w1) {
      bitmap[w0] |= lo_mask & hi_mask;
    } else {
      bitmap[w0] |= lo_mask;
      for (uint32_t w = w0 + 1u; w < w1; ++w) {
        bitmap[w] = ~uint64_t(0);
      }
      bitmap[w1] |= hi_mask;
    }
  };
  constexpr uint32_t kVsFloatBase = XE_GPU_REG_SHADER_CONSTANT_000_X;
  constexpr uint32_t kVsFloatEnd = XE_GPU_REG_SHADER_CONSTANT_255_W + 1u;
  constexpr uint32_t kPsFloatBase = XE_GPU_REG_SHADER_CONSTANT_256_X;
  constexpr uint32_t kPsFloatEnd = XE_GPU_REG_SHADER_CONSTANT_511_W + 1u;
  constexpr uint32_t kBoolLoopBase = XE_GPU_REG_SHADER_CONSTANT_BOOL_000_031;
  constexpr uint32_t kBoolLoopEnd = XE_GPU_REG_SHADER_CONSTANT_LOOP_31 + 1u;
  if (first_register < kVsFloatEnd && end > kVsFloatBase) {
    const uint32_t f0 = std::max(first_register, kVsFloatBase);
    const uint32_t f1 = std::min(end, kVsFloatEnd);
    set_float_bits(vs_float_dirty_bitmap_, (f0 - kVsFloatBase) >> 2,
                   (f1 - 1u - kVsFloatBase) >> 2);
  }
  if (first_register < kPsFloatEnd && end > kPsFloatBase) {
    const uint32_t f0 = std::max(first_register, kPsFloatBase);
    const uint32_t f1 = std::min(end, kPsFloatEnd);
    set_float_bits(ps_float_dirty_bitmap_, (f0 - kPsFloatBase) >> 2,
                   (f1 - 1u - kPsFloatBase) >> 2);
  }
  if (first_register < kBoolLoopEnd && end > kBoolLoopBase) {
    bool_loop_constants_dirty_ = true;
  }
}

void MetalCommandProcessor::OnPlainConstantsWritten(uint32_t first_register,
                                                    uint32_t register_count) {
  MarkShaderConstantRangeDirty(first_register, register_count);
}

void MetalCommandProcessor::WriteRegister(uint32_t index, uint32_t value) {
  // Shader constants & texture fetch constants: track dirty slices so
  // IssueDrawMarshalConstants can reuse unchanged arena allocations.
  if (index < RegisterFile::kRegisterCount &&
      register_file_->values[index] != value) {
    constexpr uint32_t kVsFloatBase = XE_GPU_REG_SHADER_CONSTANT_000_X;
    constexpr uint32_t kPsFloatBase = XE_GPU_REG_SHADER_CONSTANT_256_X;
    constexpr uint32_t kFetchBase = XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0;
    constexpr uint32_t kFetchEnd = kFetchBase + 32u * 6u;
    constexpr uint32_t kBoolLoopBase = XE_GPU_REG_SHADER_CONSTANT_BOOL_000_031;
    constexpr uint32_t kBoolLoopEnd = XE_GPU_REG_SHADER_CONSTANT_LOOP_31 + 1u;
    if (index >= kFetchBase && index < kFetchEnd) {
      // Titles re-upload the whole fetch block before most draws; only a
      // changed dword makes the binding worth re-parsing.
      const uint32_t slot = (index - kFetchBase) / 6u;
      fetch_constant_dirty_mask_ |= 1u << slot;
      tex_dep_dirty_fetch_mask_ |= 1u << slot;
      fetch_plain_known_mask_ &= ~(1u << slot);
      ++fetch_static_generation_;
      fetch_route_valid_mask_ &= ~(uint64_t(3u) << (slot * 2u));
      fetch_static_route_valid_mask_ &= ~(uint64_t(3u) << (slot * 2u));
      fetch_sampler_valid_mask_ &= ~(1u << slot);
      bind_memo_fetch_written_ |= 1u << slot;
      fetch_constants_dirty_ = true;
    } else if (index >= kVsFloatBase && index < kPsFloatBase) {
      const uint32_t c = (index - kVsFloatBase) >> 2;
      vs_float_dirty_bitmap_[c >> 6] |= uint64_t(1) << (c & 63u);
    } else if (index >= kPsFloatBase && index < kFetchBase) {
      const uint32_t c = (index - kPsFloatBase) >> 2;
      ps_float_dirty_bitmap_[c >> 6] |= uint64_t(1) << (c & 63u);
    } else if (index >= kBoolLoopBase && index < kBoolLoopEnd) {
      bool_loop_constants_dirty_ = true;
    } else if (index < kVsFloatBase &&
               index != XE_GPU_REG_VGT_DRAW_INITIATOR &&
               index != XE_GPU_REG_VGT_INDX_OFFSET &&
               index != XE_GPU_REG_VGT_MIN_VTX_INDX &&
               index != XE_GPU_REG_VGT_MAX_VTX_INDX &&
               index != XE_GPU_REG_VGT_DMA_BASE &&
               index != XE_GPU_REG_VGT_DMA_SIZE &&
               index != XE_GPU_REG_VGT_IMMED_DATA) {
      ++draw_state_reg_gen_;
    }
  }
  CommandProcessor::WriteRegister(index, value);
}

void MetalCommandProcessor::WriteRegisterRangeFromRing(
    xe::RingBuffer* ring, uint32_t base, uint32_t num_registers) {
  static const bool s_batch_reg = [] {
    if (std::getenv("XE_GPU_WATCH_REG") != nullptr ||
        std::getenv("XE_GPU_FORCE_BOOL") != nullptr) {
      return false;
    }
    const char* v = std::getenv("XE_METAL_RING_BATCH_REG");
    return !(v && v[0] == '0' && !v[1]);
  }();
  if (!s_batch_reg || !num_registers ||
      base + num_registers < base ||
      base + num_registers > RegisterFile::kRegisterCount) {
    CommandProcessor::WriteRegisterRangeFromRing(ring, base, num_registers);
    return;
  }
  const uint32_t end = base + num_registers;
  constexpr uint32_t kVsFloatBase = XE_GPU_REG_SHADER_CONSTANT_000_X;
  constexpr uint32_t kPsFloatEnd = XE_GPU_REG_SHADER_CONSTANT_511_W + 1u;
  constexpr uint32_t kFetchBase = XE_GPU_REG_SHADER_CONSTANT_FETCH_00_0;
  constexpr uint32_t kFetchEnd = kFetchBase + 32u * 6u;
  constexpr uint32_t kBoolLoopBase = XE_GPU_REG_SHADER_CONSTANT_BOOL_000_031;
  constexpr uint32_t kBoolLoopEnd = XE_GPU_REG_SHADER_CONSTANT_LOOP_31 + 1u;
  // Batch 0: ALU float constants [0x4000, 0x4800) and bool/loop [0x4900, 0x4928).
  // Handled directly here to avoid virtual OnPlainConstantsWritten dispatch.
  if ((base >= kVsFloatBase && end <= kPsFloatEnd) ||
      (base >= kBoolLoopBase && end <= kBoolLoopEnd)) {
    uint32_t* values = &register_file_->values[base];
    uint32_t remaining = num_registers;
    while (remaining) {
      const size_t offset = ring->read_offset();
      const uint32_t run = uint32_t(
          std::min<size_t>(remaining, (ring->capacity() - offset) >> 2));
      if (XE_UNLIKELY(!run)) {
        *values++ = ring->ReadAndSwap<uint32_t>();
        --remaining;
        continue;
      }
      xe::copy_and_swap_32_unaligned(values, ring->buffer() + offset, run);
      ring->set_read_offset(offset + size_t(run) * 4u);
      values += run;
      remaining -= run;
    }
    MarkShaderConstantRangeDirty(base, num_registers);
    return;
  }
  // Batch 1: Texture/vertex fetch constant block [0x4800, 0x48C0).
  // Precompute (slot, rem) once outside the loop (eliminates per-dword / 6u).
  if (base >= kFetchBase && end <= kFetchEnd) {
    uint32_t* values = &register_file_->values[base];
    uint32_t dirty_slots = 0;
    uint32_t slot = (base - kFetchBase) / 6u;
    uint32_t rem = (base - kFetchBase) - slot * 6u;
    uint32_t remaining = num_registers;
    while (remaining) {
      const size_t offset = ring->read_offset();
      const uint32_t run = uint32_t(
          std::min<size_t>(remaining, (ring->capacity() - offset) >> 2));
      if (XE_UNLIKELY(!run)) {
        const uint32_t v = ring->ReadAndSwap<uint32_t>();
        if (*values != v) {
          *values = v;
          dirty_slots |= 1u << slot;
        }
        ++values;
        if (++rem == 6u) {
          rem = 0;
          ++slot;
        }
        --remaining;
        continue;
      }
      const uint8_t* src = ring->buffer() + offset;
      for (uint32_t i = 0; i < run; ++i) {
        const uint32_t v = xe::load_and_swap<uint32_t>(src + size_t(i) * 4u);
        if (values[i] != v) {
          values[i] = v;
          dirty_slots |= 1u << slot;
        }
        if (++rem == 6u) {
          rem = 0;
          ++slot;
        }
      }
      ring->set_read_offset(offset + size_t(run) * 4u);
      values += run;
      remaining -= run;
    }
    if (dirty_slots) {
      fetch_constant_dirty_mask_ |= dirty_slots;
      tex_dep_dirty_fetch_mask_ |= dirty_slots;
      fetch_plain_known_mask_ &= ~dirty_slots;
      fetch_sampler_valid_mask_ &= ~dirty_slots;
      ++fetch_static_generation_;
      bind_memo_fetch_written_ |= dirty_slots;
      fetch_constants_dirty_ = true;
      uint32_t m = dirty_slots;
      while (m) {
        const uint32_t s = uint32_t(__builtin_ctz(m));
        m &= m - 1u;
        const uint64_t pair_bits = uint64_t(3u) << (s * 2u);
        fetch_route_valid_mask_ &= ~pair_bits;
        fetch_static_route_valid_mask_ &= ~pair_bits;
      }
    }
    return;
  }
  // Batch 2: Draw-state registers [0x2000, 0x4000).
  // All special registers (SCRATCH_REG0..7 = 0x0578..0x057F, COHER_STATUS_HOST
  // = 0x0A31, DC_LUT_* = 0x1921..0x1936) lie strictly below 0x2000.
  if (base >= 0x2000u && end <= kVsFloatBase) {
    uint32_t* values = &register_file_->values[base];
    bool state_changed = false;
    uint32_t reg_idx = base;
    uint32_t remaining = num_registers;
    auto note_changed = [&](uint32_t idx) {
      if (XE_LIKELY((idx - 0x2100u) > 0xFDu) ||
          (idx != XE_GPU_REG_VGT_DRAW_INITIATOR &&
           idx != XE_GPU_REG_VGT_INDX_OFFSET &&
           idx != XE_GPU_REG_VGT_MIN_VTX_INDX &&
           idx != XE_GPU_REG_VGT_MAX_VTX_INDX &&
           idx != XE_GPU_REG_VGT_DMA_BASE &&
           idx != XE_GPU_REG_VGT_DMA_SIZE &&
           idx != XE_GPU_REG_VGT_IMMED_DATA)) {
        state_changed = true;
      }
    };
    while (remaining) {
      const size_t offset = ring->read_offset();
      const uint32_t run = uint32_t(
          std::min<size_t>(remaining, (ring->capacity() - offset) >> 2));
      if (XE_UNLIKELY(!run)) {
        const uint32_t v = ring->ReadAndSwap<uint32_t>();
        if (*values != v) {
          *values = v;
          note_changed(reg_idx);
        }
        ++values;
        ++reg_idx;
        --remaining;
        continue;
      }
      const uint8_t* src = ring->buffer() + offset;
      for (uint32_t i = 0; i < run; ++i) {
        const uint32_t v = xe::load_and_swap<uint32_t>(src + size_t(i) * 4u);
        if (values[i] != v) {
          values[i] = v;
          note_changed(reg_idx + i);
        }
      }
      ring->set_read_offset(offset + size_t(run) * 4u);
      values += run;
      reg_idx += run;
      remaining -= run;
    }
    if (state_changed) {
      ++draw_state_reg_gen_;
    }
    return;
  }
  CommandProcessor::WriteRegisterRangeFromRing(ring, base, num_registers);
}

void MetalCommandProcessor::OnRegistersRestoredRaw(uint32_t first_register,
                                                   uint32_t register_count) {
  MarkShaderConstantRangeDirty(first_register, register_count);
  ++draw_state_reg_gen_;
  ++fetch_static_info_gen_;
  pipeline_fast_.valid = false;
  sysconst_fast_.valid = false;
  // Trace playback restores register snapshots without WriteRegister: every
  // fetch constant in the range is dirty and its cached sign/plain state stale.
  constexpr uint32_t kFetchBase = 0x4800u;
  constexpr uint32_t kFetchEnd = kFetchBase + 32u * 6u;
  const uint32_t first = std::max(first_register, kFetchBase);
  const uint32_t end = std::min(first_register + register_count, kFetchEnd);
  if (first >= end) {
    return;
  }
  for (uint32_t slot = (first - kFetchBase) / 6u;
       slot <= (end - 1u - kFetchBase) / 6u; ++slot) {
    fetch_constant_dirty_mask_ |= 1u << slot;
    tex_dep_dirty_fetch_mask_ |= 1u << slot;
    fetch_plain_known_mask_ &= ~(1u << slot);
    fetch_route_valid_mask_ &= ~(uint64_t(3u) << (slot * 2u));
    fetch_static_route_valid_mask_ &= ~(uint64_t(3u) << (slot * 2u));
    fetch_sampler_valid_mask_ &= ~(1u << slot);
    bind_memo_fetch_written_ |= 1u << slot;
  }
  fetch_constants_dirty_ = true;
  ++fetch_static_generation_;
}

void* MetalCommandProcessor::PrepareSideTransferCommandBuffer() {
  // The caller encodes its own pass on the side buffer: an open discrete
  // mirror upload blit must end first (encode order is execution order, so
  // the load still sees the bytes uploaded before it).
  EndDiscreteUploadBlit();
  return EnsureSideCommandBuffer();
}

void* MetalCommandProcessor::EnsureSideCommandBuffer() {
  // No pass boundary: the side buffer is committed ahead of the frame one
  // (CommitSideCommandBuffer), so a load encoded here executes before every
  // draw of this submission. Only valid while a frame command buffer exists,
  // or the ordering claim has nothing to be ahead of.
  if (!frame_command_buffer_) {
    return nullptr;
  }
  if (!side_command_buffer_) {
    auto* provider =
        static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider());
    if (!provider || !provider->command_queue()) {
      return nullptr;
    }
    id<MTLCommandQueue> queue =
        (__bridge id<MTLCommandQueue>)provider->command_queue();
    id<MTLCommandBuffer> command_buffer = MakeAttributedCommandBuffer(queue);
    if (!command_buffer) {
      return nullptr;
    }
    command_buffer.label = @"side loads";
    side_command_buffer_ = (__bridge_retained void*)command_buffer;
  }
  return side_command_buffer_;
}

void MetalCommandProcessor::CommitSideCommandBuffer(uint64_t submission,
                                                    uint64_t submit_epoch) {
  EndDiscreteUploadBlit();
  if (!side_command_buffer_) {
    return;
  }
  id<MTLCommandBuffer> command_buffer =
      (__bridge_transfer id<MTLCommandBuffer>)side_command_buffer_;
  side_command_buffer_ = nullptr;
  // A fault here is a fault of the submission whose textures it loaded: the
  // same record the frame buffer's handler writes (minus the epoch
  // reservation, which the frame buffer owns), so DrainFaultedCommandBuffers
  // invalidates the routed textures of this submission as usual.
  [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
    if (cb.status == MTLCommandBufferStatusError && submission) {
      std::lock_guard<std::mutex> lock(fault_mutex_);
      faulted_completions_.push_back(
          FaultedCompletion{(__bridge_retained void*)cb, submission,
                            submit_epoch});
    }
  }];
  FlushResidencySet();
  [command_buffer commit];
}

// ---------------------------------------------------------------------------
// DEBUG TOGGLES (environment variables) — the Metal backend is under active
// bring-up; these enable fast in-agent/on-device bisection without rebuilds.
//   XE_METAL_DISABLE_GEO=1     rect/point geometry emulation off (skip fallback)
//   XE_METAL_NO_SIGNS=1        texture signedness/gamma decode off
//   XE_METAL_NO_CENTROID=1     force center interpolation (no centroid at MSAA)
//   XE_METAL_NO_SMALL_DEPTH=1  depth test off for small-pitch (lighting) draws
//   XE_METAL_NO_WRITEBACK=1    small-resolve guest-memory writeback off
//   XE_METAL_WB_HOLD=1         enable diagnostic exposure hold-last-value (A/B;
//                              default off so canonical zero stays exact)
//   XE_METAL_SERIALIZE_RESOLVES=1  commit+wait after each resolve (hazard A/B)
//   XE_METAL_NO_RESOLVE_COMMIT=1   disable the default commit-before-resolve
//   XE_METAL_STAGE3=0         disable stage 3 (guest-RAM resolve reads/writes,
//                             DEFAULT ON since the copy_dest_swap fix: gate
//                             at-or-better on every trace and SF4's column
//                             resolves need exact-address placement)
//   XE_METAL_COLOR_BRIDGE=1    restore the color RT-as-texture bridge (A/B;
//                             default = fetches read guest RAM, stage 3)
//   XE_METAL_FAULT_INJECT=1    deliberately reproduce the bindless page fault
//   XE_METAL_EXPO_TRACE=hash  per-swap exposure-loop telemetry (MetalExpo
//                             lines: wb value / tonemap-PS c0 / present luma)
//   XE_METAL_DUMP_RT=N        dump bound color RT texture to /tmp at draw N
//   XE_METAL_CHAIN_TRACE=hex,hex  per-swap 4px fingerprint of each base's
//                             snapshot (MetalChain lines; find what alternates)
//   XE_METAL_FLUSH_ALL_UPLOADS=1   flush before any mid-frame upload (hazard A/B)
//   XE_METAL_SAMPLE_EDRAM_SELF_CHECK=1  validate a restored canonical snapshot
//                             with a full 10 MiB dump/materialize/pack pass
//   XE_METAL_PRESENT_BASE=hex  present that resolved snapshot + exact readback
//   XE_METAL_PEEK=hex,hex,...  log guest-RAM words at addresses (ground truth)
//   XE_METAL_DUMP_PS=hexhash   dump that PS + paired VS ucode disasm to /tmp
//   XE_METAL_NO_CULL=1         force MTLCullModeNone on every draw (coverage A/B)
//   XE_METAL_NO_DEPTH_TEST=1   force depth compare ALWAYS (coverage vs depth A/B)
//   XE_CAPTURE_CONSTS=N        with --capture_dir: dump shader constant banks
//                              at draw N to consts_N.bin (shared CP path)
// Diagnostics logged: MetalRTConfig (unique RT configs), MetalZCfg (depth
// configs), MetalLightProducer (small-pitch draw inputs), MetalRTConsumer
// (snapshot-sampling passes), MetalB1 (packed-vs-direct constants),
// MetalDepthResolve / resolve-owner / resolve-clear / writeback one-shots.
// ---------------------------------------------------------------------------

// Crash-capture: JC2-on-Metal aborts recurrently via _objc_terminate — an
// uncaught ObjC/Metal exception (e.g. an MTL validation error thrown from a
// background thread) whose MESSAGE is lost in the bare abort. ObjC exceptions
// are thrown through the C++ ABI on arm64, so std::current_exception() captures
// the NSException and it can be @caught and logged. Installed once at Metal
// backend setup; chains to the previous handler so behavior is otherwise
// unchanged. Pair with MTL_DEBUG_LAYER=1 (and MallocGuardEdges for the
// separate double-free track) when hunting the abort on-device.
namespace {
std::terminate_handler g_prev_terminate = nullptr;
void MetalTerminateHandler() {
  std::exception_ptr eptr = std::current_exception();
  if (eptr) {
    // @catch only accepts ObjC pointer types; route everything else back
    // through a nested C++ catch to recover the std::exception message.
    @try {
      std::rethrow_exception(eptr);
    } @catch (NSException* ex) {
      XELOGE("Metal FATAL: uncaught NSException {}: {}",
             ex.name ? ex.name.UTF8String : "(null)",
             ex.reason ? ex.reason.UTF8String : "(null)");
      fprintf(stderr, "Metal FATAL: uncaught NSException %s: %s\n",
              ex.name ? ex.name.UTF8String : "(null)",
              ex.reason ? ex.reason.UTF8String : "(null)");
      for (NSString* frame in ex.callStackSymbols) {
        XELOGE("  {}", frame.UTF8String);
      }
    } @catch (...) {
      try {
        std::rethrow_exception(eptr);
      } catch (const std::exception& e) {
        XELOGE("Metal FATAL: uncaught std::exception: {}", e.what());
      } catch (...) {
        XELOGE("Metal FATAL: uncaught non-standard exception");
      }
    }
  }
  if (g_prev_terminate) {
    g_prev_terminate();
  }
  std::abort();
}
void InstallMetalCrashCapture() {
  static bool s_installed = false;
  if (s_installed) {
    return;
  }
  s_installed = true;
  g_prev_terminate = std::set_terminate(&MetalTerminateHandler);
}

}  // namespace

// XE_METAL_VALIDATION_OFF_OTHER=compute|render|all (diagnostic, with
// MTL_SHADER_VALIDATION=1): pipelines other than the guest draw pipelines
// (which XE_METAL_VALIDATION_OFF sets explicitly) are created without shader
// validation, by hooking the device's pipeline-creation methods. Compute
// pipelines here are built from bare functions, which carry no per-pipeline
// validation setting, so the hook rebuilds them from a descriptor. Returns
// pass through as raw pointers: these are "new" methods (+1 references).
namespace {
IMP g_validation_off_render = nullptr;
IMP g_validation_off_render_options = nullptr;
std::atomic<uint32_t> g_validation_off_logged{0};

void LogValidationOffPipeline(const char* kind, void* state) {
  if (!state ||
      g_validation_off_logged.fetch_add(1, std::memory_order_relaxed) >= 32) {
    return;
  }
  if (@available(macOS 15.0, *)) {
    id object = (__bridge id)state;
    MTLShaderValidation validation = MTLShaderValidationDefault;
    if ([object conformsToProtocol:@protocol(MTLComputePipelineState)]) {
      validation = ((id<MTLComputePipelineState>)object).shaderValidation;
    } else if ([object conformsToProtocol:@protocol(MTLRenderPipelineState)]) {
      validation = ((id<MTLRenderPipelineState>)object).shaderValidation;
    }
    XELOGI("MetalValidationOffOther: {} pipeline created, shaderValidation={}",
           kind, int(validation));
  }
}

void* ValidationOffComputeFromFunction(__unsafe_unretained id self, SEL,
                                       __unsafe_unretained id function,
                                       NSError* __autoreleasing* error) {
  void* state = nullptr;
  if (@available(macOS 15.0, *)) {
    MTLComputePipelineDescriptor* descriptor =
        [[MTLComputePipelineDescriptor alloc] init];
    descriptor.computeFunction = function;
    descriptor.shaderValidation = MTLShaderValidationDisabled;
    state = ((void* (*)(id, SEL, id, NSUInteger, id*, NSError* __autoreleasing*))
                 objc_msgSend)(
        self,
        @selector(newComputePipelineStateWithDescriptor:options:reflection:error:),
        descriptor, MTLPipelineOptionNone, nullptr, error);
  }
  LogValidationOffPipeline("compute", state);
  return state;
}

void* ValidationOffRender(__unsafe_unretained id self, SEL selector,
                          __unsafe_unretained MTLRenderPipelineDescriptor* desc,
                          NSError* __autoreleasing* error) {
  if (@available(macOS 15.0, *)) {
    if (desc.shaderValidation == MTLShaderValidationDefault) {
      desc.shaderValidation = MTLShaderValidationDisabled;
    }
  }
  void* state = ((void* (*)(id, SEL, id, NSError* __autoreleasing*))
                     g_validation_off_render)(self, selector, desc, error);
  LogValidationOffPipeline("render", state);
  return state;
}

void* ValidationOffRenderOptions(
    __unsafe_unretained id self, SEL selector,
    __unsafe_unretained MTLRenderPipelineDescriptor* desc,
    MTLPipelineOption options, id* reflection,
    NSError* __autoreleasing* error) {
  if (@available(macOS 15.0, *)) {
    if (desc.shaderValidation == MTLShaderValidationDefault) {
      desc.shaderValidation = MTLShaderValidationDisabled;
    }
  }
  void* state =
      ((void* (*)(id, SEL, id, MTLPipelineOption, id*,
                  NSError* __autoreleasing*))g_validation_off_render_options)(
          self, selector, desc, options, reflection, error);
  LogValidationOffPipeline("render", state);
  return state;
}

void InstallValidationOffHooks(id<MTLDevice> device) {
  static bool s_installed = false;
  const char* mode = std::getenv("XE_METAL_VALIDATION_OFF_OTHER");
  if (s_installed || !mode || !device) {
    return;
  }
  s_installed = true;
  const bool compute = !std::strcmp(mode, "compute") || !std::strcmp(mode, "all");
  const bool render = !std::strcmp(mode, "render") || !std::strcmp(mode, "all");
  Class device_class = object_getClass(device);
  if (compute) {
    SEL selector = @selector(newComputePipelineStateWithFunction:error:);
    Method method = class_getInstanceMethod(device_class, selector);
    if (method) {
      class_replaceMethod(device_class, selector,
                          (IMP)ValidationOffComputeFromFunction,
                          method_getTypeEncoding(method));
    }
  }
  if (render) {
    SEL selector = @selector(newRenderPipelineStateWithDescriptor:error:);
    Method method = class_getInstanceMethod(device_class, selector);
    if (method) {
      g_validation_off_render =
          class_getMethodImplementation(device_class, selector);
      class_replaceMethod(device_class, selector, (IMP)ValidationOffRender,
                          method_getTypeEncoding(method));
    }
    SEL options_selector =
        @selector(newRenderPipelineStateWithDescriptor:options:reflection:error:);
    Method options_method =
        class_getInstanceMethod(device_class, options_selector);
    if (options_method) {
      g_validation_off_render_options =
          class_getMethodImplementation(device_class, options_selector);
      class_replaceMethod(device_class, options_selector,
                          (IMP)ValidationOffRenderOptions,
                          method_getTypeEncoding(options_method));
    }
  }
  XELOGI("MetalValidationOffOther: {} on {} (compute={} render={})", mode,
         class_getName(device_class), compute, render);
}
}  // namespace

bool MetalCommandProcessor::SetupContext() {
  encode_stream_ = std::make_unique<MetalEncodeStream>();
  encode_stream_->Start(MetalEncodeStream::ModeFromEnvironment());
  // Effective submission/lifetime mode banner: config sessions were getting
  // misidentified from fps profiles alone — the log states the truth.
  void* banner_device =
      (graphics_system_ && graphics_system_->provider())
          ? static_cast<xe::ui::metal::MetalProvider*>(
                graphics_system_->provider())
                ->device()
          : nullptr;
  XELOGI(
      "MetalCommandProcessor: MODE submission={} arena={} ({} MB) retire-tags={}",
      (metal::GetMetalEnvFlags().sync_wait || !AsyncSubmissionEnabled())
          ? "SYNC-WAIT"
          : "async",
      S7ArenaResetOff() ? "reset-per-buffer" : "ring",
      UploadArenaSize(banner_device) / (1024 * 1024),
      S7TagsOff() ? "OFF" : "on");
  if (!CommandProcessor::SetupContext()) {
    return false;
  }
  InstallMetalCrashCapture();
  if (LazyPublishEnabled() && memory_ && !trace_playback_context()) {
    lazy_read_callback_handle_ = memory_->RegisterPhysicalMemoryReadCallback(
        &MetalCommandProcessor::LazyReadCallbackThunk, this);
    XELOGI("MetalCommandProcessor: lazy RAM publication ON (read watches)");
  }
  // Surface active debug toggles prominently so logs are self-describing.
  static const char* kDebugEnvs[] = {
      "XE_METAL_DISABLE_GEO",
      "XE_METAL_NO_WRITEBACK",   "XE_METAL_WB_HOLD",
      "XE_METAL_SERIALIZE_RESOLVES", "XE_METAL_FLUSH_ALL_UPLOADS",
      "XE_METAL_FAULT_INJECT",  "XE_METAL_EXPO_TRACE",
      "XE_METAL_NO_RESOLVE_COMMIT",
      "XE_METAL_COLOR_BRIDGE",  "XE_METAL_STAGE3",
      "XE_METAL_SAMPLE_EDRAM",  "XE_METAL_SAMPLE_EDRAM_RASTER",
      "XE_METAL_MEMEXPORT",
      "XE_METAL_PRESENT_BASE",
  };
  for (const char* env : kDebugEnvs) {
    if (const char* value = std::getenv(env)) {
      XELOGW("MetalCommandProcessor: DEBUG TOGGLE {}={}", env, value);
    }
  }
  auto* provider =
      static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider());
  void* device = provider ? provider->device() : nullptr;
  InstallValidationOffHooks((__bridge id<MTLDevice>)device);
  if (provider) {
    InstallCbEncoderRing(
        (__bridge id<MTLCommandQueue>)provider->command_queue());
  }
  if (!device) {
    XELOGE("MetalCommandProcessor: no Metal device from provider");
    return false;
  }
  {
    // implement-metal-draw-resolution-scaling: draw_resolution_scale_x/y
    // (1..3 per axis on Metal) apply at session start.
    // XE_METAL_DRAW_RESOLUTION_SCALE=0 is the kill switch that keeps every
    // session at 1x whatever the configuration says.
    const char* kill_value = std::getenv("XE_METAL_DRAW_RESOLUTION_SCALE");
    const bool scaling_killed = kill_value && kill_value[0] == '0';
    // Scaling exists only on the canonical EDRAM raster path; its rollbacks
    // keep the session at 1x.
    const bool canonical_raster =
        MetalRenderTargetCache::CanonicalRasterConfigured();
    const bool scaled_rendering_enabled = !scaling_killed && canonical_raster;
    const metal::MetalDrawResolutionScale scale =
        metal::ResolveMetalDrawResolutionScale(cvars::draw_resolution_scale_x,
                                               cvars::draw_resolution_scale_y,
                                               scaled_rendering_enabled);
    if (scale.clamped) {
      XELOGW(
          "MetalCommandProcessor: draw resolution scale {}x{} clamped to {}x{} "
          "(the Metal renderer supports 1 to {} per axis)",
          cvars::draw_resolution_scale_x, cvars::draw_resolution_scale_y,
          scale.requested_x, scale.requested_y,
          metal::kMetalMaxDrawResolutionScale);
    }
    if (scale.x != scale.requested_x || scale.y != scale.requested_y) {
      XELOGW(
          "MetalCommandProcessor: draw resolution scale {}x{} requested; "
          "rendering at 1x ({})",
          scale.requested_x, scale.requested_y,
          scaling_killed ? "XE_METAL_DRAW_RESOLUTION_SCALE=0"
                         : "canonical EDRAM raster disabled by "
                           "XE_METAL_SAMPLE_EDRAM / _RASTER");
    } else if (scale.x != 1 || scale.y != 1) {
      XELOGI("MetalCommandProcessor: draw resolution scale {}x{}", scale.x,
             scale.y);
    }
    draw_resolution_scale_x_ = scale.x;
    draw_resolution_scale_y_ = scale.y;
    zpd_draw_resolution_scale_x_ = scale.x;
    zpd_draw_resolution_scale_y_ = scale.y;
  }
  pipeline_cache_ = std::make_unique<MetalPipelineCache>(
      device, draw_resolution_scale_x_, draw_resolution_scale_y_);
  if (!pipeline_cache_->Initialize()) {
    XELOGE("MetalCommandProcessor: pipeline cache init failed");
    return false;
  }
  render_target_cache_ = std::make_unique<MetalRenderTargetCache>(
      *register_file_, *memory_, &trace_writer_, *this, device,
      draw_resolution_scale_x_, draw_resolution_scale_y_);
  if (!render_target_cache_->Initialize()) {
    XELOGE("MetalCommandProcessor: render target cache init failed");
    return false;
  }
  // Zero-copy runtime cost evidence (pre-gate tasks 6.3/6.4), parsed ONCE with
  // the same exact-"1" rule the alias gate uses. Enabled before the shared
  // memory exists so no production operation can run un-metered in an enabled
  // run, and left disabled -- hence structurally inert -- for every other value.
  zero_copy_cost_.SetEnabled(
      metal::IsZeroCopyReportEnabled(std::getenv(metal::kZeroCopyReportEnvVar)));
  shared_memory_ = std::make_unique<MetalSharedMemory>(*memory_, device);
  shared_memory_->SetTraceWriter(&trace_writer_);
  shared_memory_->SetSubmissionProvider([this]() {
    return S7TagsOff() ? 0 : CurrentEncodingSubmission();
  });
  shared_memory_->SetFastSubmissionCounter(&submission_counter_, S7TagsOff());
  shared_memory_->SetHasDeferredWritebacksPtr(nullptr,
                                              &deferred_wb_region_mask_);
  // Zero-copy overlap evidence (pre-gate tasks 5.1/5.2). Installed before
  // Initialize so the observer is armed before the physical invalidation
  // callback exists, and never reassigned afterwards -- the faulting guest
  // thread reads one of them.
  //
  // The execution provider is NOT the S7-governed one above. That one returns 0
  // whenever S7TagsOff() is true, which is every default launch, and zero is
  // the observer's idle sentinel: reusing it would stamp every page "unclaimed"
  // and make the overlap counter permanently zero for a reason unrelated to
  // whether an overlap occurred. This one always reports the real encoding
  // submission.
  shared_memory_->SetOverlapSubmissionProvider(
      [this]() { return CurrentEncodingSubmission(); });
  // The completion source, independent of the stamps: one acquire load of the
  // high-water mark the submission-completion handler publishes.
  shared_memory_->SetOverlapCompletedSubmissionProvider([this]() {
    return completed_submission_.load(std::memory_order_acquire);
  });
  if (!shared_memory_->Initialize()) {
    XELOGE("MetalCommandProcessor: shared memory init failed");
    return false;
  }
  // Not validated under frame-trace capture/playback (they restore and
  // record the CPU mirror directly); a live-play setting.
  discrete_mirror_ = shared_memory_->is_discrete_mirror();
  // Intra-frame rewrite hazard: commit + wait the open frame so already-
  // encoded draws consume the pre-rewrite bytes (also resets the consumed-
  // range set). Runs from inside RequestConsumedRange, which is only called
  // before the draw's encoder opens.
  // Must WAIT: the caller is about to memcpy over shared-buffer ranges that
  // in-flight submissions read.
  shared_memory_->SetHazardFlushCallback([this]() {
    EndFrameEncoderAndWait(metal::SeamBoundaryReason::kHazardFlush);
  });
  // Stage 3 (optimize-metal-gpu-resident-resolve-coherence): the hazard
  // no longer waits. The open buffer is committed (its draws read the old
  // bytes at execution) and the new bytes ride a blit in the next buffer.
  shared_memory_->SetHazardCommitCallback([this]() {
    EndFrameEncoder(metal::SeamBoundaryReason::kHazardFlush);
  });
  shared_memory_->SetStagedUploadCallback(
      [this](uint32_t offset, uint32_t length, bool allow_side,
             bool* encoded_on_side_out) {
        return StageHazardUpload(offset, length, allow_side,
                                 encoded_on_side_out);
      });
  shared_memory_->SetCpuWriteCallback(
      [this](uint32_t offset, uint32_t length) {
        EncodeDiscreteMirrorUpload(offset, length);
      });
  shared_memory_->SetVramFetchHooks(
      [this]() { return CurrentEncodingSubmission(); },
      [this]() { return completed_submission_.load(std::memory_order_acquire); },
      [this](uint64_t submission) {
        return WaitForSubmission(submission, 4000, nullptr);
      });
  shared_memory_->SetCompletedSubmissionProvider([this]() {
    return completed_submission_.load(std::memory_order_acquire);
  });
  // Frame-trace fidelity: an upload's source range is recorded only after
  // the pending producers over it have converged to RAM (the same host-read
  // preparation the RAM frontbuffer present uses).
  shared_memory_->SetTracePublishCallback([this](uint32_t start,
                                                 uint32_t length) {
    if (trace_writer_.is_open()) {
      PrepareGuestMemoryForHostRead(start, length);
    }
  });
  shared_memory_->SetPreConsumeRangeCallback([this](uint32_t start,
                                                    uint32_t length) {
    if (!deferred_writebacks_.empty()) {
      MaterializeDeferredWritebacksForRange(start, length, /*from_cpu=*/false);
    }
  });
  // Straddler fix: uploads copy around pending GPU-current spans (the
  // pending lists live on this thread, the same one that uploads).
  shared_memory_->SetGpuCurrentSpanProvider(
      [this](uint32_t start, uint32_t length,
             std::vector<std::pair<uint32_t, uint32_t>>* out) {
        // XE_METAL_GPU_CURRENT_SKIP=0 (diagnostic): report no GPU-current
        // spans, so uploads copy guest RAM over pending GPU output too.
        static const bool s_skip = metal::ParseMetalEnvironmentFlag(
            std::getenv("XE_METAL_GPU_CURRENT_SKIP"), true);
        if (!s_skip) {
          return;
        }
        const uint64_t end = uint64_t(start) + length;
        // The producer index's page bitmap holds every pending writeback and
        // memexport range: no bit on the upload's 64 KiB pages means neither
        // walk below can find an overlap (uploads with no pending producer
        // nearby were walking both whole queues, ~1% of Red Dead's command
        // processor).
        const bool s_index_early_out = metal::GetMetalEnvFlags().producer_index;
        if (length && end <= (uint64_t(8192) << 16) && s_index_early_out) {
          EnsureProducerIndex();
          const uint32_t first = start >> 16;
          const uint32_t last =
              uint32_t(std::min<uint64_t>(end - 1u, 0xFFFFFFFFull) >> 16);
          bool any = false;
          for (uint32_t page = first; page <= last && page < 8192u; ++page) {
            if (producer_index_.pages[page >> 6] &
                (uint64_t(1) << (page & 63u))) {
              any = true;
              break;
            }
          }
          if (!any) {
            return;
          }
        }
        for (const PendingWriteback& wb : pending_writebacks_) {
          if (!wb.gpu_current || wb.staging) {
            continue;
          }
          const uint32_t wb_len = wb.range_bytes();
          if (wb.guest_addr < end && uint64_t(wb.guest_addr) + wb_len > start) {
            out->emplace_back(wb.guest_addr, wb_len);
          }
        }
        for (const PendingMemexport& me : pending_memexports_) {
          if (me.base_address < end &&
              uint64_t(me.base_address) + me.size_bytes > start) {
            out->emplace_back(me.base_address, me.size_bytes);
          }
        }
        // Only bytes the lazy table still OWNS are the GPU's newest. A page
        // it has published holds the same bytes in RAM, and a CPU write after
        // that publication makes RAM newer: skipping the upload there fed
        // Child of Eden's video copy (a vertex buffer the game placed over a
        // retired 832x624 resolve) the resolve's bytes instead of the decoded
        // frame. XE_METAL_GPU_CURRENT_OWNED_ONLY=0 restores whole-span skips.
        // Not in trace playback: a trace restore replays capture-time RAM, not
        // a newer guest write, and the frame's GPU output must survive it
        // (e63bb82d4); the whole-span skip is what keeps playback exact.
        static const bool s_owned_only = metal::ParseMetalEnvironmentFlag(
            std::getenv("XE_METAL_GPU_CURRENT_OWNED_ONLY"), true);
        if (s_owned_only && !trace_playback_context() &&
            lazy_read_callback_handle_ && !out->empty()) {
          std::vector<std::pair<uint32_t, uint32_t>> owned;
          for (const auto& span : *out) {
            uint32_t s0 = std::max(span.first, start);
            uint64_t s1 =
                std::min<uint64_t>(uint64_t(span.first) + span.second, end);
            if (s0 < s1) {
              lazy_publication_.OwnedRanges(s0, uint32_t(s1 - s0), &owned);
            }
          }
          out->swap(owned);
        }
        // Ordering census (XE_METAL_LAZY_ORDER_CENSUS): a pending span the
        // lazy table no longer owns was already published to RAM, so RAM and
        // the buffer agree unless the CPU wrote after the publication. A
        // difference there is a CPU write the upload skip keeps from the GPU.
        const bool s_skip_census = metal::GetMetalEnvFlags().lazy_order_census;
        if (s_skip_census && !out->empty() && lazy_read_callback_handle_) {
          id<MTLBuffer> buffer =
              (__bridge id<MTLBuffer>)shared_memory_->GetCpuBuffer();
          const uint8_t* contents =
              buffer ? static_cast<const uint8_t*>(buffer.contents) : nullptr;
          static uint64_t s_unowned_spans = 0, s_realized = 0;
          for (const auto& span : *out) {
            uint32_t s0 = std::max(span.first, start);
            uint32_t s1 = uint32_t(
                std::min<uint64_t>(uint64_t(span.first) + span.second, end));
            if (!contents || s0 >= s1 ||
                lazy_publication_.OldestOwnerBefore(s0, s1 - s0, UINT64_MAX)) {
              continue;
            }
            const uint8_t* ram = memory_->TranslatePhysical<const uint8_t*>(s0);
            uint32_t differing = 0;
            for (uint32_t i = 0; ram && i < s1 - s0; ++i) {
              differing += ram[i] != contents[s0 + i] ? 1u : 0u;
            }
            ++s_unowned_spans;
            if (differing) {
              ++s_realized;
            }
            if (differing || s_unowned_spans <= 16) {
              XELOGW(
                  "MetalSkipCensus: upload {:08X}+{:X} skips unowned pending "
                  "span {:08X}+{:X}: {} bytes differ (realized {}/{} spans)",
                  start, length, s0, s1 - s0, differing, s_realized,
                  s_unowned_spans);
            }
          }
        }
      });
  // PP1 + PP2-auto: the shared PrimitiveProcessor normalization authority for
  // routed native restart-disabled line/triangle list/strip draws and
  // auto-indexed triangle fans. Depends on shared_memory_ (constructed above).
  // A failure leaves primitive_processor_ null and every draw falls back to the
  // inline path (behavior-preserving), including auto fans.
  {
    // Quad lists as triangle lists everywhere (2026-10-18): on the M1 Max
    // under macOS 27.0.1 the shader-converter object+mesh quad pipelines made
    // the GPU abort Red Dead Redemption's scene pass ~1,000 times a session
    // ("Insufficient Memory"). The conversion is the one other GPUs always
    // used ((0,1,2),(0,2,3) per quad, the shared table's order); reordering
    // it to the mesh path's 0,1,3,2 strip broke Viva Pinata's water, while
    // this order renders it and the mesh path drew it as green spikes.
    const char* v = std::getenv("XE_METAL_QUAD_CONVERT");
    convert_auto_quads_ = v ? (v[0] == '1') : cvars::metal_quad_lists_as_triangles;
    XELOGI("MetalCommandProcessor: quad lists via {}",
           convert_auto_quads_ ? "triangle-list conversion"
                               : "geometry emulation");
  }
  primitive_processor_ = std::make_unique<MetalPrimitiveProcessor>(*register_file_, *memory_,
                                                                   trace_writer_, *shared_memory_);
  if (!primitive_processor_->Initialize(convert_auto_quads_)) {
    XELOGE("MetalCommandProcessor: primitive processor init failed; routing "
           "disabled, all draws stay on the inline path");
    primitive_processor_.reset();
  }
  if (!InitializeDrawResources(device)) {
    XELOGE("MetalCommandProcessor: draw resource init failed");
    return false;
  }
  return true;
}

bool MetalCommandProcessor::InitializeDrawResources(void* device_ptr) {
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_ptr;

  // Mesh-shader support gates the geometry-emulation (rectangle/point/quad) path.
  // Apple Silicon is Apple7+; Mac2 covers AMD on macOS. Mirrors XeniOS.
  mesh_shader_supported_ = [device supportsFamily:MTLGPUFamilyApple7] ||
                           [device supportsFamily:MTLGPUFamilyMac2];
  // Diagnostic A/B: XE_METAL_DISABLE_GEO=1 forces the rect-list SKIP fallback so
  // the geometry-emulation output can be compared against no-geometry.
  if (std::getenv("XE_METAL_DISABLE_GEO")) {
    mesh_shader_supported_ = false;
  }
  // Rectangle lists in the vertex shader on non-Apple GPUs: the Radeon Pro
  // 580X's shader compiler (Polaris) crashes building every MSC geometry
  // emulation pipeline (MTLCompilerService segfault in register allocation,
  // XPC_ERROR_CONNECTION_INTERRUPTED), so all rectangle lists were dropped
  // there. Pre-Metal 3 GPUs only: on the RX 6900 XT geometry emulation
  // compiles and the per-draw index tables cost Mafia II ~9% (80.6 vs 72.3
  // fps). XE_METAL_RECT_VS=0/1 overrides.
  bool metal3 = false;
  if (@available(macOS 13.0, *)) {
    metal3 = [device supportsFamily:MTLGPUFamilyMetal3];
  }
  is_apple_gpu_ = [device supportsFamily:MTLGPUFamilyApple7];
  rect_vs_expansion_ = !is_apple_gpu_ && !metal3;
  if (const char* v = std::getenv("XE_METAL_RECT_VS")) {
    rect_vs_env_set_ = true;
    rect_vs_expansion_ = v[0] == '1';
    rect_vs_env_forced_ = rect_vs_expansion_;
  }
  if (rect_vs_expansion_) {
    XELOGI("MetalCommandProcessor: rectangle lists expand in the vertex "
           "shader");
  }
  // Apple GPUs older than Apple9 (GeometryPayloadGuardVertexSize).
  {
    bool apple9 = false;
    if (@available(macOS 14.0, *)) {
      apple9 = [device supportsFamily:MTLGPUFamilyApple9];
    }
    geometry_payload_guard_ =
        [device supportsFamily:MTLGPUFamilyApple7] && !apple9 &&
        cvars::metal_geometry_payload_guard;
    if (const char* v = std::getenv("XE_METAL_GEO_PAYLOAD_GUARD")) {
      geometry_payload_guard_ = v[0] == '1';
    }
    if (geometry_payload_guard_) {
      XELOGI("MetalCommandProcessor: geometry emulation payload guard on");
    }
  }


  const uint32_t upload_arena_bytes = UploadArenaSize(device_ptr);
  upload_arena_ =
      std::make_unique<MetalUploadArena>(device_ptr, upload_arena_bytes);
  if (!upload_arena_->Initialize()) {
    return false;
  }
  XELOGI("MetalUploadArena: {} MiB ({})", upload_arena_bytes >> 20,
         upload_arena_->is_managed() ? "managed VRAM" : "shared");
  InitializeMemoryPressureMonitor();

  // On discrete GPUs, place hot read-mostly descriptor heaps and system tables
  // in Managed VRAM so shader waves fetch them from GDDR6/Infinity Cache rather
  // than PCIe 3.0. Apple Silicon (hasUnifiedMemory) keeps StorageModeShared.
  const bool discrete_managed = upload_arena_->is_managed();
  const MTLResourceOptions static_buf_opts =
      discrete_managed ? MTLResourceStorageModeManaged
                       : MTLResourceStorageModeShared;
  const MTLResourceOptions desc_heap_opts =
      discrete_managed ? MTLResourceStorageModeManaged
                       : (MTLResourceStorageModeShared |
                          MTLResourceCPUCacheModeWriteCombined);

  // Small buffer standing in for inactive CBV slots so MSC never dereferences a
  // null gpuAddress.
  id<MTLBuffer> null_buffer =
      [device newBufferWithLength:256 options:static_buf_opts];
  if (!null_buffer) {
    return false;
  }
  std::memset([null_buffer contents], 0, 256);
  if (discrete_managed) {
    [null_buffer didModifyRange:NSMakeRange(0, 256)];
  }
  null_buffer_ = (__bridge_retained void*)null_buffer;

  // 1x1 null texture + default sampler so unbound bindless samples are safe.
  // Bring-up diagnostic: fill it mid-gray (not black) so geometry that samples
  // still-unimplemented textures shows up as visible gray shapes instead of
  // rendering black — proving the geometry is there and the gap is the texture
  // cache. (Turns black post-process composites gray.)
  // MUST be a 2D ARRAY texture (see MetalTextureCache): the guest shaders sample
  // texture2d_array, so a plain 2D null texture would sample as garbage.
  MTLTextureDescriptor* null_desc = [[MTLTextureDescriptor alloc] init];
  null_desc.textureType = MTLTextureType2DArray;
  null_desc.pixelFormat = MTLPixelFormatRGBA8Unorm;
  null_desc.width = 1;
  null_desc.height = 1;
  null_desc.arrayLength = 1;
  null_desc.mipmapLevelCount = 1;
  null_desc.usage = MTLTextureUsageShaderRead;
  null_desc.storageMode = MTLStorageModeShared;
  id<MTLTexture> null_texture = [device newTextureWithDescriptor:null_desc];
  if (!null_texture) {
    return false;
  }
  // The null texture samples as transparent black (0, 0, 0, 0), matching the
  // D3D12 null shader resource view and the Vulkan null image the shared
  // texture cache binds for invalid or unserved fetches. It used to be opaque
  // mid-gray, a diagnostic value with no reference basis. No corpus frame
  // changed with this (Halo 3 12514 was byte-identical either way; its grey
  // sprite squares were the narrow-format host swizzle, see
  // metal_texture_cache.mm). XE_METAL_NULL_GRAY=1 restores the old gray.
  static const bool s_null_gray = std::getenv("XE_METAL_NULL_GRAY") != nullptr;
  uint8_t null_pixel[4] = {0, 0, 0, 0};
  if (s_null_gray) {
    null_pixel[0] = null_pixel[1] = null_pixel[2] = 128;
    null_pixel[3] = 255;
  }
  [null_texture replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                  mipmapLevel:0
                        slice:0
                    withBytes:null_pixel
                  bytesPerRow:4
                bytesPerImage:0];
  null_texture_ = (__bridge_retained void*)null_texture;
  id<MTLSamplerState> null_sampler =
      [device newSamplerStateWithDescriptor:[[MTLSamplerDescriptor alloc] init]];
  null_sampler_ = (__bridge_retained void*)null_sampler;

  // Bindless view/sampler heaps (arrays of IRDescriptorTableEntry). Fill every
  // slot with the null texture/sampler so any index is valid.
  id<MTLBuffer> view_heap = [device
      newBufferWithLength:kViewBindlessHeapSlots * sizeof(IRDescriptorTableEntry)
                  options:desc_heap_opts];
  sampler_heap_slots_ = uint32_t(std::min<NSUInteger>(
      kSamplerBindlessHeapSlots, device.maxArgumentBufferSamplerCount));
  id<MTLBuffer> sampler_heap = [device
      newBufferWithLength:sampler_heap_slots_ *
                          sizeof(IRDescriptorTableEntry)
                  options:desc_heap_opts];
  if (!view_heap || !sampler_heap) {
    return false;
  }
  auto* view_entries =
      static_cast<IRDescriptorTableEntry*>([view_heap contents]);
  for (uint32_t i = 0; i < kViewBindlessHeapSlots; ++i) {
    IRDescriptorTableSetTexture(&view_entries[i], null_texture, 0.0f, 0);
  }
  auto* sampler_entries =
      static_cast<IRDescriptorTableEntry*>([sampler_heap contents]);
  for (uint32_t i = 0; i < sampler_heap_slots_; ++i) {
    IRDescriptorTableSetSampler(&sampler_entries[i], null_sampler, 0.0f);
  }
  if (discrete_managed) {
    [view_heap didModifyRange:NSMakeRange(0, view_heap.length)];
    [sampler_heap didModifyRange:NSMakeRange(0, sampler_heap.length)];
  }
  view_bindless_heap_ = (__bridge_retained void*)view_heap;
  sampler_bindless_heap_ = (__bridge_retained void*)sampler_heap;

  // Fixed system view table: entry 0 = shared-memory SRV, entry 1 = null UAV.
  id<MTLBuffer> system_view = [device
      newBufferWithLength:kSystemViewEntryCount * sizeof(IRDescriptorTableEntry)
                  options:desc_heap_opts];
  if (!system_view) {
    return false;
  }
  auto* system_entries =
      static_cast<IRDescriptorTableEntry*>([system_view contents]);
  id<MTLBuffer> shared_buffer =
      (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
  IRDescriptorTableSetBuffer(&system_entries[kSystemViewSharedMemorySRV],
                             [shared_buffer gpuAddress],
                             shared_memory_->gpu_visible_length());
  IRDescriptorTableSetBuffer(&system_entries[kSystemViewNullUAV],
                             [null_buffer gpuAddress], 256);
  IRDescriptorTableSetBuffer(&system_entries[kSystemViewSharedMemoryUAV],
                             [shared_buffer gpuAddress],
                             shared_memory_->gpu_visible_length());
  if (discrete_managed) {
    [system_view didModifyRange:NSMakeRange(0, system_view.length)];
  }
  system_view_tables_ = (__bridge_retained void*)system_view;

  texture_cache_ = std::make_unique<MetalTextureCache>(
      device_ptr, memory_, shared_memory_.get(), view_bindless_heap_,
      kViewBindlessHeapSlots);
  texture_cache_->SetTraceWriter(&trace_writer_);
  if (render_target_cache_) {
    render_target_cache_->SetDeferredReleaseGuard([this](void* texture) {
      return texture_cache_ &&
             texture_cache_->RetireResolvedTargetsNaming(texture);
    });
    render_target_cache_->SetSnapshotRetireCallback([this](void* texture) {
      if (!deferred_writebacks_.empty()) {
        MaterializeDeferredWritebacksForSnapshot(texture);
      }
    });
  }
  texture_cache_->EnableTextureHeaps();
  texture_cache_->SetSkipHeapActiveTextures(EncoderDedupeEnabled());
  if (render_target_cache_ && texture_cache_->texture_heaps_enabled()) {
    render_target_cache_->SetSnapshotTextureAllocator([this](void* desc) {
      return texture_cache_ ? texture_cache_->NewHeapTexture(desc) : nullptr;
    });
  }
  texture_cache_->SetDrawResolutionScale(draw_resolution_scale_x_,
                                         draw_resolution_scale_y_);
  {
    auto* residency_provider = static_cast<xe::ui::metal::MetalProvider*>(
        graphics_system_->provider());
    InitializeResidencySet(
        device_ptr,
        residency_provider ? residency_provider->command_queue() : nullptr);
  }
  // The same null texture every heap slot is initialized to, so a slot freed
  // by a cache clear returns to a valid resource rather than an empty entry.
  texture_cache_->SetNullTexture(null_texture_);
  texture_cache_->SetSnapshotFitBlitter(
      [this](void* src, void* dst, uint32_t width, uint32_t height,
             bool prefilter) {
        if (!src || !dst || !width || !height) {
          return false;
        }
        id<MTLCommandBuffer> cb =
            (__bridge id<MTLCommandBuffer>)PrepareTransferCommandBuffer(
                uint32_t(metal::MetalTransferSite::kSnapshotFit));
        if (!cb) {
          return false;
        }
        id<MTLTexture> src_tex = (__bridge id<MTLTexture>)src;
        id<MTLTexture> dst_tex = (__bridge id<MTLTexture>)dst;
        const uint32_t prefilter_mode =
            metal::MetalScaledSnapshotFitPrefilterMode();
        const bool src_has_swizzle =
            src_tex.swizzle.red != MTLTextureSwizzleRed ||
            src_tex.swizzle.green != MTLTextureSwizzleGreen ||
            src_tex.swizzle.blue != MTLTextureSwizzleBlue ||
            src_tex.swizzle.alpha != MTLTextureSwizzleAlpha;
        const bool use_prefilter_shader =
            (prefilter && prefilter_mode > 0u &&
             (draw_resolution_scale_x_ > 1u || draw_resolution_scale_y_ > 1u)) ||
            src_has_swizzle;
        if (use_prefilter_shader &&
            src_tex.textureType == MTLTextureType2DArray &&
            dst_tex.textureType == MTLTextureType2DArray &&
            (dst_tex.usage & MTLTextureUsageShaderWrite)) {
          if (!snapshot_fit_prefilter_pso_) {
            NSError* err = nil;
            id<MTLLibrary> lib = [src_tex.device
                newLibraryWithSource:
                    [NSString stringWithUTF8String:
                                  metal::kMetalSnapshotFitPrefilterMsl]
                             options:nil
                               error:&err];
            id<MTLFunction> fn =
                lib ? [lib newFunctionWithName:@"snapshot_fit_prefilter_cs"]
                    : nil;
            id<MTLComputePipelineState> pso =
                fn ? [src_tex.device newComputePipelineStateWithFunction:fn
                                                                   error:&err]
                   : nil;
            if (pso) {
              snapshot_fit_prefilter_pso_ = (__bridge_retained void*)pso;
            } else {
              XELOGW("MetalSnapshotFitPrefilter: pipeline failed: {}",
                     err ? err.localizedDescription.UTF8String : "?");
            }
          }
          if (snapshot_fit_prefilter_pso_) {
            const bool apply_prefilter =
                prefilter && prefilter_mode > 0u &&
                (draw_resolution_scale_x_ > 1u ||
                 draw_resolution_scale_y_ > 1u);
            const metal::MetalScaledSnapshotFitPrefilterParams params{
                width,
                height,
                apply_prefilter
                    ? metal::MetalScaledSnapshotFitPrefilterOffset(
                          draw_resolution_scale_x_, prefilter_mode)
                    : 0.0f,
                apply_prefilter
                    ? metal::MetalScaledSnapshotFitPrefilterOffset(
                          draw_resolution_scale_y_, prefilter_mode)
                    : 0.0f,
            };
            id<MTLComputePipelineState> pso =
                (__bridge id<MTLComputePipelineState>)
                    snapshot_fit_prefilter_pso_;
            id<MTLComputeCommandEncoder> comp = [cb computeCommandEncoder];
            comp.label = @"texcache:snapshot-fit-prefilter";
            [comp setComputePipelineState:pso];
            [comp setTexture:src_tex atIndex:0];
            [comp setTexture:dst_tex atIndex:1];
            [comp setBytes:&params length:sizeof(params) atIndex:0];
            const NSUInteger tw = pso.threadExecutionWidth;
            const NSUInteger th = std::max<NSUInteger>(
                1, pso.maxTotalThreadsPerThreadgroup / tw);
            [comp dispatchThreads:MTLSizeMake(width, height, 1)
                threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
            [comp endEncoding];
            static uint64_t s_pf_count = 0;
            if (++s_pf_count == 1u) {
              XELOGI("MetalSnapshotFitPrefilter: engaged mode={} {}x{} "
                     "offset=({:.2f},{:.2f})",
                     prefilter_mode, width, height, params.offset_x,
                     params.offset_y);
            }
            return true;
          }
        }
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        blit.label = @"texcache:snapshot-fit";
        [blit copyFromTexture:src_tex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(width, height, 1)
                    toTexture:dst_tex
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        return true;
      });
  // Heap-allocated fitted snapshot views (discrete GPUs) start zeroed: blit
  // row strips from one 4 MiB GPU-zeroed buffer, ordered before the fit blit.
  // Depth/stencil formats take the CPU-zeroed Shared fallback.
  texture_cache_->SetSnapshotZeroer(
      [this](void* texture, uint32_t width, uint32_t height) {
        id<MTLTexture> dst = (__bridge id<MTLTexture>)texture;
        if (!dst || !width || !height) {
          return false;
        }
        switch (dst.pixelFormat) {
          case MTLPixelFormatDepth16Unorm:
          case MTLPixelFormatDepth32Float:
          case MTLPixelFormatDepth32Float_Stencil8:
          case MTLPixelFormatStencil8:
            return false;
          default:
            break;
        }
        constexpr NSUInteger kZeroBytes = NSUInteger(4) << 20;
        const NSUInteger row_bytes =
            NSUInteger(width) * AttachmentBytesPerPixel(dst.pixelFormat);
        if (row_bytes > kZeroBytes) {
          return false;
        }
        id<MTLCommandBuffer> cb =
            (__bridge id<MTLCommandBuffer>)PrepareTransferCommandBuffer(
                uint32_t(metal::MetalTransferSite::kSnapshotFit));
        if (!cb) {
          return false;
        }
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        blit.label = @"texcache:snapshot-zero";
        if (!snapshot_zero_buffer_) {
          id<MTLBuffer> zero =
              [dst.device newBufferWithLength:kZeroBytes
                                      options:MTLResourceStorageModePrivate];
          if (!zero) {
            [blit endEncoding];
            return false;
          }
          [blit fillBuffer:zero range:NSMakeRange(0, kZeroBytes) value:0];
          snapshot_zero_buffer_ = (__bridge_retained void*)zero;
        }
        id<MTLBuffer> zero = (__bridge id<MTLBuffer>)snapshot_zero_buffer_;
        const uint32_t strip = uint32_t(kZeroBytes / row_bytes);
        for (uint32_t y = 0; y < height; y += strip) {
          const uint32_t rows = std::min(strip, height - y);
          [blit copyFromBuffer:zero
                     sourceOffset:0
                sourceBytesPerRow:row_bytes
              sourceBytesPerImage:row_bytes * rows
                       sourceSize:MTLSizeMake(width, rows, 1)
                        toTexture:dst
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, y, 0)];
        }
        [blit endEncoding];
        return true;
      });
  texture_cache_->SetSubmissionProvider([this]() {
    return S7TagsOff() ? 0 : CurrentEncodingSubmission();
  });
  // C1T-R shared TextureCache subclass route (canonical for strict tiled
  // single-mip 2D k_8_8_8_8 kRamContent misses; the legacy cache serves
  // everything else and remains the universal fallback). All wiring uses
  // existing mechanisms only (seam audit M1-M5): the legacy cache is
  // the slot/residency/retirement authority, loads encode through
  // PrepareTransferCommandBuffer, lifetime keys off the same submission ids,
  // and faulted submissions are queried from the existing GPU-thread fault
  // recording.
  // Shared cross-backend resolve-copy pipelines (task 4.2). Built only when
  // the route is enabled: it is default OFF, and 9 pipeline creations are not
  // free at startup. A failure here is logged and non-fatal -- the dispatcher
  // checks `initialized()` and the existing resolve path continues.
  if ((SharedResolveShadersEnabled() || SharedResolveArraysEnabled()) &&
      !resolve_shader_pipelines_.Initialize(device_ptr)) {
    XELOGE(
        "MetalCommandProcessor: shared resolve-copy pipelines failed to "
        "build; XE_METAL_SHARED_RESOLVE will not engage");
  }
  shared_texture_cache_ = std::make_unique<MetalSharedTextureCache>(
      *register_file_, *shared_memory_, device_ptr, texture_cache_.get(),
      draw_resolution_scale_x_, draw_resolution_scale_y_);
  shared_texture_cache_->SetPrepareTransferCallback(
      [this](bool side) {
        if (side) {
          // No frame command buffer yet (or none could be made): the frame
          // path has no pass to end then, so it is the right fallback.
          void* cb = PrepareSideTransferCommandBuffer();
          if (cb) {
            return cb;
          }
        }
        return PrepareTransferCommandBuffer(
            uint32_t(metal::MetalTransferSite::kTextureUpload));
      });
  shared_texture_cache_->SetRenderPassOpenQuery(
      [this]() { return frame_open_ && frame_render_encoder_ != nullptr; });
  // NOT gated on S7TagsOff: these ids drive the subclass's BeginSubmission
  // advance, LRU gating, and M4 faulted-submission matching — equality
  // bookkeeping that needs real monotonic ids in both sync and async
  // modes. (Retirement tags still flow through the legacy adapter's
  // S7-governed RetireSubmission.)
  shared_texture_cache_->SetSubmissionProvider(
      [this]() { return CurrentEncodingSubmission(); });
  shared_texture_cache_->SetSubmissionFaultQuery([this](uint64_t submission) {
    return !faulted_submissions_.empty() &&
           faulted_submissions_.count(submission) != 0;
  });
  shared_texture_cache_->SetCompletedSubmissionProvider([this]() {
    return completed_submission_.load(std::memory_order_acquire);
  });
  if (!shared_texture_cache_->Initialize()) {
    XELOGE(
        "MetalCommandProcessor: shared texture cache init failed; route "
        "disabled, legacy cache serves everything");
    shared_texture_cache_.reset();
  }
  return true;
}

void MetalCommandProcessor::OnGameConfigLoaded() {
  UpdateLazyPublicationForTitle();
  if (!graphics_system_ || !graphics_system_->provider()) {
    return;
  }
  auto* provider =
      static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider());
  id<MTLDevice> device = (__bridge id<MTLDevice>)provider->device();
  if (!device) {
    return;
  }
  const char* kill_value = std::getenv("XE_METAL_DRAW_RESOLUTION_SCALE");
  const bool scaling_killed = kill_value && kill_value[0] == '0';
  const bool canonical_raster =
      MetalRenderTargetCache::CanonicalRasterConfigured();
  const bool scaled_rendering_enabled = !scaling_killed && canonical_raster;
  const metal::MetalDrawResolutionScale scale =
      metal::ResolveMetalDrawResolutionScale(cvars::draw_resolution_scale_x,
                                             cvars::draw_resolution_scale_y,
                                             scaled_rendering_enabled);
  if (scale.x == draw_resolution_scale_x_ &&
      scale.y == draw_resolution_scale_y_) {
    return;
  }
  XELOGI(
      "MetalCommandProcessor: applying per-title draw resolution scale {}x{} "
      "(was {}x{})",
      scale.x, scale.y, draw_resolution_scale_x_, draw_resolution_scale_y_);
  draw_resolution_scale_x_ = scale.x;
  draw_resolution_scale_y_ = scale.y;
  zpd_draw_resolution_scale_x_ = scale.x;
  zpd_draw_resolution_scale_y_ = scale.y;

  void* device_ptr = (__bridge void*)device;
  // Shared texture cache borrows texture_cache_; tear down before recreating
  // caches that bake draw_resolution_scale_x/y into their constructors.
  shared_texture_cache_.reset();
  render_target_cache_.reset();
  pipeline_cache_.reset();

  pipeline_cache_ = std::make_unique<MetalPipelineCache>(
      device_ptr, draw_resolution_scale_x_, draw_resolution_scale_y_);
  if (!pipeline_cache_->Initialize()) {
    XELOGE("MetalCommandProcessor: per-title pipeline cache reinit failed");
    pipeline_cache_.reset();
    return;
  }
  render_target_cache_ = std::make_unique<MetalRenderTargetCache>(
      *register_file_, *memory_, &trace_writer_, *this, device_ptr,
      draw_resolution_scale_x_, draw_resolution_scale_y_);
  if (!render_target_cache_->Initialize()) {
    XELOGE("MetalCommandProcessor: per-title render target cache reinit failed");
    render_target_cache_.reset();
    return;
  }
  if (texture_cache_) {
    render_target_cache_->SetDeferredReleaseGuard([this](void* texture) {
      return texture_cache_ &&
             texture_cache_->RetireResolvedTargetsNaming(texture);
    });
    render_target_cache_->SetSnapshotRetireCallback([this](void* texture) {
      if (!deferred_writebacks_.empty()) {
        MaterializeDeferredWritebacksForSnapshot(texture);
      }
    });
    if (texture_cache_->texture_heaps_enabled()) {
      render_target_cache_->SetSnapshotTextureAllocator([this](void* desc) {
        return texture_cache_ ? texture_cache_->NewHeapTexture(desc) : nullptr;
      });
    }
    texture_cache_->SetDrawResolutionScale(draw_resolution_scale_x_,
                                           draw_resolution_scale_y_);
  }
  if (shared_memory_ && texture_cache_) {
    shared_texture_cache_ = std::make_unique<MetalSharedTextureCache>(
        *register_file_, *shared_memory_, device_ptr, texture_cache_.get(),
        draw_resolution_scale_x_, draw_resolution_scale_y_);
    shared_texture_cache_->SetPrepareTransferCallback([this](bool side) {
      if (side) {
        void* cb = PrepareSideTransferCommandBuffer();
        if (cb) {
          return cb;
        }
      }
      return PrepareTransferCommandBuffer(
          uint32_t(metal::MetalTransferSite::kTextureUpload));
    });
    shared_texture_cache_->SetRenderPassOpenQuery([this]() {
      return frame_open_ && frame_render_encoder_ != nullptr;
    });
    shared_texture_cache_->SetSubmissionProvider(
        [this]() { return CurrentEncodingSubmission(); });
    shared_texture_cache_->SetSubmissionFaultQuery(
        [this](uint64_t submission) {
          return !faulted_submissions_.empty() &&
                 faulted_submissions_.count(submission) != 0;
        });
    shared_texture_cache_->SetCompletedSubmissionProvider([this]() {
      return completed_submission_.load(std::memory_order_acquire);
    });
    if (!shared_texture_cache_->Initialize()) {
      XELOGE(
          "MetalCommandProcessor: per-title shared texture cache reinit failed");
      shared_texture_cache_.reset();
    }
  }
}

void MetalCommandProcessor::ShutdownDrawResources() {
  // The shared-route subclass retires slots/textures through texture_cache_;
  // destroy it first.
  shared_texture_cache_.reset();
  {
    auto* provider = graphics_system_
                         ? static_cast<xe::ui::metal::MetalProvider*>(
                               graphics_system_->provider())
                         : nullptr;
    ShutdownResidencySet(provider ? provider->command_queue() : nullptr);
  }
  texture_cache_.reset();  // references view_bindless_heap_, free first.
  auto release = [](void*& p) {
    if (p) {
      id obj = (__bridge_transfer id)p;
      (void)obj;
      p = nullptr;
    }
  };
  release(view_bindless_heap_);
  release(sampler_bindless_heap_);
  release(system_view_tables_);
  release(null_buffer_);
  release(null_texture_);
  release(null_sampler_);
  release(snapshot_zero_buffer_);
  release(snapshot_fit_prefilter_pso_);
  for (auto& pair : depth_stencil_states_) {
    release(pair.second);
  }
  depth_stencil_states_.clear();
  for (void*& state : sampler_states_) {
    release(state);
  }
  sampler_states_.clear();
  sampler_slot_cache_.clear();
  for (auto& m : sampler_mru_) {
    m = SamplerMruEntry{};
  }
  sampler_mru_next_ = 0;
  next_sampler_slot_ = 1;
  upload_arena_.reset();
}

void MetalCommandProcessor::ReportZeroCopyLifecycle(const char* site) {
  if (!shared_memory_) {
    return;
  }
  // ONE snapshot for both reporters. It is taken under the physical
  // invalidation callback's lock, so reading it twice would double that
  // acquisition purely because a diagnostic was enabled -- and would also let
  // the two lines describe two different moments.
  metal::ZeroCopyOverlapSnapshot snapshot =
      shared_memory_->zero_copy_overlap_snapshot();
  ReportZeroCopyOverlap(site, snapshot);
  ReportZeroCopyRuntimeCost(site, snapshot);
}

void MetalCommandProcessor::ReportZeroCopyOverlap(
    const char* site, const metal::ZeroCopyOverlapSnapshot& snapshot) {
  if (metal::ZeroCopyOverlapSnapshotIsSilent(snapshot)) {
    // The required silence: exact-off and every fallback arm never installed
    // the observer and never advanced anything, so the run emits no zero-copy
    // observation at all.
    return;
  }
  if (!snapshot.active) {
    // Nothing installed, yet something was counted. That is a defect in the
    // observation model itself, and staying silent about it would hide exactly
    // the case the installed-versus-advanced split exists to catch.
    XELOGE(
        "MetalZeroCopyOverlap[{}]: INCONSISTENT -- no observer installed but "
        "{} stamps / {} CPU-write callbacks were recorded",
        site, snapshot.stamp_calls, snapshot.cpu_write_callbacks);
    return;
  }
  // Finalizations and successful swaps are reported SEPARATELY: they are equal
  // only when every frame published, and a run where they diverge is one where
  // presents were suppressed -- a fact worth reading off this line rather than
  // hiding behind a single "frames" number. Neither is evidence of an overlap;
  // both are the denominator for one.
  XELOGI(
      "MetalZeroCopyOverlap[{}]: finalizations={} swaps={} pages={}({}B) "
      "stamps={}/{}p "
      "zero_submission={}p writes={}cb/{}p clamped={}cb idle={}p "
      "completed_reader={}p in_flight_cpu_write_overlap={}p samples={}",
      site, swap_finalize_index_, swap_count_, snapshot.page_count,
      1u << snapshot.page_size_log2,
      snapshot.stamp_calls, snapshot.stamped_pages,
      snapshot.zero_submission_stamp_pages, snapshot.cpu_write_callbacks,
      snapshot.cpu_write_pages, snapshot.clamped_cpu_writes,
      snapshot.idle_pages, snapshot.completed_reader_pages,
      snapshot.in_flight_cpu_write_overlap, snapshot.sample_count);
  if (snapshot.zero_submission_stamp_pages) {
    // A zero-stamp enrolls nothing, so an overlap count taken while this is
    // nonzero cannot be read as "no overlap happened".
    XELOGW(
        "MetalZeroCopyOverlap[{}]: {} pages were enrolled with the idle "
        "sentinel -- the execution source is not reporting real submissions, "
        "so this run's overlap count is NOT evidence of safety",
        site, snapshot.zero_submission_stamp_pages);
  }
  // Bounded: at most kZeroCopyOverlapSampleSlots lines, deduplicated by page.
  for (uint32_t i = 0; i < snapshot.sample_count; ++i) {
    const metal::ZeroCopyOverlapSample& sample = snapshot.samples[i];
    XELOGW(
        "MetalZeroCopyOverlap[{}]: sample {} -- guest page {:08X} claimed by "
        "submission {} while completed was {}",
        site, i, uint64_t(sample.page_index) << snapshot.page_size_log2,
        sample.consumer_submission, sample.completed_submission);
  }
}

void MetalCommandProcessor::ReportZeroCopyRuntimeCost(
    const char* site, const metal::ZeroCopyOverlapSnapshot& snapshot) {
  metal::ZeroCopyCostSnapshot cost = zero_copy_cost_.Snapshot();
  if (metal::ZeroCopyCostSnapshotIsSilent(cost)) {
    // Unset, "0", or anything malformed: the meter never armed and nothing
    // advanced, so the run emits no cost line at all.
    return;
  }
  if (!cost.enabled) {
    // Something was counted by a meter that is not enabled. That is a defect in
    // the metering itself, and printing the numbers as if they were a measured
    // run would launder it.
    XELOGE(
        "MetalZeroCopyCost[{}]: INCONSISTENT -- reporting is disabled but "
        "counters advanced",
        site);
    return;
  }
  if (!shared_memory_) {
    // The backing verdict and the upload accounting are both properties of the
    // shared memory. Without it there is no honest line to print.
    XELOGW("MetalZeroCopyCost[{}]: no shared memory; no cost line", site);
    return;
  }
  // The startup verdict is DERIVED from the recorded observation, exactly as
  // the startup line derives it, rather than restated from is_zero_copy(). Both
  // are printed: a disagreement between the derivation and the installed
  // backing is the one thing this pair exists to expose.
  metal::ZeroCopyStartupReport startup =
      metal::DeriveZeroCopyStartupReport(shared_memory_->zero_copy_observation());
  // One bounded line. Every number is read from a source that recorded it at
  // its own production operation; nothing here is inferred from the backing.
  XELOGI(
      "MetalZeroCopyCost[{}]: startup={} alias={} finalizations={} swaps={} "
      "upload_copied={}B upload_alias_skipped={}B "
      "{}={}B {}={} "
      "{}={} {}={} {}={} {}={} {}={} {}={} "
      "{}={} {}={} "
      "{}={} {}={} {}={} "
      "observer_active={} zero_submission={}p write_callbacks={} "
      "write_pages={}p in_flight_overlap={}p",
      site, metal::ZeroCopyStartupReportName(startup),
      shared_memory_->is_zero_copy(), swap_finalize_index_, swap_count_,
      shared_memory_->upload_bytes_copied(),
      shared_memory_->upload_bytes_aliased(),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kMemexportConvergenceBytesCopied),
      cost.Get(metal::ZeroCopyCostCounter::kMemexportConvergenceBytesCopied),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kMemexportRetirements),
      cost.Get(metal::ZeroCopyCostCounter::kMemexportRetirements),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kMemexportDestinationPreparations),
      cost.Get(metal::ZeroCopyCostCounter::kMemexportDestinationPreparations),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kMemexportNoOlderFastPaths),
      cost.Get(metal::ZeroCopyCostCounter::kMemexportNoOlderFastPaths),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kMemexportOrderingBarriers),
      cost.Get(metal::ZeroCopyCostCounter::kMemexportOrderingBarriers),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kMemexportSelectedPredecessors),
      cost.Get(metal::ZeroCopyCostCounter::kMemexportSelectedPredecessors),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kMemexportOrderingRetained),
      cost.Get(metal::ZeroCopyCostCounter::kMemexportOrderingRetained),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kMemexportPreparationFailures),
      cost.Get(metal::ZeroCopyCostCounter::kMemexportPreparationFailures),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kSubmissionCommits),
      cost.Get(metal::ZeroCopyCostCounter::kSubmissionCommits),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kSyncCommitWaits),
      cost.Get(metal::ZeroCopyCostCounter::kSyncCommitWaits),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kWaitForSubmissionCalls),
      cost.Get(metal::ZeroCopyCostCounter::kWaitForSubmissionCalls),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kWaitForSubmissionBlocked),
      cost.Get(metal::ZeroCopyCostCounter::kWaitForSubmissionBlocked),
      metal::ZeroCopyCostCounterName(
          metal::ZeroCopyCostCounter::kWaitForSubmissionTimeouts),
      cost.Get(metal::ZeroCopyCostCounter::kWaitForSubmissionTimeouts),
      // The overlap half is REUSED from the snapshot the lifecycle emitter
      // already took, not re-read. `observer_active` is false on every control
      // arm by construction, which is what makes the zero counts beside it
      // readable as "nobody was watching" rather than "nothing happened".
      snapshot.active, snapshot.zero_submission_stamp_pages,
      snapshot.cpu_write_callbacks, snapshot.cpu_write_pages,
      snapshot.in_flight_cpu_write_overlap);
}

void MetalCommandProcessor::ShutdownContext() {
  ShutdownMemoryPressureMonitor();
  if (encode_stream_) {
    // Replays what is recorded and stops the encoder thread; later shutdown
    // paths that end an encoder then run direct.
    encode_stream_->Shutdown();
  }
  if (lazy_read_callback_handle_ && memory_) {
    memory_->UnregisterPhysicalMemoryReadCallback(lazy_read_callback_handle_);
    lazy_read_callback_handle_ = nullptr;
    auto st = lazy_publication_.stats();
    XELOGI(
        "MetalLazyPublication final: armed {} records / {} pages, faults {}, "
        "pages copied {} ({} bytes), stale reads {}, retired {}, published "
        "during the wait {}, superseded copies {}, in-flight waits {}",
        st.armed_records, st.armed_pages, st.faults, st.fault_pages_copied,
        st.fault_bytes_copied, st.stale_reads, st.retired_records,
        st.already_published, st.superseded_copies, st.in_flight_waits);
  }
  // Task 1.1: the run's final build totals, emitted BEFORE the caches are torn
  // down so a run killed during teardown still leaves a complete record. The
  // periodic samples are progress; this line is the measurement.
  XELOGI("{}", GetMetalShaderBuildCensus().Report("final"));
  if (ScaleCoverageCensusEnabled()) {
    // The headless trace-dump tool exits cleanly before any periodic tick.
    metal::ScaleCoverageCensus::Get().Dump(0);
  }
  if (ServingCensusEnabled()) {
    // The headless trace-dump tool DOES exit cleanly, so this is the only
    // emission a single-frame trace run ever reaches (the swap-tick dump needs
    // 128 swaps). The live app is SIGKILLed and relies on the periodic tick.
    using metal::ServingCensus;
    XELOGI(
        "MetalServingCensus final: gpu_served_declared_dependency={} "
        "(exact_cover={} bridge={}) | agreed_gpu_served={} agreed_ram={} "
        "not_resolve_backed={} unsafe_skips={}",
        ServingCensus::SpuriousDependencies(),
        ServingCensus::Get(ResolvedFetchService::kExactCoverSnapshot, false),
        ServingCensus::Get(ResolvedFetchService::kBridgeSnapshot, false),
        ServingCensus::Get(ResolvedFetchService::kBridgeSnapshot, true) +
            ServingCensus::Get(ResolvedFetchService::kExactCoverSnapshot, true),
        ServingCensus::Get(ResolvedFetchService::kRamContent, false),
        ServingCensus::Get(ResolvedFetchService::kNotResolveBacked, false),
        ServingCensus::UnsafeSkips());
    XELOGI(
        "MetalServingCensus final requests: total={} boundary_avoided={} "
        "boundary_retained={} corrected_stricter={}",
        ServingCensus::Requests::Total().load(std::memory_order_relaxed),
        ServingCensus::Requests::BoundaryAvoided().load(
            std::memory_order_relaxed),
        ServingCensus::Requests::BoundaryRetained().load(
            std::memory_order_relaxed),
        ServingCensus::Requests::CorrectedStricter().load(
            std::memory_order_relaxed));
        for (uint32_t k = 0; k < uint32_t(metal::ConsumerKind::kCount); ++k) {
          uint64_t ro = ServingCensus::Boundary(
                            k, ServingCensus::HeldBy::kResolveOnly)
                            .load(std::memory_order_relaxed);
          uint64_t mo = ServingCensus::Boundary(
                            k, ServingCensus::HeldBy::kMemexportOnly)
                            .load(std::memory_order_relaxed);
          uint64_t mx =
              ServingCensus::Boundary(k, ServingCensus::HeldBy::kMixed)
                  .load(std::memory_order_relaxed);
          if (!(ro || mo || mx)) {
            continue;
          }
          XELOGI(
              "MetalServingCensus boundary consumer={} resolve_only={} "
              "memexport_only={} mixed={} total={}",
              metal::ConsumerKindName(metal::ConsumerKind(k)), ro, mo, mx,
              ro + mo + mx);
        }
  }
  ClearDeferredWritebacks();
  if (frame_open_) {
    EndFrameEncoderAndWait(metal::SeamBoundaryReason::kShutdown);
  }
  PumpCompletedActions();
  // Drops any resolve still queued and releases the visibility buffer; the
  // reports they belonged to are abandoned by the shared reset path.
  ShutdownZPDQueryResources();
  ShutdownDrawResources();
  // Task 5.4: the run's FINAL zero-copy evidence -- overlap AND runtime cost --
  // while shared_memory_ still holds both (its own Shutdown releases the
  // observer, and the upload accounting goes with it). Mandatory rather than
  // swap-cadence-only: a trace replay can end without ever reaching a swap, and
  // a missing line there would be indistinguishable from "nothing overlapped"
  // and from "no work was done".
  ReportZeroCopyLifecycle("final");
  // Seam-timing final report. NOTE: measured 2026-08-08, plain trace-dump
  // replay does NOT surface lines from this teardown path (the zero-copy
  // [final] line is likewise absent there); headless tools therefore call
  // EmitLifecycleReports explicitly while logging is alive. This emission
  // still covers live-run teardown remainders.
  EmitSeamTimingReport("final");
  // Need-based-waits engagement, on the same teardown path and with the same
  // headless caveat: a trace-dump run gets its line from EmitLifecycleReports.
  EmitNeedBasedWaitReport("final");
  // PrimitiveProcessor: destroy before shared_memory_ (it holds a reference).
  primitive_processor_.reset();
  shared_memory_.reset();
  render_target_cache_.reset();
  pipeline_cache_.reset();
  CommandProcessor::ShutdownContext();
  // Drain the final frame's pool (pushed at the last IssueSwap; the teardown
  // above autoreleased into it). Runs on the same GPU thread as IssueSwap.
  if (frame_autorelease_pool_) {
    objc_autoreleasePoolPop(frame_autorelease_pool_);
    frame_autorelease_pool_ = nullptr;
  }
}

bool MetalCommandProcessor::PassCensusEnabled() {
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_PASS_CENSUS");
    return value && value[0] == '1' && value[1] == '\0';
  }();
  return s_enabled;
}

bool MetalCommandProcessor::PassAttachmentsByUseEnabled() {
  static const bool s_enabled = [] {
    const char* legacy = std::getenv("XE_METAL_PASS_ATTACHMENTS_LEGACY");
    if (legacy && legacy[0] == '1' && legacy[1] == '\0') {
      return false;
    }
    return metal::MetalSwitchEnabled(cvars::metal_pass_attachments_by_use,
                                     std::getenv("XE_METAL_PASS_ATTACHMENTS"));
  }();
  return s_enabled;
}

uint64_t MetalCommandProcessor::PassAttachmentKey(bool dummy_depth,
                                                  bool memexport) const {
  uint64_t key = render_target_cache_->current_attachment_key();
  if (dummy_depth) {
    // Scratch-depth passes are distinct from same-color passes without one:
    // their pipelines carry a depth pixel format the plain pass lacks.
    key ^= 0x9E3779B97F4A7C15ull;
  }
  if (memexport) {
    // Memexport draws run in their own attachment-less pass; never share an
    // encoder with attachment passes.
    key = 0x4D454D4558504F52ull;  // 'MEMEXPOR'
  }
  return key;
}

// XE_METAL_PASS_TIMING=1: GPU time of every draw render pass from
// stage-boundary timestamp samples, summed per attachment key and logged
// with the per-128-swap stats. Instruments cannot attribute most render-pass
// work on Apple GPUs (its GPU intervals carry encoder id 0 for ~3/4 of
// fragment time, Far Cry 3 2x 2026-10-31), so this names the passes itself.
// CP thread: Attach / EndPass / TakeCommitRange. Completion handlers: Resolve.
namespace {
// XE_METAL_FIRST_DRAW_LOAD_SKIP=0 rolls back (default on): a pass whose first
// draw provably writes every sample of an attachment (ComputeDrawOverwrite)
// over the attachment's WHOLE texture opens that attachment with DontCare
// instead of loading what the draw overwrites. A pending clear load keeps
// priority.
bool FirstDrawLoadSkipEnabled() {
  static const bool enabled = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_FIRST_DRAW_LOAD_SKIP"), true);
  return enabled;
}
void NoteFirstDrawLoadSkip(id<MTLTexture> texture) {
  static uint64_t s_skips = 0;
  static double s_mb = 0.0;
  ++s_skips;
  s_mb += double(texture.width) * double(texture.height) *
          double(std::max<NSUInteger>(texture.sampleCount, 1)) *
          double(AttachmentBytesPerPixel(texture.pixelFormat)) /
          (1024.0 * 1024.0);
  if ((s_skips & (s_skips - 1)) == 0 || (s_skips & 1023) == 0) {
    XELOGI("MetalFirstDrawLoadSkip: {} attachments opened without a load, "
           "{:.0f} MB not loaded",
           s_skips, s_mb);
  }
}
}  // namespace

bool MetalCommandProcessor::FirstDrawOverwritesAttachment(
    uint32_t slot, void* texture, bool depth_only) const {
  const bool slot_overwritten =
      slot == 0 && depth_only
          ? ((pass_first_draw_overwrite_slots_ & (1u | (1u << 5u))) != 0u)
          : (((pass_first_draw_overwrite_slots_ >> slot) & 1u) != 0u);
  if (!FirstDrawLoadSkipEnabled() || !texture || !slot_overwritten) {
    return false;
  }
  id<MTLTexture> t = (__bridge id<MTLTexture>)texture;
  const float* r = pass_first_draw_overwrite_rect_;
  const float guest_w =
      float(t.width) / float(std::max(draw_resolution_scale_x_, 1u));
  const float guest_h =
      float(t.height) / float(std::max(draw_resolution_scale_y_, 1u));
  if (r[0] <= 0.0f && r[1] <= 0.0f && r[2] >= guest_w && r[3] >= guest_h) {
    return true;
  }
  static const bool s_live_tile_check = metal::ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_FIRST_DRAW_LOAD_SKIP_LIVE"), true);
  return s_live_tile_check && render_target_cache_ &&
         render_target_cache_->DrawRectCoversLiveAttachment(slot, texture, r);
}

void* MetalCommandProcessor::BeginFrameEncoder() {
  // Attach whatever the RT cache accumulated for the current draw (Update()
  // ran in IssueDraw). The attachment key detects guest pass changes.
  // Passes that bind no guest target: memexport-only (VS) draws and
  // pixel-export draws with no render target (scratch depth only).
  const bool scratch_only_pass = memexport_pass_ || pixel_export_pass_;
  if (!scratch_only_pass &&
      !render_target_cache_->PrepareCurrentRasterViews()) {
    return nullptr;
  }
  uint64_t want_key = PassAttachmentKey(dummy_depth_pass_, memexport_pass_);
  if (pixel_export_pass_) {
    // Own encoder per scratch extent; never shared with attachment passes.
    want_key = 0x5049584558505254ull ^  // 'PIXEXPRT'
               (uint64_t(pixel_export_extent_[0]) << 32) ^
               uint64_t(pixel_export_extent_[1]);
  }
  // D2: the attachment subset this draw's pass must bind. Under the legacy
  // policy every present attachment is bound and the subset test is skipped.
  const bool by_use = PassAttachmentsByUseEnabled() && !scratch_only_pass;
  const uint32_t want_bound =
      by_use ? pending_pass_bound_ : metal::kMetalPassAttachmentAll;
  const bool attachments_covered =
      !by_use || (want_bound & ~encoder_bound_attachments_) == 0;
  bool reuse_encoder = frame_open_ && encoder_attachment_key_ == want_key &&
                       attachments_covered &&
                       (scratch_only_pass ||
                        !render_target_cache_->HasAnyPendingPassLoad());
  bool zpd_rebuild = false;
  if (reuse_encoder && ZPDSegmentPending()) {
    // A report can open, and a closed segment can become pending again, while
    // this encoder is already current -- a path that would otherwise never
    // reach the segment resume below, because a reused encoder returns early.
    // Mafia II's "dead" frame is exactly this shape: its whole report lifetime
    // falls inside one unchanged attachment key.
    if (!zpd_visibility_pool_.is_initialized()) {
      EnsureZPDQueryResources();
    }
    if (encoder_has_zpd_visibility_) {
      OpenQuerySegment(false);
    } else if (zpd_visibility_pool_.is_initialized()) {
      // The encoder predates the pool. Metal only accepts a visibility buffer
      // on the descriptor, so the encoder has to be rebuilt to carry one.
      // Bounded: every encoder created afterwards carries it, so this happens
      // once per pool lifetime rather than per draw.
      reuse_encoder = false;
      zpd_rebuild = true;
    }
    // Pool unavailable: keep the encoder rather than rebuilding it forever.
  }
  // A render-to-render pass end below skips its Drain; any return before the
  // next pass is recorded must still wait for it.
  struct UndrainedPassEndGuard {
    MetalCommandProcessor* cp;
    ~UndrainedPassEndGuard() { cp->DrainUndrainedPassEnd(); }
  } undrained_pass_end_guard{this};
  if (frame_open_) {
    if (reuse_encoder) {
      return frame_render_encoder_;
    }
    ending_for_next_pass_ = true;
    EndRenderEncoder(
        zpd_rebuild ? metal::MetalPassEndReason::kZpdRebuild
        : (encoder_attachment_key_ == want_key && !attachments_covered)
            ? metal::MetalPassEndReason::kAttachmentNeeded
            : metal::MetalPassEndReason::kAttachmentKey);
    ending_for_next_pass_ = false;
  }
  auto* provider =
      static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider());
  if (!provider || !provider->command_queue() || !render_target_cache_) {
    return nullptr;
  }
  uint32_t raster_sample_count =
      scratch_only_pass ? 1u
                        : render_target_cache_->current_raster_sample_count();
  void* color_resolves[xenos::kMaxColorRenderTargets] = {};
  void* color_targets[xenos::kMaxColorRenderTargets] = {};
  void* primary_color_target = nullptr;
  bool any_color_target = false;
  if (!scratch_only_pass) {
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      if (by_use && !(want_bound & metal::MetalPassColorAttachmentBit(i))) {
        // D2: no draw of this pass can touch the target; leave it unbound so
        // its texture is neither loaded nor stored (contents preserved).
        continue;
      }
      color_resolves[i] =
          render_target_cache_->current_color_texture(i, nullptr);
      color_targets[i] =
          render_target_cache_->current_color_raster_texture(i, nullptr);
      if (color_targets[i]) {
        any_color_target = true;
        if (!primary_color_target) {
          primary_color_target = color_targets[i];
        }
      }
    }
  }
  void* depth_resolve =
      (kDepthEnabled && !scratch_only_pass)
          ? render_target_cache_->current_depth_texture()
          : nullptr;
  void* depth = (kDepthEnabled && !scratch_only_pass)
                    ? render_target_cache_->current_depth_raster_texture()
                    : nullptr;
  // D2: the depth plane and the stencil plane of the combined texture bind
  // independently; a stencil-less pass skips the stencil plane's traffic.
  const bool bind_depth_plane =
      !by_use || (want_bound & metal::kMetalPassAttachmentDepth) != 0;
  bool bind_stencil_plane =
      !by_use || (want_bound & metal::kMetalPassAttachmentStencil) != 0;
  // When a depth+stencil clear load is pending for this pass and depth is
  // bound without stencil, bind the stencil plane too so the pass opens on
  // MTLLoadActionClear instead of flushing the pending clear load to a full
  // depth+stencil materialize render pass (pipeline cache keys on
  // encoder_bound_attachments_ & kMetalPassAttachmentStencil automatically).
  // XE_METAL_DEPTH_CLEAR_BIND_STENCIL=0 rolls back.
  static const bool s_depth_clear_bind_stencil = ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_DEPTH_CLEAR_BIND_STENCIL"), true);
  if (s_depth_clear_bind_stencil && depth && bind_depth_plane &&
      !bind_stencil_plane && !scratch_only_pass &&
      render_target_cache_->HasPendingDepthPassLoad()) {
    bind_stencil_plane = true;
  }
  if (depth && !bind_depth_plane && !bind_stencil_plane) {
    depth = nullptr;
    depth_resolve = nullptr;
  }
  if (!any_color_target && !depth && !scratch_only_pass) {
    // Nothing to attach (the caller should have skipped such draws).
    return nullptr;
  }
  // The command buffer lives until the next commit boundary; the upload ring
  // reclaims per-submission from the completion pump (S8) — no reset here.
  id<MTLCommandBuffer> command_buffer;
  bool new_frame = frame_command_buffer_ == nullptr;
  if (new_frame) {
    if (S7ArenaResetOff() && upload_arena_) {
      upload_arena_->Reset();
      ResetConstantAllocCache();
    }
    id<MTLCommandQueue> queue =
        (__bridge id<MTLCommandQueue>)provider->command_queue();
    command_buffer = MakeAttributedCommandBuffer(queue);
    frame_command_buffer_ = (__bridge_retained void*)command_buffer;
  } else {
    command_buffer = (__bridge id<MTLCommandBuffer>)frame_command_buffer_;
  }
  // Per-target clear policy: each logical target clears on its FIRST use in a
  // frame and loads afterwards. Same-target multi-pass accumulation (JC2's HUD
  // drawn over the composited front buffer after its resolve) keeps working,
  // while distinct targets no longer bleed into each other through a shared
  // texture (each has its own now).
  uint32_t pass_min_width = 0, pass_min_height = 0;
  if (!scratch_only_pass) {
    // A deferred clear load or in-pass materialize whose attachment this pass
    // does not bind (or whose extent exceeds the pass's minimum attachment
    // dimensions, or whose source aliases a bound attachment) must flush
    // out-of-pass before this render pass opens.
    uint32_t bound_color_mask = 0;
    const void* bound_textures[5] = {};
    auto note_bound_tex = [&](void* tex_opaque) {
      if (!tex_opaque) {
        return;
      }
      id<MTLTexture> t = (__bridge id<MTLTexture>)tex_opaque;
      pass_min_width = pass_min_width
                           ? std::min<uint32_t>(pass_min_width, uint32_t(t.width))
                           : uint32_t(t.width);
      pass_min_height =
          pass_min_height
              ? std::min<uint32_t>(pass_min_height, uint32_t(t.height))
              : uint32_t(t.height);
    };
    if (depth && (bind_depth_plane || bind_stencil_plane)) {
      bound_textures[0] = depth;
      note_bound_tex(depth);
    }
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      if (color_targets[i]) {
        bound_color_mask |= 1u << i;
        bound_textures[1u + i] = color_targets[i];
        note_bound_tex(color_targets[i]);
      }
    }
    const bool depth_both_planes =
        depth != nullptr && bind_depth_plane && bind_stencil_plane;
    const bool need_flush_clear =
        render_target_cache_->HasPendingClearLoadsOutside(bound_color_mask,
                                                          depth_both_planes);
    const bool need_flush_inpass =
        render_target_cache_->HasPendingInPassMaterializesToFlush(
            bound_color_mask, depth_both_planes, pass_min_width,
            pass_min_height, bound_textures);
    if (pass_end_undrained_ && (need_flush_clear || need_flush_inpass)) {
      DrainUndrainedPassEnd();
    }
    if (!render_target_cache_->FlushPendingClearLoads(
            (__bridge const void*)command_buffer, bound_color_mask,
            depth_both_planes)) {
      return nullptr;
    }
    if (need_flush_inpass &&
        !render_target_cache_->FlushPendingInPassMaterializesOutside(
            (__bridge const void*)command_buffer, bound_color_mask,
            depth_both_planes, pass_min_width, pass_min_height,
            bound_textures)) {
      return nullptr;
    }
  }
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  if (memexport_pass_) {
    // Memexport-only draws: exports go to the shared-memory UAV; the raster
    // output is irrelevant but Metal requires a non-void VS return only when
    // rasterizing, and MSC shaders always return stage-out — so rasterize
    // into a small throwaway scratch depth (DontCare load/store), reusing
    // the dummy-depth texture pool.
    uint64_t dk = (64ull << 20) | 64ull;
    id<MTLTexture> scratch = nil;
    auto dit = dummy_depth_textures_.find(dk);
    if (dit != dummy_depth_textures_.end()) {
      scratch = (__bridge id<MTLTexture>)dit->second;
    } else {
      MTLTextureDescriptor* dd = [MTLTextureDescriptor
          texture2DDescriptorWithPixelFormat:(MTLPixelFormat)
                                                 MetalRenderTargetCache::
                                                     kDepthFormat
                                       width:64
                                      height:64
                                   mipmapped:NO];
      dd.usage = MTLTextureUsageRenderTarget;
      dd.storageMode = MTLStorageModePrivate;
      id<MTLDevice> dev = (__bridge id<MTLDevice>)
          static_cast<xe::ui::metal::MetalProvider*>(
              graphics_system_->provider())->device();
      scratch = [dev newTextureWithDescriptor:dd];
      scratch.label = @"cp:memexport-scratch-depth";
      dummy_depth_textures_.emplace(dk, (__bridge_retained void*)scratch);
    }
    if (!scratch) {
      return nullptr;
    }
    pass.depthAttachment.texture = scratch;
    pass.depthAttachment.loadAction = MTLLoadActionDontCare;
    pass.depthAttachment.storeAction = MTLStoreActionDontCare;
    pass.stencilAttachment.texture = scratch;
    pass.stencilAttachment.loadAction = MTLLoadActionDontCare;
    pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
  } else if (pixel_export_pass_) {
    // Pixel-export draw with no guest render target: the pixel shader must
    // run over the guest scissor, so rasterize into a scratch depth of that
    // extent (default depth state: test Always, write off). Memoryless on
    // Apple GPUs (DontCare load/store, never backed), private elsewhere.
    const uint32_t scratch_w = pixel_export_extent_[0];
    const uint32_t scratch_h = pixel_export_extent_[1];
    uint64_t dk = (1ull << 62) | (uint64_t(scratch_w) << 24) | scratch_h;
    id<MTLTexture> scratch = nil;
    auto dit = dummy_depth_textures_.find(dk);
    if (dit != dummy_depth_textures_.end()) {
      scratch = (__bridge id<MTLTexture>)dit->second;
    } else {
      id<MTLDevice> dev = (__bridge id<MTLDevice>)
          static_cast<xe::ui::metal::MetalProvider*>(
              graphics_system_->provider())->device();
      MTLTextureDescriptor* dd = [MTLTextureDescriptor
          texture2DDescriptorWithPixelFormat:(MTLPixelFormat)
                                                 MetalRenderTargetCache::
                                                     kDepthFormat
                                       width:scratch_w
                                      height:scratch_h
                                   mipmapped:NO];
      dd.usage = MTLTextureUsageRenderTarget;
      dd.storageMode = [dev supportsFamily:MTLGPUFamilyApple1]
                           ? MTLStorageModeMemoryless
                           : MTLStorageModePrivate;
      scratch = [dev newTextureWithDescriptor:dd];
      scratch.label = @"cp:pixel-export-scratch-depth";
      if (scratch) {
        dummy_depth_textures_.emplace(dk, (__bridge_retained void*)scratch);
      }
    }
    if (!scratch) {
      return nullptr;
    }
    pass.depthAttachment.texture = scratch;
    pass.depthAttachment.loadAction = MTLLoadActionDontCare;
    pass.depthAttachment.storeAction = MTLStoreActionDontCare;
    pass.stencilAttachment.texture = scratch;
    pass.stencilAttachment.loadAction = MTLLoadActionDontCare;
    pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
  }
  // MSAA draw passes used to end with StoreAndMultisampleResolve into each
  // target's 1-sample copy. In canonical mode nothing reads those copies:
  // packs, materializes and resolves use the MSAA attachment and the
  // canonical EDRAM. The one reader is the pre-resolve presentable fallback,
  // which resolves its target on demand (ResolvePresentableMsaaCopy).
  // USF4 fights 45.4 -> 49.4 fps (reduce-edram-pass-traffic).
  const bool ms_resolve_store =
      raster_sample_count > 1u && MsaaResolveOnStoreEnabled();
  for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
    if (!color_targets[i]) {
      continue;
    }
    // Always LOAD: textures are cleared at creation; content comes from
    // ownership transfers / persistence, clears from guest resolve clears.
    pass.colorAttachments[i].texture =
        (__bridge id<MTLTexture>)color_targets[i];
    pass.colorAttachments[i].loadAction = MTLLoadActionLoad;
    double clear_color[4];
    bool color_is_overwrite = false;
    bool color_preserve_outside = false;
    if (render_target_cache_->TakePendingClearLoad(
            i, clear_color, &color_is_overwrite, &color_preserve_outside)) {
      if (color_is_overwrite) {
        pass.colorAttachments[i].loadAction =
            color_preserve_outside ? MTLLoadActionLoad : MTLLoadActionDontCare;
      } else {
        // Untouched whole-tile resolve clear in canonical EDRAM: open on the
        // value the materialize would have written instead of copying it.
        pass.colorAttachments[i].loadAction = MTLLoadActionClear;
        pass.colorAttachments[i].clearColor = MTLClearColorMake(
            clear_color[0], clear_color[1], clear_color[2], clear_color[3]);
      }
    } else if (render_target_cache_->PendingInPassMaterializeAllowsDontCare(
                   1u + i, pass_min_width, pass_min_height)) {
      pass.colorAttachments[i].loadAction = MTLLoadActionDontCare;
    } else if (FirstDrawOverwritesAttachment(1 + i, color_targets[i])) {
      pass.colorAttachments[i].loadAction = MTLLoadActionDontCare;
      NoteFirstDrawLoadSkip((__bridge id<MTLTexture>)color_targets[i]);
    }
    if (ms_resolve_store) {
      pass.colorAttachments[i].resolveTexture =
          (__bridge id<MTLTexture>)color_resolves[i];
      pass.colorAttachments[i].storeAction =
          MTLStoreActionStoreAndMultisampleResolve;
    } else {
      pass.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
  }
  // Depth attachment: cleared to the GUEST's depth-clear value (RB_DEPTH_CLEAR,
  // 24-bit depth in the high bits), not a fixed 1.0. Reverse-z titles (JC2
  // menus) clear to 0 and test "greater"; a hardcoded 1.0 made every fragment
  // fail z>=1.0 -> black. Reading the guest value serves both directions.
  double depth_clear_value = 0.0;
  uint32_t stencil_clear_value = 0;
  bool depth_is_overwrite = false;
  bool depth_clear_stencil_zero = false;
  bool depth_preserve_outside = false;
  const bool depth_clear_load =
      depth && bind_depth_plane && bind_stencil_plane &&
      render_target_cache_->TakePendingDepthClearLoad(
          &depth_clear_value, &stencil_clear_value, &depth_is_overwrite,
          &depth_clear_stencil_zero, &depth_preserve_outside);
  const bool depth_inpass_dontcare =
      depth && bind_depth_plane && bind_stencil_plane && !depth_clear_load &&
      render_target_cache_->PendingInPassMaterializeAllowsDontCare(
          0, pass_min_width, pass_min_height);
  const bool depth_first_draw_overwrite =
      depth && bind_depth_plane && !depth_clear_load &&
      !depth_inpass_dontcare &&
      FirstDrawOverwritesAttachment(0, depth, !bind_stencil_plane);
  if (depth && bind_depth_plane) {
    pass.depthAttachment.texture = (__bridge id<MTLTexture>)depth;
    pass.depthAttachment.loadAction = MTLLoadActionLoad;
    if (depth_clear_load) {
      if (depth_is_overwrite) {
        pass.depthAttachment.loadAction =
            depth_preserve_outside ? MTLLoadActionLoad : MTLLoadActionDontCare;
      } else {
        pass.depthAttachment.loadAction = MTLLoadActionClear;
        pass.depthAttachment.clearDepth = depth_clear_value;
      }
    } else if (depth_inpass_dontcare) {
      pass.depthAttachment.loadAction = MTLLoadActionDontCare;
    } else if (depth_first_draw_overwrite) {
      pass.depthAttachment.loadAction = MTLLoadActionDontCare;
      NoteFirstDrawLoadSkip((__bridge id<MTLTexture>)depth);
    }
    if (ms_resolve_store) {
      pass.depthAttachment.resolveTexture =
          (__bridge id<MTLTexture>)depth_resolve;
      pass.depthAttachment.depthResolveFilter =
          MTLMultisampleDepthResolveFilterSample0;
      pass.depthAttachment.storeAction =
          MTLStoreActionStoreAndMultisampleResolve;
    } else {
      pass.depthAttachment.storeAction = MTLStoreActionStore;
    }
  }
  if (depth && bind_stencil_plane) {
    pass.stencilAttachment.texture = (__bridge id<MTLTexture>)depth;
    pass.stencilAttachment.loadAction = MTLLoadActionLoad;
    if (depth_clear_load) {
      if (depth_is_overwrite && !depth_clear_stencil_zero) {
        pass.stencilAttachment.loadAction =
            depth_preserve_outside ? MTLLoadActionLoad : MTLLoadActionDontCare;
      } else {
        pass.stencilAttachment.loadAction = MTLLoadActionClear;
        pass.stencilAttachment.clearStencil =
            depth_clear_stencil_zero ? 0u : stencil_clear_value;
      }
    } else if (depth_inpass_dontcare || depth_first_draw_overwrite) {
      pass.stencilAttachment.loadAction = MTLLoadActionDontCare;
    }
    if (ms_resolve_store) {
      pass.stencilAttachment.resolveTexture =
          (__bridge id<MTLTexture>)depth_resolve;
      pass.stencilAttachment.stencilResolveFilter =
          MTLMultisampleStencilResolveFilterSample0;
      pass.stencilAttachment.storeAction =
          MTLStoreActionStoreAndMultisampleResolve;
    } else {
      pass.stencilAttachment.storeAction = MTLStoreActionStore;
    }
  }
  if (!depth && primary_color_target && dummy_depth_pass_) {
    // The draw's PS exports depth with no depth target bound — attach a
    // throwaway scratch depth so the pipeline is valid (see dummy_depth in
    // IssueDraw). Never loaded, never stored; content is irrelevant.
    id<MTLTexture> rt_tex =
        (__bridge id<MTLTexture>)primary_color_target;
    uint64_t dk = (1ull << 63) | (uint64_t(rt_tex.width) << 32) |
                  (uint64_t(rt_tex.height) << 8) | raster_sample_count;
    id<MTLTexture> dummy_tex = nil;
    auto dit = dummy_depth_textures_.find(dk);
    if (dit != dummy_depth_textures_.end()) {
      dummy_tex = (__bridge id<MTLTexture>)dit->second;
    } else {
      MTLTextureDescriptor* dd = [[MTLTextureDescriptor alloc] init];
      dd.textureType = raster_sample_count > 1u
                           ? MTLTextureType2DMultisample
                           : MTLTextureType2D;
      dd.pixelFormat =
          (MTLPixelFormat)MetalRenderTargetCache::kDepthFormat;
      dd.width = rt_tex.width;
      dd.height = rt_tex.height;
      dd.sampleCount = raster_sample_count;
      dd.usage = MTLTextureUsageRenderTarget;
      dd.storageMode = MTLStorageModePrivate;
      dummy_tex = [rt_tex.device newTextureWithDescriptor:dd];
      dummy_tex.label = @"cp:dummy-depth";
      dummy_depth_textures_.emplace(dk, (__bridge_retained void*)dummy_tex);
    }
    if (dummy_tex) {
      pass.depthAttachment.texture = dummy_tex;
      pass.depthAttachment.loadAction = MTLLoadActionDontCare;
      pass.depthAttachment.storeAction = MTLStoreActionDontCare;
      pass.stencilAttachment.texture = dummy_tex;
      pass.stencilAttachment.loadAction = MTLLoadActionDontCare;
      pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
    }
  }
  // ZPD occlusion queries: Metal takes the visibility buffer on the DESCRIPTOR
  // and offers no way to attach one to a live encoder, so it must be decided
  // here. The pool is created lazily on the first encoder built while a guest
  // report is open -- a title that never issues a query allocates nothing and
  // every encoder below is byte-for-byte what it was before this change.
  if (ZPDSegmentPending() && !zpd_visibility_pool_.is_initialized()) {
    EnsureZPDQueryResources();
  }
  id<MTLBuffer> zpd_visibility_buffer =
      (__bridge id<MTLBuffer>)zpd_visibility_pool_.visibility_buffer();
  if (zpd_visibility_buffer) {
    pass.visibilityResultBuffer = zpd_visibility_buffer;
  }
  if (!scratch_only_pass) {
    uint32_t vrs_color_mask = 0;
    uint32_t vrs_active_overwrite_mask = 0;
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      if (color_targets[i]) {
        vrs_color_mask |= 1u << i;
        if ((pass_first_draw_overwrite_slots_ >> (1u + i)) & 1u) {
          id<MTLTexture> t = (__bridge id<MTLTexture>)color_targets[i];
          const float* r = pass_first_draw_overwrite_rect_;
          const float gw =
              float(t.width) / float(std::max(draw_resolution_scale_x_, 1u));
          const float gh =
              float(t.height) / float(std::max(draw_resolution_scale_y_, 1u));
          const float active_h = std::min(gh, gw * (9.0f / 16.0f));
          if (r[0] <= 0.0f && r[1] <= 0.0f && r[2] >= gw && r[3] >= active_h) {
            vrs_active_overwrite_mask |= 1u << i;
          }
        }
      }
    }
    const bool vrs_has_depth = depth && (bind_depth_plane || bind_stencil_plane);
    auto drain_for_vrs = [](void* ctx) {
      auto* self = static_cast<MetalCommandProcessor*>(ctx);
      if (self->pass_end_undrained_) {
        self->DrainUndrainedPassEnd();
      }
    };
    render_target_cache_->PrepareRenderPassVrs(
        (__bridge const void*)command_buffer, (__bridge void*)pass,
        vrs_color_mask, vrs_has_depth, pass_min_width, pass_min_height,
        raster_sample_count, scratch_only_pass, false, drain_for_vrs, this,
        vrs_active_overwrite_mask);
  }
  const bool deferred_pass = DeferredPassLifecycle();
  MTLRenderPassDescriptor* final_pass =
      metal::MetalApplyXenosSamplePositions(pass);
  // Deferred: the encoder thread creates (and later ends) the encoder; the
  // command processor records into the stream only.
  id<MTLRenderCommandEncoder> encoder =
      deferred_pass
          ? nil
          : [command_buffer renderCommandEncoderWithDescriptor:final_pass];
  NSString* encoder_label = nil;
  // Fault attribution: names this encoder in per-encoder execution status.
  // Formatting an NSString per pass was ~2% of RDR's command-processor
  // thread (CFString formatting, ~100 passes a frame); the label is only
  // read by fault reports and the xctrace breakdown, so it is built when
  // XE_METAL_ENCODER_LABELS=1 (attrib.sh sets it) or a GPU capture is on.
  static const bool s_encoder_labels = [] {
    const char* v = std::getenv("XE_METAL_ENCODER_LABELS");
    return (v && v[0] == '1' && !v[1]) ||
           std::getenv("MTL_CAPTURE_ENABLED") != nullptr;
  }();
  if (s_encoder_labels) {
    encoder_label = [NSString
        stringWithFormat:@"draws@%u rt=%016llX msaa=%u", draw_count_,
                         (unsigned long long)want_key,
                         memexport_pass_
                             ? 1u
                             : render_target_cache_->current_msaa_samples()];
    encoder.label = encoder_label;
  }
  if (deferred_pass) {
    encode_stream_->BeginRenderPass(command_buffer, final_pass, encoder_label);
    // The previous pass's end and this begin are ordered in the stream.
    pass_end_undrained_ = false;
  }
  // The label's rt= value is a one-way rolling hash of the accumulated
  // attachment set (current_attachment_key), so a recurring hash in fault
  // reports cannot be read back into a concrete render target. Log the
  // composition ONCE PER DISTINCT KEY -- bounded by the number of attachment
  // configurations a title uses (tens), not by draws -- so any rt= hash naming
  // a faulted encoder can be resolved after the fact.
  {
    static std::unordered_set<uint64_t> s_logged_attachment_keys;
    if (s_logged_attachment_keys.insert(want_key).second) {
      XELOGI("MetalRTKeyMap: rt={:016X} draws@{} {}", want_key, draw_count_,
             render_target_cache_->DescribeCurrentAttachments());
    }
  }
  if (deferred_pass) {
    encode_stream_->SetCullMode(MTLCullModeNone);
  } else {
    [encoder setCullMode:MTLCullModeNone];
  }
  // Residency sweep: make EVERY texture any live bindless slot can reach
  // resident on this encoder in one batched call. The per-draw useResource
  // loop covers only that draw's own fetches; a shader indexing any OTHER
  // live slot (stale descriptor index, prior-generation snapshot slot) reads
  // a non-resident texture -> GPU page fault (the attributed 'draws@N'
  // faults). Textures created after this sweep are covered by the per-draw
  // loop as before.
  if (residency_set_) {
    if (!metal::GetMetalEnvFlags().residency_heap_coalesce) {
      FlushResidencySet();
    }
  } else if (!deferred_pass && texture_cache_ &&
             ResidentSweepEnabled(encoder.device)) {
    resident_sweep_scratch_.clear();
    texture_cache_->AppendAllTextures(resident_sweep_scratch_);
    if (shared_texture_cache_) {
      shared_texture_cache_->AppendAllTextures(resident_sweep_scratch_);
    }
    if (!resident_sweep_scratch_.empty()) {
      MTLRenderStages sweep_stages =
          MTLRenderStageVertex | MTLRenderStageFragment;
      if (mesh_shader_supported_) {
        sweep_stages |= MTLRenderStageObject | MTLRenderStageMesh;
      }
      // void* -> id<MTLTexture> in place (toll-free bridge array).
      [encoder useResources:reinterpret_cast<id<MTLResource> const*>(
                                resident_sweep_scratch_.data())
                      count:resident_sweep_scratch_.size()
                      usage:MTLResourceUsageRead
                     stages:sweep_stages];
    }
  }
  if (deferred_pass) {
    // A non-null token: callers only test the returned encoder for null.
    static char s_deferred_encoder_token;
    frame_render_encoder_ = &s_deferred_encoder_token;
  } else {
    frame_render_encoder_ = (__bridge_retained void*)encoder;
    encode_stream_->SetEncoder(encoder);
  }
  if (!scratch_only_pass && pass_min_width && pass_min_height) {
    uint64_t pass_color_fmts[xenos::kMaxColorRenderTargets] = {};
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      if (pass.colorAttachments[i].texture) {
        pass_color_fmts[i] =
            uint64_t(pass.colorAttachments[i].texture.pixelFormat);
      }
    }
    const bool pass_has_depth = pass.depthAttachment.texture != nil;
    const bool pass_has_stencil = pass.stencilAttachment.texture != nil;
    render_target_cache_->EncodePendingInPassMaterializes(
        *encode_stream_, raster_sample_count, pass_color_fmts, pass_has_depth,
        pass_has_stencil, pass_min_width, pass_min_height);
  }
  frame_encoder_deferred_ = deferred_pass;
  frame_open_ = true;
  encoder_attachment_key_ = want_key;
  {
    // The Load + Store set this pass binds (scratch DontCare attachments of
    // memexport and dummy-depth passes move no tile traffic and are excluded).
    uint32_t bound = 0;
    uint64_t attachment_bytes[metal::kMetalPassAttachmentCount] = {};
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      if (!color_targets[i]) {
        continue;
      }
      bound |= metal::MetalPassColorAttachmentBit(i);
      id<MTLTexture> t = (__bridge id<MTLTexture>)color_targets[i];
      attachment_bytes[metal::kMetalPassAttachmentColorShift + i] =
          uint64_t(t.width) * t.height * t.sampleCount *
          AttachmentBytesPerPixel(t.pixelFormat);
    }
    if (depth) {
      id<MTLTexture> t = (__bridge id<MTLTexture>)depth;
      uint64_t pixels = uint64_t(t.width) * t.height * t.sampleCount;
      if (bind_depth_plane) {
        bound |= metal::kMetalPassAttachmentDepth;
        attachment_bytes[0] = pixels * AttachmentBytesPerPixel(t.pixelFormat);
      }
      if (bind_stencil_plane) {
        bound |= metal::kMetalPassAttachmentStencil;
        attachment_bytes[1] = pixels;  // the stencil plane
      }
    }
    encoder_bound_attachments_ = bound;
    encoder_pass_signature_ = pending_pass_signature_;
    encoder_depth_stencil_state_ = nullptr;
    encoder_stencil_ref_front_ = encoder_stencil_ref_back_ = ~0u;
    ResetEncoderDedupe();
    if (PassCensusEnabled()) {
      pass_census_.BeginPass(want_key, bound, attachment_bytes);
    }
  }
  encoder_has_zpd_visibility_ = zpd_visibility_buffer != nil;
  {
    if (metal::GetMetalEnvFlags().zpd_trace &&
        zpd_active_segment_.logical_active) {
      XELOGI("MetalZPDTrace new-encoder draw={} has_vis={} pending_begin={} "
             "segment_active={} query_open={}",
             trace_draw_index_, encoder_has_zpd_visibility_,
             zpd_active_segment_.segment_pending_begin,
             zpd_active_segment_.segment_active, zpd_query_open_);
    }
  }
  // A new encoder is the next valid opportunity for a report whose segment is
  // waiting to open -- either because the guest issued BEGIN with no eligible
  // encoder, or because the previous segment was closed at the last encoder
  // boundary. This is the Metal analogue of Vulkan reopening at render-pass
  // begin. can_close_submission is false: nothing here may commit the command
  // buffer this encoder was just created on.
  if (encoder_has_zpd_visibility_ && ZPDSegmentPending()) {
    OpenQuerySegment(false);
  }
  return frame_render_encoder_;
}

// XE_METAL_S7_OFF=1: live-bisect kill switch — restores pre-S7 lifetime
// semantics (retires/writebacks tagged 0 = reclaimable at the next
// completion, upload ring hard-reset at every new command buffer like the
// old bump arena). Only sound combined with XE_METAL_SYNC_WAIT=1.
// Split variants for narrowing: XE_METAL_S7_OFF_ARENA (ring reset only),
// XE_METAL_S7_OFF_TAGS (zero retire tags only).
bool MetalCommandProcessor::AsyncSubmissionEnabled() {
  // PROMOTED 2026-08-09 (promote-metal-async-submission, GO at gate binary
  // feadfe8f…): unset = ON. The historical ~1/500-swap fault did not occur in
  // 48,640 engaged async swaps (95% UB 1/16,236 swaps — a BOUND, monitored,
  // not "fixed"; see docs/dev/archive/decisions/metal_async_submission_promotion_gate.md). Exact
  // "0" restores full pre-promotion sync semantics bit-identically; malformed
  // warns once and fails closed to that same pre-promotion default — a
  // promotion never widens what counts as enabled beyond unset/exact-1.
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_ASYNC");
    if (!value || !value[0]) {
      return true;  // promoted default
    }
    if (value[0] == '1' && !value[1]) {
      return true;
    }
    if (!(value[0] == '0' && !value[1])) {
      XELOGW(
          "XE_METAL_ASYNC='{}' is malformed; failing closed to the "
          "pre-promotion synchronous default (use 0 or 1)",
          value);
    }
    return false;
  }();
  return s_enabled;
}

bool MetalCommandProcessor::S7LifetimeOff() {
  // Pre-promotion note (historical): the S7/S8 fast path faulted ~1/500
  // swaps in gameplay and hid under shader validation. The promotion gate
  // measured zero episodes over 48,640 engaged swaps; fault-free exposure is
  // a MONITORED property (standing metal-async-submission spec), and any
  // async fault episode is triaged against these lifetime seams first.
  static const bool s_async = AsyncSubmissionEnabled();
  static const bool s_off =
      std::getenv("XE_METAL_S7_OFF") != nullptr || !s_async;
  return s_off;
}

bool MetalCommandProcessor::S7ArenaResetOff() {
  static const bool s_off = std::getenv("XE_METAL_S7_OFF_ARENA") != nullptr;
  return s_off || S7LifetimeOff();
}

bool MetalCommandProcessor::S7TagsOff() {
  static const bool s_off = std::getenv("XE_METAL_S7_OFF_TAGS") != nullptr;
  return s_off || S7LifetimeOff();
}

bool MetalCommandProcessor::SwapLifetimeEnabled() {
  // DEFAULT ON since the 2026-09-27 counted gate (stage 4 of
  // optimize-metal-gpu-resident-resolve-coherence); XE_METAL_SWAP_LIFETIME=0
  // is the exact-0 rollback to the swap-drained frame lifetime.
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_SWAP_LIFETIME");
    return !(value && value[0] == '0' && !value[1]);
  }();
  return s_enabled;
}

bool MetalCommandProcessor::LazyPublishEnabled() {
  // DEFAULT ON since the 2026-09-27 counted gate; XE_METAL_LAZY_PUBLISH=0 is
  // the exact-0 rollback to eager swap / fence-packet publication.
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_LAZY_PUBLISH");
    return !(value && value[0] == '0' && !value[1]);
  }();
  return s_enabled;
}

void MetalCommandProcessor::LazyReadCallbackThunk(
    void* context, uint32_t physical_address_start, uint32_t length,
    Memory::PhysicalAccess access) {
  reinterpret_cast<MetalCommandProcessor*>(context)->OnLazyRead(
      physical_address_start, length, access);
}

void MetalCommandProcessor::OnLazyRead(uint32_t physical_address_start,
                                       uint32_t length,
                                       Memory::PhysicalAccess access) {
  // A read fault's global-lock-held pass (kReadNoWait) publishes only records
  // whose submission has completed; the unlocked pass before it already waited
  // for the page. A record committed in between is re-armed below like one in
  // the open command buffer (fence writes follow a commit, which re-arms it).
  // XE_METAL_LAZY_LOCKED_WAIT=1 restores waiting under the lock (exact
  // rollback).
  static const bool s_locked_wait =
      std::getenv("XE_METAL_LAZY_LOCKED_WAIT") != nullptr;
  const bool may_wait = (access != Memory::PhysicalAccess::kReadNoWait &&
                         access != Memory::PhysicalAccess::kWriteNoWait) ||
                        s_locked_wait;
  // Only a write fault's unlocked first pass may ask the GPU thread for a
  // commit: every other write path holds the global lock, which the GPU
  // thread may need before it can commit.
  const bool write_unlocked =
      access == Memory::PhysicalAccess::kWriteUnlocked;
  if (access == Memory::PhysicalAccess::kReadNoWait) {
    access = Memory::PhysicalAccess::kRead;
  } else if (access == Memory::PhysicalAccess::kWriteUnlocked ||
             access == Memory::PhysicalAccess::kWriteNoWait) {
    access = Memory::PhysicalAccess::kWrite;
  }
  // Ordering census (XE_METAL_LAZY_ORDER_CENSUS): a CPU write or a release
  // over bytes a pending record still owns leaves that record's upload skip
  // span describing bytes that are no longer the newest.
  const bool s_cpu_census = metal::GetMetalEnvFlags().lazy_order_census;
  if (s_cpu_census && access != Memory::PhysicalAccess::kRead &&
      lazy_publication_.OldestOwnerBefore(physical_address_start, length,
                                          UINT64_MAX)) {
    static std::atomic<uint64_t> s_cpu_over_owned{0};
    uint64_t n = ++s_cpu_over_owned;
    if (n <= 50 || (n & 1023) == 0) {
      XELOGW("MetalLazyCpuCensus #{}: CPU {} over owned bytes {:08X}+{:X}", n,
             access == Memory::PhysicalAccess::kDiscard ? "discard" : "write",
             physical_address_start, length);
    }
  }
  if (access == Memory::PhysicalAccess::kDiscard) {
    GuestRamWatchNote("lazy_discard", physical_address_start, length);
    if (deferred_watch_count_.load(std::memory_order_acquire) != 0) {
      const uint64_t r0 = physical_address_start;
      const uint64_t r1 = r0 + length;
      std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
      for (auto& e : deferred_watch_ranges_) {
        if (!e.discarded && uint64_t(e.guest_addr) < r1 &&
            uint64_t(e.guest_addr) + e.extent_bytes > r0) {
          e.discarded = true;
        }
      }
    }
    lazy_publication_.DropRange(physical_address_start, length);
    return;
  }
  if (!shared_memory_ || !memory_) {
    return;
  }
  // On-demand materialization for deferred snapshot-to-RAM resolve writebacks
  // (XE_METAL_LAZY_WRITEBACK): if the CPU touches a watched deferred range,
  // ask the GPU worker thread to materialize + commit it before falling into
  // lazy_publication_.OnAccess below.
  if (deferred_watch_count_.load(std::memory_order_acquire) != 0) {
    bool hit_deferred = false;
    const uint64_t r0 = physical_address_start;
    const uint64_t r1 = r0 + length;
    {
      std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
      for (const auto& e : deferred_watch_ranges_) {
        if (!e.discarded && uint64_t(e.guest_addr) < r1 &&
            uint64_t(e.guest_addr) + e.extent_bytes > r0) {
          hit_deferred = true;
          break;
        }
      }
    }
    if (hit_deferred) {
      if (kernel::XThread::IsInThread(worker_thread_.get())) {
        if (MaterializeDeferredWritebacksForRange(physical_address_start,
                                                  length, /*from_cpu=*/true)) {
          EndFrameEncoder(metal::SeamBoundaryReason::kHazardFlush);
        }
      } else if (may_wait) {
        uint64_t req_seq = 0;
        {
          std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
          lazy_materialize_requests_.emplace_back(physical_address_start,
                                                  length);
          req_seq = ++lazy_materialize_next_seq_;
          lazy_materialize_pending_.store(true, std::memory_order_release);
        }
        // Wait until ServiceLazyCommitRequest() has BOTH materialized our
        // range AND committed the command buffer (EndFrameEncoder), so
        // submission_counter_ below already covers the newly armed owner and
        // OnAccess never observes a premature uncommitted/stale submission.
        for (uint32_t spin = 0; spin < 500; ++spin) {
          if (lazy_materialize_completed_seq_.load(std::memory_order_acquire) >=
              req_seq) {
            break;
          }
          xe::threading::Sleep(std::chrono::microseconds(100));
        }
      }
    }
  }
  id<MTLBuffer> buffer = (__bridge id<MTLBuffer>)shared_memory_->GetCpuBuffer();
  const uint8_t* contents =
      buffer ? static_cast<const uint8_t*>(buffer.contents) : nullptr;
  if (!contents) {
    return;
  }
  // Discrete mirror: bring the faulting pages' VRAM-only bytes into the CPU
  // mirror first (OnAccess copies owner coverage from it, page by page).
  if (discrete_mirror_ &&
      lazy_publication_.OwnsAny(physical_address_start, length)) {
    const uint32_t page_mask = metal::MetalLazyPublication::kPageSize - 1;
    const uint32_t page_start = physical_address_start & ~page_mask;
    const uint64_t page_end =
        (uint64_t(physical_address_start) + length + page_mask) &
        ~uint64_t(page_mask);
    shared_memory_->EnsureCpuCurrent(page_start,
                                     uint32_t(page_end - page_start));
  }
  // A record still inside the open command buffer cannot be waited for from
  // the faulting thread (committing is the GPU thread's job); the read then
  // observes prior contents and the watch is re-armed at the next commit.
  const uint64_t committed = submission_counter_;
  // Default ON (XE_METAL_LAZY_WRITE_COMMIT=0 is the rollback): guest WRITES
  // over a producer still in the open command buffer ask the GPU thread to
  // commit and wait for completion before the write lands; without it the
  // drain/fault copy of that record later overwrites the CPU's bytes.
  // 2026-10-25 RotTR: ~8k requests per 4-minute run at no fps cost (the colour
  // flash stayed, so it is not that title's answer). 2026-10-27 M1, eight
  // titles: Reach, Crysis 3 and Banjo hit it, no fps change, no timeouts once
  // the service also commits buffers with no render encoder open. The GPU
  // thread never waits on itself. On hardware the
  // export/resolve has executed by the time the guest reuses its memory
  // (Rise of the Tomb Raider's XenonFlush thread rewrites memexport
  // destinations ~1.3x per frame right after issuing them); here the
  // producer may not even be committed. Ask the GPU thread to commit, wait
  // (bounded) for the commit, then wait for completion so the record
  // publishes before the write lands. Reads keep the old no-wait rule.
  static const bool s_write_commit = metal::ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_LAZY_WRITE_COMMIT"), true);
  const bool commit_first =
      s_write_commit && write_unlocked && may_wait &&
      !kernel::XThread::IsInThread(worker_thread_.get());
  {
    // Owners of the touched pages, named in the XE_GPU_RAM_WATCH line.
    std::string owners_text;
    if (GuestRamWatchOverlaps(physical_address_start, length)) {
      const uint32_t first_page =
          physical_address_start >> metal::MetalLazyPublication::kPageShift;
      const uint32_t last_page =
          (physical_address_start + length - 1) >>
          metal::MetalLazyPublication::kPageShift;
      for (uint32_t page = first_page; page <= last_page; ++page) {
        for (const auto& o : lazy_publication_.PageOwners(page)) {
          owners_text += fmt::format(
              "[{}seq={} sub={} {:08X}+{:X} pre={}]", o.linear ? "export " : "",
              o.authority_sequence, o.submission, o.guest_addr, o.range_bytes,
              o.pre_image ? 1 : 0);
        }
      }
    }
    GuestRamWatchNote(
        access == Memory::PhysicalAccess::kRead ? "lazy_read" : "lazy_write",
        physical_address_start, length);
    if (!owners_text.empty()) {
      XELOGW("GuestRamWatch owners {:08X}+{:X}: {}", physical_address_start,
             length, owners_text);
    }
  }
  uint32_t remaining = lazy_publication_.OnAccess(
      physical_address_start, length,
      [this, committed, may_wait, commit_first](uint64_t submission) {
        if (submission > committed) {
          if (!commit_first) {
            return false;
          }
          // Request the commit and give the GPU thread up to 50 ms.
          lazy_commit_request_.store(submission, std::memory_order_release);
          static std::atomic<uint64_t> s_requests{0}, s_timeouts{0};
          const uint64_t n = ++s_requests;
          bool committed_now = false;
          for (uint32_t spin = 0; spin < 500; ++spin) {
            if (submission_counter_ >= submission) {
              committed_now = true;
              break;
            }
            xe::threading::Sleep(std::chrono::microseconds(100));
          }
          if (!committed_now) {
            lazy_commit_request_.store(0, std::memory_order_release);
            const uint64_t t = ++s_timeouts;
            if (t <= 8 || (t & 1023) == 0) {
              XELOGW("MetalLazyWriteCommit: timeout #{} of {} requests "
                     "(submission {} still open)", t, n, submission);
            }
            return false;
          }
          if (n <= 4 || (n & 4095) == 0) {
            XELOGI("MetalLazyWriteCommit: request #{} committed submission {}",
                   n, submission);
          }
        }
        if (!may_wait) {
          return completed_submission_.load(std::memory_order_acquire) >=
                 submission;
        }
        return WaitForSubmission(submission, 4000, nullptr);
      },
      contents, [this](uint32_t address) {
        return memory_->TranslatePhysical<uint8_t*>(address);
      });
  if (xe_lineage_base() && xe_lineage_base() >= physical_address_start &&
      xe_lineage_base() < physical_address_start + length) {
    // Lineage probe: a CPU access to the watched base's page. The buffer word
    // is what the GPU route reads; RAM is not read here (the page faulted).
    char lineage_thread[64] = {};
    pthread_getname_np(pthread_self(), lineage_thread, sizeof(lineage_thread));
    uint32_t buf_word = 0;
    std::memcpy(&buf_word, contents + xe_lineage_base(), sizeof(buf_word));
    XELOGW(
        "MetalLineage FAULT base={:08X} swap#{} thread='{}' {} {:08X}+{:X} "
        "remaining={} committed={} completed={} buf={:08X}",
        xe_lineage_base(), swap_count_, lineage_thread,
        access == Memory::PhysicalAccess::kRead ? "read" : "write",
        physical_address_start, length, remaining, committed,
        completed_submission_.load(std::memory_order_acquire), buf_word);
  }
  if (remaining) {
    // XE_METAL_LAZY_STALE_LOG=1: name the reader and the owners of every
    // stale page (first 200, then every 1024th).
    static const bool s_stale_log =
        std::getenv("XE_METAL_LAZY_STALE_LOG") != nullptr;
    if (s_stale_log) {
      static std::atomic<uint64_t> s_stale_events{0};
      const uint64_t n = ++s_stale_events;
      if (n <= 200 || (n & 1023) == 0) {
        char thread_name[64] = {};
        pthread_getname_np(pthread_self(), thread_name, sizeof(thread_name));
        std::string owners_text;
        const uint32_t first_page =
            physical_address_start >> metal::MetalLazyPublication::kPageShift;
        const uint32_t last_page =
            (physical_address_start + length - 1) >>
            metal::MetalLazyPublication::kPageShift;
        for (uint32_t page = first_page; page <= last_page; ++page) {
          for (const auto& o : lazy_publication_.PageOwners(page)) {
            owners_text += fmt::format(
                " [{}seq={} sub={} {:08X}+{:X} {}x{} bpp={} off=({},{})]",
                o.linear ? "export " : "", o.authority_sequence, o.submission,
                o.guest_addr, o.range_bytes, o.width, o.height, o.bpp,
                o.dest_offset_x, o.dest_offset_y);
          }
        }
        XELOGW(
            "MetalLazyStale #{} swap#{}: thread '{}' {} {:08X}+{:X} "
            "committed={} completed={} owners:{}",
            n, swap_count_, thread_name,
            access == Memory::PhysicalAccess::kRead ? "read" : "write",
            physical_address_start, length, committed,
            completed_submission_.load(std::memory_order_acquire),
            owners_text.empty() ? std::string(" none") : owners_text);
      }
    }
    lazy_rearm_needed_.store(true, std::memory_order_release);
    stale_by_signal_[std::min<uint32_t>(
                         signal_since_commit_.load(std::memory_order_acquire),
                         5)]
        .fetch_add(remaining, std::memory_order_relaxed);
  }
}

void MetalCommandProcessor::ArmLazyPublication(PendingWriteback& wb) {
  if (!memory_ || !wb.gpu_current) {
    return;
  }
  metal::MetalLazyPublication::Owner owner;
  owner.authority_sequence = wb.authority_sequence;
  owner.submission = wb.submission;
  owner.guest_addr = wb.guest_addr;
  owner.width = wb.width;
  owner.height = wb.height;
  owner.bpp = wb.bpp;
  owner.dest_pitch_aligned = wb.dest_pitch_aligned;
  owner.dest_offset_x = wb.dest_offset_x;
  owner.dest_offset_y = wb.dest_offset_y;
  owner.dest_extent_bytes = wb.dest_extent_bytes;
  owner.range_bytes = wb.range_bytes();
  lazy_publication_.Arm(owner, nullptr, nullptr);
  memory_->EnablePhysicalMemoryAccessCallbacks(wb.guest_addr, wb.range_bytes(),
                                               false, true);
  wb.lazy_armed = 1u;
}

void MetalCommandProcessor::ArmLazyMemexport(
    PendingMemexport& me, bool capture_pre_image,
    const std::vector<SupersededMemexport>* superseded) {
  if (!memory_ || !me.submission) {
    return;
  }
  constexpr uint32_t kMaxPreImageBytes = 16u << 20;
  const uint64_t completed =
      completed_submission_.load(std::memory_order_acquire);
  if (MemexportMergeEnabled() && capture_pre_image && !me.pre_image &&
      staged_upload_images_dropped_through_ <= completed && shared_memory_ &&
      !shared_memory_->is_zero_copy() && me.size_bytes <= kMaxPreImageBytes) {
    bool mirror_ready = true;
    if (discrete_mirror_) {
      mirror_ready =
          shared_memory_->EnsureCpuCurrent(me.base_address, me.size_bytes);
    }
    id<MTLBuffer> buffer =
        mirror_ready ? (__bridge id<MTLBuffer>)shared_memory_->GetCpuBuffer()
                     : nil;
    const uint8_t* contents =
        buffer ? static_cast<const uint8_t*>(buffer.contents) : nullptr;
    if (contents) {
      auto pre = std::make_shared<std::vector<uint8_t>>(
          contents + me.base_address,
          contents + me.base_address + me.size_bytes);
      // Staged uploads not yet executed land in the buffer before the export
      // runs (later uploads skip the pages this record owns), so they belong
      // to the pre-image; otherwise their RAM bytes publish as GPU writes
      // over newer CPU data.
      const uint64_t me_end = uint64_t(me.base_address) + me.size_bytes;
      for (const StagedUploadImage& staged : staged_upload_images_) {
        if (staged.submission <= completed) {
          continue;
        }
        const uint64_t s_end = uint64_t(staged.offset) + staged.bytes->size();
        const uint64_t o0 = std::max<uint64_t>(staged.offset, me.base_address);
        const uint64_t o1 = std::min<uint64_t>(s_end, me_end);
        if (o0 < o1) {
          std::memcpy(pre->data() + (o0 - me.base_address),
                      staged.bytes->data() + (o0 - staged.offset),
                      size_t(o1 - o0));
        }
      }
      bool complete = true;
      if (superseded) {
        // Only pages an older record still owned: its words there are not in
        // RAM yet. Pages it already published hold RAM's (possibly newer)
        // bytes, which the buffer snapshot above already has. Newest first,
        // so the oldest pre-image is the one left in place.
        for (auto it = superseded->rbegin(); it != superseded->rend(); ++it) {
          const PendingMemexport& old = it->record;
          if (it->owned.empty()) {
            continue;
          }
          if (!old.pre_image) {
            complete = false;
            break;
          }
          for (const auto& [o_start, o_length] : it->owned) {
            const uint64_t o0 = std::max<uint64_t>(
                o_start, std::max(old.base_address, me.base_address));
            const uint64_t o1 = std::min<uint64_t>(
                uint64_t(o_start) + o_length,
                std::min<uint64_t>(uint64_t(old.base_address) + old.size_bytes,
                                   me_end));
            if (o0 < o1) {
              std::memcpy(pre->data() + (o0 - me.base_address),
                          old.pre_image->data() + (o0 - old.base_address),
                          size_t(o1 - o0));
            }
          }
        }
      }
      if (complete) {
        me.pre_image = std::move(pre);
      }
    }
  }
  metal::MetalLazyPublication::Owner owner;
  owner.authority_sequence = me.authority_sequence;
  owner.submission = me.submission;
  owner.guest_addr = me.base_address;
  owner.range_bytes = me.size_bytes;
  owner.linear = true;
  owner.pre_image = me.pre_image;
  lazy_publication_.Arm(owner, nullptr, nullptr);
  memory_->EnablePhysicalMemoryAccessCallbacks(me.base_address, me.size_bytes,
                                               false, true);
  me.lazy_armed = 1u;
}

void MetalCommandProcessor::RearmLazyPublications() {
  if (!memory_) {
    return;
  }
  for (PendingWriteback& wb : pending_writebacks_) {
    if (wb.lazy_armed && lazy_publication_.Owns(wb.authority_sequence)) {
      memory_->EnablePhysicalMemoryAccessCallbacks(
          wb.guest_addr, wb.range_bytes(), false, true);
    }
  }
  for (PendingMemexport& me : pending_memexports_) {
    if (me.lazy_armed && lazy_publication_.Owns(me.authority_sequence)) {
      memory_->EnablePhysicalMemoryAccessCallbacks(me.base_address,
                                                   me.size_bytes, false, true);
    }
  }
}

bool MetalCommandProcessor::LazyWritebackEnabled() const {
  // Default ON at draw resolution scale > 1 (XE_METAL_LAZY_WRITEBACK=0 rolls
  // back; XE_METAL_LAZY_WRITEBACK=2 forces ON at 1x too).
  static const int s_mode = [] {
    const char* v = std::getenv("XE_METAL_LAZY_WRITEBACK");
    if (!v || !v[0]) {
      return 1;
    }
    if (v[0] == '0' && !v[1]) {
      return 0;
    }
    if (v[0] == '2' && !v[1]) {
      return 2;
    }
    return 1;
  }();
  if (s_mode == 0) {
    return false;
  }
  if (s_mode == 2) {
    return true;
  }
  return draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1;
}

bool MetalCommandProcessor::LazyWritebackDepthEnabled() const {
  static const bool s_depth = metal::ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_LAZY_WRITEBACK_DEPTH"), true);
  return LazyWritebackEnabled() && s_depth;
}

void MetalCommandProcessor::RebuildDeferredWritebackRegionMask() {
  uint64_t mask = 0;
  for (const DeferredSnapshotWriteback& d : deferred_writebacks_) {
    if (d.extent_length) {
      mask |= MetalSharedMemory::DeferredWbRegionMask(d.extent_start,
                                                      d.extent_length);
    }
  }
  deferred_wb_region_mask_ = mask;
}

void MetalCommandProcessor::PrepareDeferredWritebacksForOverwrite(
    void* snapshot, uint32_t dest_base, uint32_t extent_start,
    uint32_t extent_length, uint32_t width, uint32_t height,
    uint32_t strip_x_offset, uint32_t strip_y_offset,
    uint32_t dest_pitch_aligned, uint32_t dest_offset_x,
    uint32_t dest_offset_y, uint32_t dest_bpp_log2) {
  if (deferred_writebacks_.empty() || materializing_deferred_writebacks_) {
    return;
  }
  const uint64_t new_start = extent_start;
  const uint64_t new_end = new_start + extent_length;
  // Prune any CPU-discarded entries first.
  std::vector<uint64_t> discarded_seqs;
  if (deferred_watch_count_.load(std::memory_order_acquire) != 0) {
    std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
    for (auto it = deferred_watch_ranges_.begin();
         it != deferred_watch_ranges_.end();) {
      if (it->discarded) {
        discarded_seqs.push_back(it->authority_sequence);
        it = deferred_watch_ranges_.erase(it);
      } else {
        ++it;
      }
    }
    deferred_watch_count_.store(uint32_t(deferred_watch_ranges_.size()),
                                std::memory_order_release);
  }
  if (!discarded_seqs.empty()) {
    for (auto it = deferred_writebacks_.begin();
         it != deferred_writebacks_.end();) {
      if (std::find(discarded_seqs.begin(), discarded_seqs.end(),
                    it->authority_sequence) != discarded_seqs.end()) {
        if (it->snapshot) {
          id<MTLTexture> rel = (__bridge_transfer id<MTLTexture>)it->snapshot;
          (void)rel;
        }
        ++deferred_wb_retired_free_;
        it = deferred_writebacks_.erase(it);
      } else {
        ++it;
      }
    }
  }
  auto snapshot_storage_root = [](void* tex_ptr) -> void* {
    if (!tex_ptr) {
      return nullptr;
    }
    id<MTLTexture> tex = (__bridge id<MTLTexture>)tex_ptr;
    id<MTLTexture> parent = tex.parentTexture;
    return (__bridge void*)(parent ? parent : tex);
  };
  void* const snapshot_root = snapshot_storage_root(snapshot);
  static const bool s_exact_retire = metal::ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_LAZY_WB_EXACT_RETIRE"), true);
  std::vector<uint64_t> retired_seqs;
  for (size_t i = 0; i < deferred_writebacks_.size();) {
    DeferredSnapshotWriteback& d = deferred_writebacks_[i];
    const uint64_t d_start = d.extent_start;
    const uint64_t d_end = d_start + d.extent_length;
    // Map both resolves onto a shared 2D tiled coordinate frame when they have
    // the same (pitch, bpp) and either share base address or (for 32bpp/64bpp,
    // where 32x32 macro-tiles are exact linear multiples of 4KB/8KB with zero
    // cross-tile bank/pipe interleaving in xe_tiled2d_offset) differ by an
    // exact macro-tile offset (e.g. Far Cry 3 / SR4 vertical columns or strips).
    bool same_tiled_surface = false;
    uint32_t nx0 = dest_offset_x, ny0 = dest_offset_y;
    uint32_t dx0 = d.dest_offset_x, dy0 = d.dest_offset_y;
    if (s_exact_retire && dest_bpp_log2 <= 3u &&
        d.dest_bpp_log2 == dest_bpp_log2 && dest_pitch_aligned >= 32u &&
        (dest_pitch_aligned & 31u) == 0u &&
        d.dest_pitch_aligned == dest_pitch_aligned) {
      if (d.guest_addr == dest_base) {
        same_tiled_surface = (nx0 + width <= dest_pitch_aligned) &&
                             (dx0 + d.width <= dest_pitch_aligned);
      } else if (dest_bpp_log2 >= 2u) {
        const uint32_t tile_bytes = 1024u << dest_bpp_log2;
        const uint32_t tiles_per_row = dest_pitch_aligned >> 5u;
        const bool new_after = dest_base > d.guest_addr;
        const uint32_t delta =
            new_after ? (dest_base - d.guest_addr) : (d.guest_addr - dest_base);
        if ((delta & (tile_bytes - 1u)) == 0u && tiles_per_row > 0u) {
          const uint32_t tile_delta = delta / tile_bytes;
          const uint32_t rel_x = (tile_delta % tiles_per_row) << 5u;
          const uint32_t rel_y = (tile_delta / tiles_per_row) << 5u;
          if (new_after) {
            nx0 += rel_x;
            ny0 += rel_y;
          } else {
            dx0 += rel_x;
            dy0 += rel_y;
          }
          same_tiled_surface = (nx0 + width <= dest_pitch_aligned) &&
                               (dx0 + d.width <= dest_pitch_aligned);
        }
      }
    }
    const bool exact_full_cover =
        same_tiled_surface
            ? (nx0 <= dx0 && ny0 <= dy0 && nx0 + width >= dx0 + d.width &&
               ny0 + height >= dy0 + d.height)
            : (d.guest_addr == dest_base &&
               dest_pitch_aligned == d.dest_pitch_aligned &&
               dest_offset_x <= d.dest_offset_x &&
               dest_offset_y <= d.dest_offset_y &&
               dest_offset_x + width >= d.dest_offset_x + d.width &&
               dest_offset_y + height >= d.dest_offset_y + d.height);
    // A full-pitch contiguous resolve completely overwrites every byte in
    // [new_start, new_end), so any older deferred writeback wholly contained
    // inside it is dead even if its dimensions/pitch differed.
    const bool full_ram_cover =
        s_exact_retire && dest_offset_x == 0u && width >= dest_pitch_aligned &&
        extent_length && d.extent_length && new_start <= d_start &&
        new_end >= d_end;
    if (exact_full_cover || full_ram_cover) {
      retired_seqs.push_back(d.authority_sequence);
      if (d.snapshot) {
        id<MTLTexture> rel = (__bridge_transfer id<MTLTexture>)d.snapshot;
        (void)rel;
      }
      ++deferred_wb_retired_free_;
      deferred_writebacks_.erase(deferred_writebacks_.begin() + ptrdiff_t(i));
      continue;
    }
    const bool same_snap_overlap =
        snapshot_root && snapshot_storage_root(d.snapshot) == snapshot_root &&
        !(strip_x_offset + width <= d.strip_x_offset ||
          strip_x_offset >= d.strip_x_offset + d.width ||
          strip_y_offset + height <= d.strip_y_offset ||
          strip_y_offset >= d.strip_y_offset + d.height);
    const bool ram_overlap =
        same_tiled_surface
            ? !(nx0 + width <= dx0 || nx0 >= dx0 + d.width ||
                ny0 + height <= dy0 || ny0 >= dy0 + d.height)
            : (extent_length && d.extent_length && d_start < new_end &&
               d_end > new_start);
    if (same_snap_overlap || ram_overlap) {
      DeferredSnapshotWriteback copy = d;
      deferred_writebacks_.erase(deferred_writebacks_.begin() + ptrdiff_t(i));
      retired_seqs.push_back(copy.authority_sequence);
      ++deferred_wb_materialized_overwrite_;
      MaterializeSingleDeferredWriteback(copy);
      continue;
    }
    ++i;
  }
  if (!discarded_seqs.empty() || !retired_seqs.empty()) {
    RebuildDeferredWritebackRegionMask();
  }
  if (!retired_seqs.empty()) {
    std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
    deferred_watch_ranges_.erase(
        std::remove_if(deferred_watch_ranges_.begin(),
                       deferred_watch_ranges_.end(),
                       [&](const DeferredWatchEntry& e) {
                         return std::find(retired_seqs.begin(),
                                          retired_seqs.end(),
                                          e.authority_sequence) !=
                                retired_seqs.end();
                       }),
        deferred_watch_ranges_.end());
    deferred_watch_count_.store(uint32_t(deferred_watch_ranges_.size()),
                                std::memory_order_release);
  }
}

void MetalCommandProcessor::RegisterDeferredSnapshotWriteback(
    const DeferredSnapshotWriteback& rec) {
  DeferredSnapshotWriteback stored = rec;
  if (stored.snapshot) {
    id<MTLTexture> tex = (__bridge id<MTLTexture>)stored.snapshot;
    stored.snapshot = (__bridge_retained void*)tex;
  }
  deferred_writebacks_.push_back(stored);
  if (stored.extent_length) {
    deferred_wb_region_mask_ |= MetalSharedMemory::DeferredWbRegionMask(
        stored.extent_start, stored.extent_length);
  }
  ++deferred_wb_enqueued_;
  if (shared_memory_) {
    // Invalidate watching shared_texture_cache_ entries on this range so any
    // non-bridge consumer reloads from shared_memory_ and triggers on-demand
    // materialization, without retiring our own snapshot bridge.
    shared_memory_->FireRangeWatches(stored.extent_start, stored.extent_length,
                                     /*invalidated_by_gpu=*/true);
  }
  {
    std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
    deferred_watch_ranges_.push_back(DeferredWatchEntry{
        stored.extent_start, stored.extent_length, stored.authority_sequence,
        false});
    deferred_watch_count_.store(uint32_t(deferred_watch_ranges_.size()),
                                std::memory_order_release);
  }
  if (memory_ && lazy_read_callback_handle_) {
    memory_->EnablePhysicalMemoryAccessCallbacks(
        stored.extent_start, stored.extent_length, false, true);
  }
  if ((deferred_wb_enqueued_ & 4095u) == 0u || deferred_wb_enqueued_ == 64u) {
    XELOGI("MetalLazyWriteback: enqueued={} retired_free={} mat_gpu={} "
           "mat_cpu={} mat_overwrite={} active={}",
           deferred_wb_enqueued_, deferred_wb_retired_free_,
           deferred_wb_materialized_gpu_, deferred_wb_materialized_cpu_,
           deferred_wb_materialized_overwrite_, deferred_writebacks_.size());
  }
}

bool MetalCommandProcessor::MaterializeSingleDeferredWriteback(
    DeferredSnapshotWriteback& rec) {
  struct Guard {
    bool& flag;
    ~Guard() { flag = false; }
  };
  const bool was_mat = materializing_deferred_writebacks_;
  materializing_deferred_writebacks_ = true;
  Guard guard{materializing_deferred_writebacks_};
  if (was_mat) {
    materializing_deferred_writebacks_ = true;
  }
  auto release_snap = [&]() {
    if (rec.snapshot) {
      id<MTLTexture> rel = (__bridge_transfer id<MTLTexture>)rec.snapshot;
      (void)rel;
      rec.snapshot = nullptr;
    }
  };
  if (!rec.snapshot || !shared_memory_ || !render_target_cache_) {
    release_snap();
    return false;
  }
  PrepareTransferCommandBuffer(uint32_t(metal::MetalTransferSite::kResolve));
  if (!frame_command_buffer_) {
    release_snap();
    return false;
  }
  if (!shared_memory_->RequestRange(rec.guest_addr, rec.extent_bytes)) {
    release_snap();
    return false;
  }
  PrepareTransferCommandBuffer(uint32_t(metal::MetalTransferSite::kResolve));
  if (!frame_command_buffer_) {
    release_snap();
    return false;
  }
  MetalRenderTargetCache::SnapshotScatterParams sp{
      rec.width,
      rec.height,
      rec.strip_y_offset,
      rec.guest_addr,
      rec.dest_pitch_aligned,
      rec.dest_offset_x,
      rec.dest_offset_y,
      rec.extent_bytes,
      rec.dest_format,
      rec.dest_bpp_log2,
      rec.dest_endian,
      rec.dest_number,
      rec.depth_is_float24,
      0u};
  const bool ok = render_target_cache_->EncodeSnapshotScatterToRam(
      frame_command_buffer_, rec.snapshot, shared_memory_->GetBuffer(),
      rec.is_depth != 0, sp);
  release_snap();
  if (!ok) {
    return false;
  }
  pending_writebacks_.push_back(PendingWriteback{
      nullptr,
      rec.guest_addr,
      rec.width,
      rec.height,
      1u << rec.dest_bpp_log2,
      0u,
      rec.dest_endian,
      rec.dest_pitch_aligned,
      rec.dest_offset_x,
      rec.dest_offset_y,
      rec.extent_bytes,
      rec.dest_height_aligned,
      0u,
      0u,
      0u,
      rec.layout_swap_rb,
      1u,
      S7TagsOff() ? 0 : CurrentEncodingSubmission(),
      rec.dest_format,
      rec.draw_index,
      rec.enqueue_swap,
      0u,
      ++memory_authority_sequence_});
  RegisterGpuResidentResolve(rec.extent_start, rec.extent_length);
  if (!rec.is_depth && texture_cache_) {
    texture_cache_->MarkResolvedTargetRamBacked(
        rec.guest_addr, rec.width, rec.height, rec.full_rect_geometry,
        rec.dest_endian,
        (rec.dest_offset_x == 0 && rec.dest_offset_y == 0)
            ? rec.dest_pitch_aligned
            : 0u,
        rec.dest_format);
  }
  return true;
}

bool MetalCommandProcessor::MaterializeDeferredWritebacksForRange(
    uint32_t start, uint32_t length, bool from_cpu) {
  if (!deferred_wb_region_mask_ || !length ||
      materializing_deferred_writebacks_ ||
      (deferred_wb_region_mask_ &
       MetalSharedMemory::DeferredWbRegionMask(start, length)) == 0) {
    return false;
  }
  if (deferred_writebacks_.empty()) {
    return false;
  }
  const uint64_t r0 = start;
  const uint64_t r1 = r0 + length;
  std::vector<DeferredSnapshotWriteback> to_mat;
  std::vector<uint64_t> removed_seqs;
  for (size_t i = 0; i < deferred_writebacks_.size();) {
    const DeferredSnapshotWriteback& d = deferred_writebacks_[i];
    if (d.extent_length && uint64_t(d.extent_start) < r1 &&
        uint64_t(d.extent_start) + d.extent_length > r0) {
      removed_seqs.push_back(d.authority_sequence);
      to_mat.push_back(d);
      deferred_writebacks_.erase(deferred_writebacks_.begin() + ptrdiff_t(i));
    } else {
      ++i;
    }
  }
  if (to_mat.empty()) {
    return false;
  }
  RebuildDeferredWritebackRegionMask();
  bool any = false;
  for (DeferredSnapshotWriteback& rec : to_mat) {
    if (from_cpu) {
      ++deferred_wb_materialized_cpu_;
      // Remember bases that the guest CPU actively reads (e.g. Kinect NUI
      // centroid/mask buffers) so subsequent frames write them back inline in
      // IssueCopy instead of paying a per-buffer CPU fault + hazard flush.
      lazy_wb_cpu_read_bases_.insert(rec.guest_addr);
    } else {
      ++deferred_wb_materialized_gpu_;
    }
    if (MaterializeSingleDeferredWriteback(rec)) {
      any = true;
    }
  }
  {
    std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
    deferred_watch_ranges_.erase(
        std::remove_if(deferred_watch_ranges_.begin(),
                       deferred_watch_ranges_.end(),
                       [&](const DeferredWatchEntry& e) {
                         return std::find(removed_seqs.begin(),
                                          removed_seqs.end(),
                                          e.authority_sequence) !=
                                removed_seqs.end();
                       }),
        deferred_watch_ranges_.end());
    deferred_watch_count_.store(uint32_t(deferred_watch_ranges_.size()),
                                std::memory_order_release);
  }
  return any;
}

void MetalCommandProcessor::MaterializeDeferredWritebacksForSnapshot(
    void* snapshot) {
  if (!snapshot || deferred_writebacks_.empty() ||
      materializing_deferred_writebacks_) {
    return;
  }
  auto snapshot_storage_root = [](void* tex_ptr) -> void* {
    if (!tex_ptr) {
      return nullptr;
    }
    id<MTLTexture> tex = (__bridge id<MTLTexture>)tex_ptr;
    id<MTLTexture> parent = tex.parentTexture;
    return (__bridge void*)(parent ? parent : tex);
  };
  void* const snapshot_root = snapshot_storage_root(snapshot);
  std::vector<DeferredSnapshotWriteback> to_mat;
  std::vector<uint64_t> removed_seqs;
  for (size_t i = 0; i < deferred_writebacks_.size();) {
    if (snapshot_storage_root(deferred_writebacks_[i].snapshot) ==
        snapshot_root) {
      removed_seqs.push_back(deferred_writebacks_[i].authority_sequence);
      to_mat.push_back(deferred_writebacks_[i]);
      deferred_writebacks_.erase(deferred_writebacks_.begin() + ptrdiff_t(i));
    } else {
      ++i;
    }
  }
  if (to_mat.empty()) {
    return;
  }
  RebuildDeferredWritebackRegionMask();
  {
    std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
    deferred_watch_ranges_.erase(
        std::remove_if(deferred_watch_ranges_.begin(),
                       deferred_watch_ranges_.end(),
                       [&](const DeferredWatchEntry& e) {
                         return std::find(removed_seqs.begin(),
                                          removed_seqs.end(),
                                          e.authority_sequence) !=
                                removed_seqs.end();
                       }),
        deferred_watch_ranges_.end());
    deferred_watch_count_.store(uint32_t(deferred_watch_ranges_.size()),
                                std::memory_order_release);
  }
  for (DeferredSnapshotWriteback& rec : to_mat) {
    ++deferred_wb_materialized_overwrite_;
    MaterializeSingleDeferredWriteback(rec);
  }
}

void MetalCommandProcessor::MaterializeAllDeferredWritebacks() {
  if (deferred_writebacks_.empty() || materializing_deferred_writebacks_) {
    return;
  }
  std::vector<DeferredSnapshotWriteback> to_mat;
  to_mat.swap(deferred_writebacks_);
  deferred_wb_region_mask_ = 0;
  {
    std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
    deferred_watch_ranges_.clear();
    deferred_watch_count_.store(0u, std::memory_order_release);
  }
  for (DeferredSnapshotWriteback& rec : to_mat) {
    ++deferred_wb_materialized_cpu_;
    MaterializeSingleDeferredWriteback(rec);
  }
}

void MetalCommandProcessor::ClearDeferredWritebacks() {
  for (auto& d : deferred_writebacks_) {
    if (d.snapshot) {
      id<MTLTexture> rel = (__bridge_transfer id<MTLTexture>)d.snapshot;
      (void)rel;
      d.snapshot = nullptr;
    }
  }
  deferred_writebacks_.clear();
  deferred_wb_region_mask_ = 0;
  lazy_wb_cpu_read_bases_.clear();
  {
    std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
    deferred_watch_ranges_.clear();
    lazy_materialize_requests_.clear();
    deferred_watch_count_.store(0u, std::memory_order_release);
    lazy_materialize_pending_.store(false, std::memory_order_release);
    lazy_materialize_completed_seq_.store(lazy_materialize_next_seq_,
                                          std::memory_order_release);
  }
}

// A GPU-resident resolve record was just pushed: the shared buffer holds its
// bytes at the guest tiled addresses. Mark the pages GPU-written, fire the
// range watches, and (stage 2) arm demand-driven publication.
void MetalCommandProcessor::RegisterGpuResidentResolve(uint32_t base,
                                                       uint32_t extent_bytes) {
  if (trace_playback_context()) {
    playback_gpu_written_.emplace_back(base, extent_bytes);
  }
  pending_writebacks_.back().gpu_current = 1u;
  if (GuestRamWatchOverlaps(base, extent_bytes)) {
    XELOGW("GuestRamWatch gpu_resolve {:08X}+{:X} seq={} sub={} swap#{}",
           base, extent_bytes, pending_writebacks_.back().authority_sequence,
           pending_writebacks_.back().submission, swap_count_);
  }
  NoteDiscreteProducedResolve(base, extent_bytes);
  // Mark the destination GPU-written so the shared-memory
  // validity model does not upload guest RAM over the freshly
  // scattered bytes. LEAN marking (validity bits only), NOT the
  // memexport-style RangeWrittenByGpu: that fires the global
  // watch, whose queued invalidation applies the DEFAULT
  // kAllRepresentations scope and ERASES the resolve's own
  // just-registered bridge — probe #5 measured 143k vs 13.5k
  // slot re-registrations per arm from exactly this. The CPU
  // path's publication deliberately suppresses the same global
  // fan-out for self-publications; cached-texture refresh is
  // owed (and delivered) by the drain-side invalidation, and
  // mid-frame consumers reach it through the corridor exactly
  // as on the default path.
  if (shared_memory_) {
    shared_memory_->ReassertGpuWritten(
        base, extent_bytes);
    // The content-change signal for WATCHING textures (the
    // shared-route entries reload from the buffer, GPU-ordered)
    // — per-range only, so the global fan-out's default-scope
    // invalidation cannot retire this resolve's own bridge
    // (the probe #5/#6 churn). Without this, an
    // ordering-served consumer reads the PREVIOUS generation's
    // route entry (SF4 10581: 125k px when ordering first
    // fired in replay).
    shared_memory_->FireRangeWatches(
        base, extent_bytes,
        /*invalidated_by_gpu=*/true);
  }
  if (lazy_read_callback_handle_ && !trace_writer_.is_open() &&
      !trace_playback_context()) {
    // Stage 2: arm now (page ownership + read watch), and retire
    // older armed GPU-current records this one fully covers --
    // their bytes are superseded in the buffer, RAM will get the
    // newest on demand, and an unbounded pending list would make
    // every consumer decision O(records).
    const uint32_t new_start = pending_writebacks_.back().guest_addr;
    const uint32_t new_end =
        new_start + pending_writebacks_.back().range_bytes();
    const uint64_t newest_sequence =
        pending_writebacks_.back().authority_sequence;
    for (auto it = pending_writebacks_.begin();
         it != pending_writebacks_.end();) {
      if (it->authority_sequence != newest_sequence &&
          it->gpu_current && it->lazy_armed && !it->staging &&
          !(it->dest_is_3d && pending_writebacks_.back().dest_is_3d &&
            it->dest_slice != pending_writebacks_.back().dest_slice) &&
          it->guest_addr >= new_start &&
          it->guest_addr + it->range_bytes() <= new_end) {
        // Ordering census (XE_METAL_LAZY_ORDER_CENSUS): byte-range nesting
        // does not imply the newer rectangle rewrote the older one's texels
        // (sub-rectangles at one base, different offsets). Count retires the
        // geometry cannot prove superseded.
        const bool s_retire_census =
            metal::GetMetalEnvFlags().lazy_order_census;
        // Strict covered retire (XE_METAL_LAZY_RETIRE_STRICT=1, default OFF:
        // 2026-10-25 RotTR A/B made the flash MORE frequent, 56/409 vs
        // 7/135, so retention is not the answer there; kept as a lever):
        // a byte-range nesting is only a retirement when the newer rectangle
        // provably rewrites every texel of the older one. Otherwise the older
        // record stays pending: its bytes are still the GPU's newest for the
        // texels the newer resolve did not touch, uploads must keep skipping
        // its span and lazy publication must still own it. Rise of the Tomb
        // Raider 2026-10-25: its transient ring interleaves CPU scratch with
        // 32x32 colour-LUT slab resolves; an 8x8 resolve landing on a slab's
        // base retired the slab "covered", the slab was never published, and
        // the page's next CPU upload copied stale RAM over the slab while the
        // frame's LUT load (and the previous frame's, in flight) still read
        // it: one psychedelic frame (~8% of gameplay seconds).
        static const bool s_retire_strict = metal::ParseMetalEnvironmentFlag(
            std::getenv("XE_METAL_LAZY_RETIRE_STRICT"), false);
        if (s_retire_census || s_retire_strict) {
          const PendingWriteback& nw = pending_writebacks_.back();
          auto pitch = [](const PendingWriteback& w) {
            return w.dest_pitch_aligned ? w.dest_pitch_aligned
                                        : ((w.width + 31u) & ~31u);
          };
          // A tiled resolve whose rectangle is its whole pitch from row 0 in
          // whole 32-row bands writes every byte of its extent.
          bool newer_whole_extent =
              nw.dest_offset_x == 0 && nw.dest_offset_y == 0 &&
              nw.width == pitch(nw) && (nw.height & 31u) == 0;
          // Otherwise same pitch and bpp with a base offset of whole 32x32
          // tiles: tiled addresses are linear in the tile index and the
          // bank/pipe bits only see (x >> 3) & 3 and y & 24, which whole-tile
          // shifts leave unchanged, so the older rectangle sits at
          // (+shift_x, +shift_y) in the newer record's frame.
          bool contained = newer_whole_extent;
          const uint32_t tile_bytes = 32u * 32u * nw.bpp;
          const uint32_t tiles_per_row = pitch(nw) / 32u;
          if (!contained && it->bpp == nw.bpp && pitch(*it) == pitch(nw) &&
              tile_bytes && tiles_per_row && it->guest_addr >= nw.guest_addr &&
              (it->guest_addr - nw.guest_addr) % tile_bytes == 0) {
            uint32_t tiles = (it->guest_addr - nw.guest_addr) / tile_bytes;
            uint32_t shift_x = tiles % tiles_per_row * 32u;
            uint32_t shift_y = tiles / tiles_per_row * 32u;
            contained =
                it->dest_offset_x + shift_x >= nw.dest_offset_x &&
                it->dest_offset_x + shift_x + it->width <=
                    nw.dest_offset_x + nw.width &&
                it->dest_offset_y + shift_y >= nw.dest_offset_y &&
                it->dest_offset_y + shift_y + it->height <=
                    nw.dest_offset_y + nw.height;
          }
          static uint64_t s_retires = 0, s_unproven = 0;
          ++s_retires;
          if (!contained && s_retire_strict) {
            ++s_unproven;
            if (s_retire_census && s_unproven <= 100) {
              XELOGW(
                  "MetalLazyRetireCensus #{} swap#{}: KEPT {:08X} {}x{} "
                  "off=({},{}) bpp={} pitch={} under {:08X} {}x{} off=({},{}) "
                  "bpp={} pitch={} (not provably superseded)",
                  s_unproven, swap_count_, it->guest_addr, it->width,
                  it->height, it->dest_offset_x, it->dest_offset_y, it->bpp,
                  pitch(*it), nw.guest_addr, nw.width, nw.height,
                  nw.dest_offset_x, nw.dest_offset_y, nw.bpp, pitch(nw));
            }
            ++it;
            continue;
          }
          if (!contained) {
            ++s_unproven;
            if (s_unproven <= 100) {
              XELOGW(
                  "MetalLazyRetireCensus #{} swap#{}: retired {:08X} {}x{} "
                  "off=({},{}) bpp={} pitch={} under {:08X} {}x{} off=({},{}) "
                  "bpp={} pitch={}",
                  s_unproven, swap_count_, it->guest_addr, it->width,
                  it->height, it->dest_offset_x, it->dest_offset_y, it->bpp,
                  pitch(*it), nw.guest_addr, nw.width, nw.height,
                  nw.dest_offset_x, nw.dest_offset_y, nw.bpp, pitch(nw));
            }
          }
          if ((s_retires & 1023) == 1) {
            XELOGI(
                "MetalLazyRetireCensus summary: {} covered retires, {} not "
                "provably superseded",
                s_retires, s_unproven);
          }
        }
        lazy_publication_.Retire(it->authority_sequence);
        it = pending_writebacks_.erase(it);
      } else {
        ++it;
      }
    }
    ArmLazyPublication(pending_writebacks_.back());
  }
}

bool MetalCommandProcessor::NeedBasedWaitsEnabled() {
  // DEFAULT ON since 2026-10-31: a consumer that needs a producer's output
  // waits for that producer's submission only, instead of committing and
  // draining the whole open command buffer. Fable II on the M1 Max 19 -> 30
  // fps (41 tess-factor reads/frame each drained ~410 draws); library sweeps
  // on the M1 Max and M4 mini unchanged elsewhere, 0 faults/skips. Rollback:
  // XE_METAL_NEED_BASED_WAITS=0 (exact 0 / malformed = off, the house shape).
  static const bool s_enabled = [] {
    const char* value = std::getenv(metal::kNeedBasedWaitsEnvVar);
    if (value && value[0] && !((value[0] == '0' || value[0] == '1') &&
                               !value[1])) {
      XELOGW(
          "XE_METAL_NEED_BASED_WAITS='{}' is malformed; failing closed to off "
          "(use 0 or 1)",
          value);
    }
    // Empty counts as unset (harness arms pass VAR= for the default).
    return metal::ParseMetalEnvironmentFlag(value && value[0] ? value : nullptr,
                                            true);
  }();
  return s_enabled;
}

bool MetalCommandProcessor::ResolveSnapshotsForAllEnabled() {
  static const bool enabled = [] {
    const char* value = std::getenv("XE_METAL_SNAPSHOT_ALL");
    return value && value[0] == '1' && !value[1];
  }();
  return enabled;
}

bool MetalCommandProcessor::ResolveOverlapsRecentFrontbuffer(
    uint32_t start, uint32_t length) const {
  for (const auto& [base, bytes] : recent_frontbuffers_) {
    if (bytes && start < base + bytes && start + std::max(length, 1u) > base) {
      return true;
    }
  }
  return false;
}

// Whether MSAA draw passes still resolve into their targets' 1-sample copies
// on store. Off by default (the copies are unread in canonical mode);
// XE_METAL_MS_RESOLVE_STORE=1 is the exact rollback. The diagnostics that read
// a target's 1-sample contents keep it on.
bool MetalCommandProcessor::MsaaResolveOnStoreEnabled() {
  static const bool enabled = [] {
    const char* value = std::getenv("XE_METAL_MS_RESOLVE_STORE");
    if (value && value[0] == '1' && !value[1]) {
      return true;
    }
    if (std::getenv("XE_METAL_PROBE_RESOLVE")) {
      return true;
    }
    return false;
  }();
  return enabled;
}

bool MetalCommandProcessor::SharedResolveArraysEnabled() {
  // Default ON (XE_METAL_SHARED_RESOLVE_ARRAYS=0 rolls back to the CPU slice
  // writeback). Array / slice destinations take the shared resolve shaders:
  // Rise of the Tomb Raider builds a 32x32x32 colour-grading LUT from 32
  // slice resolves a frame, and the CPU writeback cost ~8 ms of GPU wait and
  // 35 texture drains a swap. The route first shipped opt-in because the
  // volume consumer sampled stale bytes: the direct colour path skipped the
  // canonical EDRAM pack the shared shader reads, and RAM publication walked
  // the slice with the 2D addresser. Both fixed (replay oracle: frame 24610,
  // LUT texture and RAM byte-identical to the CPU path).
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_SHARED_RESOLVE_ARRAYS");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return s_enabled;
}

bool MetalCommandProcessor::ResolveNumberFormatEnabled() {
  // Fixed-point resolve destinations pack by RB_COPY_DEST_INFO's number
  // format (signed fraction / integer) instead of always as an unsigned
  // fraction. Rise of the Tomb Raider resolves its -32..32 particle target
  // with exp_bias -5 into a signed 16_16_16_16 texture; the unsigned pack
  // zeroed every negative value and the composite washed the frame.
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_RESOLVE_NUMBER_FORMAT");
    return !(value && value[0] == '0' && !value[1]);
  }();
  return s_enabled;
}

bool MetalCommandProcessor::SharedResolveShadersEnabled() {
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_SHARED_RESOLVE");
    if (!value || !value[0]) {
      return false;
    }
    if (value[0] == '1' && !value[1]) {
      return true;
    }
    if (!(value[0] == '0' && !value[1])) {
      XELOGW(
          "XE_METAL_SHARED_RESOLVE='{}' is malformed; failing closed to off "
          "(use 0 or 1)",
          value);
    }
    return false;
  }();
  return s_enabled;
}

// Dispatch the SHARED resolve-copy shader for `resolve_info`, writing EDRAM
// output straight into the shared-memory buffer at guest tiled addresses.
// Mirrors the D3D12/Vulkan sequence exactly (d3d12_render_target_cache.cc
// ~1385-1412): shared selector -> commit destination -> bind -> dispatch ->
// invalidate. Returns false if anything is unavailable, and the caller keeps
// its existing path; nothing here is a fallback of its own.
bool MetalCommandProcessor::DispatchSharedResolveCopy(
    const draw_util::ResolveInfo& resolve_info) {
  // Bounded decline reporting. A route that silently declines looks exactly
  // like a route that ran and changed nothing -- which is precisely how the
  // first live run read (0 dispatches, identical fps, zero faults).
  static uint32_t s_decline_logs = 0;
  auto decline = [&](const char* reason) {
    if (s_decline_logs++ < 16) {
      XELOGW("MetalSharedResolve: declined ({}) dest={:08X}", reason,
             resolve_info.copy_dest_base);
    }
    return false;
  };
  if (!resolve_shader_pipelines_.initialized()) {
    return decline("pipelines-uninitialized");
  }
  if (!shared_memory_ || !render_target_cache_ || !frame_command_buffer_) {
    return decline("no-shared-memory-or-cache-or-cb");
  }
  draw_util::ResolveCopyShaderConstants constants;
  uint32_t group_count_x = 0;
  uint32_t group_count_y = 0;
  // ONE selector, shared with D3D12/Vulkan: it decides the shader, fills the
  // constants and returns the dispatch shape. Metal's canonical EDRAM and
  // shared resolve pipelines are 1x unscaled; kConvertTo1111 (DXT3A_AS_1_1_1_1)
  // always runs unscaled against canonical EDRAM even at higher draw scales.
  const bool unscaled_copy =
      resolve_info.rb_copy_control.copy_command ==
      xenos::CopyCommand::kConvertTo1111;
  draw_util::ResolveCopyShaderIndex shader_index = resolve_info.GetCopyShader(
      unscaled_copy ? 1u : draw_resolution_scale_x_,
      unscaled_copy ? 1u : draw_resolution_scale_y_, constants, group_count_x,
      group_count_y);
  if (shader_index == draw_util::ResolveCopyShaderIndex::kUnknown) {
    return decline("shader-index-unknown");
  }
  if (!group_count_x || !group_count_y) {
    return decline("empty-dispatch");
  }
  void* pipeline_ptr = resolve_shader_pipelines_.PipelineFor(shader_index);
  if (!pipeline_ptr) {
    return decline("no-pipeline-for-index");
  }
  // BISECT (task 6.1). The failing SF4 resolves differ from the working JC2
  // ones almost only in EDRAM source placement: base_tiles 48 vs 0 and
  // pitch_tiles 7 vs 4. Metal materializes its canonical EDRAM PER RESOLVE
  // (PrepareCanonicalEdramForResolve over the resolve's span), so a shared
  // shader reading a source region Metal never prepared would read garbage.
  // These gates isolate that without changing any default.
  static const bool s_base0_only =
      std::getenv("XE_METAL_SHARED_RESOLVE_BASE0") != nullptr;
  static const bool s_pitch4_only =
      std::getenv("XE_METAL_SHARED_RESOLVE_PITCH4") != nullptr;
  if (s_base0_only && resolve_info.color_edram_info.base_tiles != 0) {
    return decline("bisect-nonzero-edram-base");
  }
  if (s_pitch4_only && resolve_info.color_edram_info.pitch_tiles != 4) {
    return decline("bisect-pitch-not-4");
  }
  // Commit the destination pages before the GPU writes them, exactly as the
  // other backends do. Without this the buffer's content for the destination
  // extent is not established, and the parts of the extent the resolve does
  // not write (tiled alignment padding) would not hold guest content.
  if (!shared_memory_->RequestRange(resolve_info.copy_dest_extent_start,
                                    resolve_info.copy_dest_extent_length)) {
    return decline("dest-request-range-failed");
  }
  id<MTLBuffer> dest_buffer =
      (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
  id<MTLBuffer> edram_buffer =
      (__bridge id<MTLBuffer>)render_target_cache_->canonical_edram_buffer();
  if (!dest_buffer || !edram_buffer) {
    return decline("null-dest-or-edram-buffer");
  }
  // At draw_resolution_scale > 1, canonical_edram_ is scaled (sx * sy), so the
  // unscaled shared resolve_dxt3aas1111_cs would read wrong EDRAM offsets.
  // Dispatch the scale-aware canonical DXT3A_AS_1_1_1_1 kernel instead, which
  // samples xe_resolve_host_pixel for each guest pixel in every 4x4 block.
  if (unscaled_copy &&
      (draw_resolution_scale_x_ > 1 || draw_resolution_scale_y_ > 1)) {
    const auto& dc = resolve_info.copy_dest_coordinate_info;
    const uint32_t rw = uint32_t(resolve_info.coordinate_info.width_div_8) << 3;
    const uint32_t rh = uint32_t(resolve_info.height_div_8) << 3;
    const uint32_t dest_extent_bytes =
        resolve_info.copy_dest_extent_start - resolve_info.copy_dest_base +
        resolve_info.copy_dest_extent_length;
    if (!render_target_cache_->ResolveCanonicalDxt3a1111(
            frame_command_buffer_, resolve_info.color_edram_info.base_tiles,
            resolve_info.color_edram_info.pitch_tiles,
            uint32_t(resolve_info.color_edram_info.msaa_samples),
            uint32_t(resolve_info.coordinate_info.edram_offset_x_div_8) << 3,
            uint32_t(resolve_info.coordinate_info.edram_offset_y_div_8) << 3,
            uint32_t(dc.copy_sample_select), rw, rh,
            (__bridge void*)dest_buffer, resolve_info.copy_dest_base,
            uint32_t(dc.pitch_aligned_div_32) << 5,
            (uint32_t(dc.offset_x_div_8) << 3) >> 2,
            (uint32_t(dc.offset_y_div_8) << 3) >> 2, dest_extent_bytes,
            uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
            constants.copy_func, constants.copy_ref, constants.copy_mask)) {
      return decline("scaled-dxt3a-1111-failed");
    }
    ++shared_resolve_dispatches_;
    return true;
  }
  id<MTLCommandBuffer> command_buffer =
      (__bridge id<MTLCommandBuffer>)frame_command_buffer_;
  id<MTLComputeCommandEncoder> encoder = [command_buffer computeCommandEncoder];
  encoder.label = @"cp:shared-resolve-copy";
  [encoder setComputePipelineState:(__bridge id<MTLComputePipelineState>)
                                       pipeline_ptr];
  // Pass the SHARED struct verbatim, exactly as D3D12 does
  // (SetComputeRoot32BitConstants over &copy_shader_constants). Rebuilding it
  // field-by-field from accessors would put this backend's transcription
  // between the shared producer and the shared shader -- the same duplicated
  // contract this whole redirection exists to remove.
  static_assert(sizeof(draw_util::ResolveCopyShaderConstants) ==
                    sizeof(MetalResolveShaderPipelines::ResolveConstants),
                "Metal push-constant mirror must match the shared struct");
  [encoder setBytes:&constants
             length:sizeof(constants)
            atIndex:MetalResolveShaderPipelines::kBufferIndexPushConstants];
  [encoder setBuffer:dest_buffer
              offset:0
             atIndex:MetalResolveShaderPipelines::kBufferIndexDest];
  [encoder setBuffer:edram_buffer
              offset:0
             atIndex:MetalResolveShaderPipelines::kBufferIndexEdram];
  // THREADGROUP SIZE IS NOT THE GROUP'S PIXEL FOOTPRINT.
  // `resolve_copy_shader_info[].group_size_{x,y}_log2` is the number of PIXELS
  // a group covers (64x8 for the fast 32bpp shader, 256x8 for DXT3A_AS_1_1_1_1),
  // and the shared host contract already used it to derive `group_count_{x,y}`.
  // The MSL threadgroup is the shader's own LOCAL_SIZE: 32x2 for
  // resolve_dxt3aas1111.xesli, and 8x8 for all other resolve copy shaders.
  const bool is_dxt3a_1111 =
      shader_index == draw_util::ResolveCopyShaderIndex::kDXT3AAs1111;
  const uint32_t local_size_x = is_dxt3a_1111 ? 32u : 8u;
  const uint32_t local_size_y = is_dxt3a_1111 ? 2u : 8u;
  MTLSize threads = MTLSizeMake(local_size_x, local_size_y, 1);
  [encoder dispatchThreadgroups:MTLSizeMake(group_count_x, group_count_y, 1)
          threadsPerThreadgroup:threads];
  [encoder endEncoding];
  // Engagement evidence. "Identical output" is only meaningful if the route
  // actually ran: a dispatcher that declined every resolve would produce a
  // byte-identical corpus for the trivial reason that nothing changed.
  ++shared_resolve_dispatches_;
  static uint32_t s_logs = 0;
  if (s_logs++ < 8) {
    XELOGI(
        "MetalSharedResolve: dispatched shader={} groups={}x{} dest={:08X} "
        "msaa={} sample_select={} edram_fmt={} 64bpp={} dest_fmt={} "
        "endian={} swap={} exp_bias={} edram_base={} edram_pitch={}",
        size_t(shader_index), group_count_x, group_count_y,
        resolve_info.copy_dest_base,
        uint32_t(resolve_info.color_edram_info.msaa_samples),
        uint32_t(resolve_info.copy_dest_coordinate_info.copy_sample_select),
        uint32_t(resolve_info.color_edram_info.format),
        uint32_t(resolve_info.color_edram_info.format_is_64bpp),
        uint32_t(resolve_info.copy_dest_info.copy_dest_format),
        uint32_t(resolve_info.copy_dest_info.copy_dest_endian),
        uint32_t(resolve_info.copy_dest_info.copy_dest_swap),
        int32_t(resolve_info.copy_dest_info.copy_dest_exp_bias),
        uint32_t(resolve_info.color_edram_info.base_tiles),
        uint32_t(resolve_info.color_edram_info.pitch_tiles));
  }
  return true;
}

bool MetalCommandProcessor::GpuResolveScatterEnabled() {
  // XE_METAL_GPU_RESOLVE (exact-0 rollback, DEFAULT ON since the 2026-08-29
  // counted gate: JC2 +12.0% / VP +4.9% across 24 ordinals, zero faults,
  // 12k-swap soaks green — see
  // xenia-mac-evidence/stage-b-reopen-20260818/gate/).
  // Stage B of implement-metal-gpu-visible-resolve-authority. The canonical
  // packed resolve writes GUEST-TILED straight into the shared buffer, the
  // record becomes GPU-current, and shared-buffer consumers stop waiting for
  // it. =0 is byte-identical to the staging + CPU-scatter path.
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_GPU_RESOLVE");
    if (!value || !value[0]) {
      return true;
    }
    if (value[0] == '0' && !value[1]) {
      return false;
    }
    if (!(value[0] == '1' && !value[1])) {
      XELOGW(
          "XE_METAL_GPU_RESOLVE='{}' is malformed; failing open to the "
          "default (on; use 0 or 1)",
          value);
    }
    return true;
  }();
  return s_enabled;
}

bool MetalCommandProcessor::ServingCensusEnabled() {
  // Exact-1 opt-in, default OFF, same house shape as the flags above. No
  // banner: this census changes nothing about the run, so a run carrying it is
  // still an ordinary run — only the extra classification work is added, which
  // is why it is not enabled during counted performance arms.
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_SERVING_CENSUS");
    return value && value[0] == '1' && !value[1];
  }();
  return s_enabled;
}

bool MetalCommandProcessor::SkipConsumerWaitEnabled() {
  // Exact-1 opt-in, warn-once fail-closed, DEFAULT OFF -- the house flag shape
  // (SeamTimingEnabled). The banner is a WARNING and prints exactly
  // once, from the first consultation: any log containing it names a run whose
  // guest-visible output is untrusted, which is what makes the arm disclosure
  // checkable after the fact.
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_SKIP_CONSUMER_WAIT");
    if (!value || !value[0]) {
      return false;
    }
    if (value[0] == '1' && !value[1]) {
      XELOGW(
          "XE_METAL_SKIP_CONSUMER_WAIT=1: consumer-dependency completion "
          "waits are ELIDED and pending producer records publish without "
          "finality proof. Guest reads may see STALE data. Diagnostic "
          "ceiling probe -- performance evidence only, correctness "
          "intentionally broken.");
      return true;
    }
    if (!(value[0] == '0' && !value[1])) {
      XELOGW(
          "XE_METAL_SKIP_CONSUMER_WAIT='{}' is malformed; failing closed to "
          "off (use 0 or 1)",
          value);
    }
    return false;
  }();
  return s_enabled;
}

void MetalCommandProcessor::PublishCompletedSubmission(uint64_t submission) {
  {
    // The high-water advance happens INSIDE completion_mutex_, not beside it.
    // The mutex is the truth boundary the waiter's locked re-check reads
    // across: publishing outside it left a window where a waiter could hold
    // the lock, observe "not yet completed", and be overtaken by this advance
    // before it reached the condition variable — the waiter would then be
    // counted as blocked and never wait. WaitForSubmission's kWait...Blocked
    // counter is evidence, and an attempted wait reported as a stall is
    // exactly the misreport the cost vocabulary forbids.
    //
    // Monotonic CAS retained even though the mutex now serializes publishers:
    // the value is still read LOCK-FREE by acquire loads all over this file
    // (GetCompletedSubmission, PumpCompletedActions, the fast path below), so
    // the release store is what publishes this submission's work to them, and
    // the compare keeps a late/out-of-order completion callback from moving
    // the high-water backwards.
    std::lock_guard<std::mutex> lock(completion_mutex_);
    uint64_t prev = completed_submission_.load(std::memory_order_relaxed);
    while (prev < submission &&
           !completed_submission_.compare_exchange_weak(
               prev, submission, std::memory_order_release,
               std::memory_order_relaxed)) {
    }
  }
  // Wake WaitForSubmission (S8) AFTER unlocking: a waiter woken here would
  // otherwise immediately re-block on the mutex we still held. No wakeup is
  // lost, because a waiter either (a) already holds the mutex, in which case
  // this store could not have happened until it entered the wait, or (b) takes
  // the mutex after this store and its predicate sees the new value without
  // waiting at all.
  completion_cv_.notify_all();
}


bool MetalCommandProcessor::WaitForSubmission(uint64_t submission,
                                              uint32_t timeout_ms,
                                              bool* out_did_block) {
  // Three separate facts, because collapsing them would misreport the cost: how
  // often the path was taken at all, how often it actually blocked, and how
  // often it gave up. The call is counted before the fast path so a wait
  // satisfied immediately is still visible as a wait that was requested.
  zero_copy_cost_.Count(metal::ZeroCopyCostCounter::kWaitForSubmissionCalls);
  if (out_did_block) {
    *out_did_block = false;
  }
  if (completed_submission_.load(std::memory_order_acquire) >= submission) {
    return true;
  }
  std::unique_lock<std::mutex> lock(completion_mutex_);
  // Counted here, not at the fast-path miss above: the submission can complete
  // between that unlocked check and this one, and a wait the condition variable
  // satisfies without sleeping is not a stall. Counting the miss would report
  // every completion race as a block.
  //
  // This re-check is EXACT, not merely likelier to be right, because
  // PublishCompletedSubmission advances the high-water under this same mutex,
  // which we hold continuously from here through wait_for's first predicate
  // evaluation. So a false re-check cannot be overtaken before the wait: the
  // count means the caller really did enter the condition-variable wait. It
  // does NOT claim the wait was long — a publisher already queued on this
  // mutex will wake it almost at once — only that the wait was entered, which
  // is the strongest fact this seam can state and the one the counter's name
  // is held to.
  if (completed_submission_.load(std::memory_order_acquire) < submission) {
    zero_copy_cost_.Count(
        metal::ZeroCopyCostCounter::kWaitForSubmissionBlocked);
    // The one exact blocking fact (see the comment above): callers wanting
    // blocked-attribution get it from HERE, never from their own unlocked
    // pre-checks.
    if (out_did_block) {
      *out_did_block = true;
    }
  }
  const int64_t pacing_wait_start =
      FramePacingCensusEnabled() ? FramePacingNowNs() : 0;
  bool ok = completion_cv_.wait_for(
      lock, std::chrono::milliseconds(timeout_ms), [&] {
        return completed_submission_.load(std::memory_order_acquire) >=
               submission;
      });
  if (pacing_wait_start && tls_pacing_wait_site >= 0) {
    const uint64_t waited = uint64_t(FramePacingNowNs() - pacing_wait_start);
    GetFramePacingClock().gpu_waited_ns.fetch_add(waited,
                                                  std::memory_order_relaxed);
    g_pacing_wait_site_ns[tls_pacing_wait_site].fetch_add(
        waited, std::memory_order_relaxed);
  }
  if (!ok) {
    zero_copy_cost_.Count(
        metal::ZeroCopyCostCounter::kWaitForSubmissionTimeouts);
    XELOGE(
        "MetalCommandProcessor: TIMEOUT waiting for submission {} "
        "(completed {}) — GPU wedged?",
        submission, completed_submission_.load(std::memory_order_acquire));
  }
  return ok;
}

namespace {
void EmitFaultEpisode(const metal::FaultEpisodeSummary& s, const char* why) {
  if (!s.valid) {
    return;
  }
  // The one line answering "how many times did the GPU actually break".
  XELOGE(
      "MetalGpuFaultEpisode episode={} epoch={} root_serial={} "
      "failed_submissions={} closed_by={}",
      s.episode, s.epoch, s.root_serial, s.failed_submissions, why);
}
}  // namespace

void MetalCommandProcessor::AssertFaultEpochOwnership() const {
  // ENFORCED, not merely documented. Episode attribution depends on epoch
  // capture/reservation never interleaving with epoch mutation/finalization,
  // and that is guaranteed only by both running on the GPU thread. A comment
  // cannot survive a future submission-thread refactor; this will fail it
  // loudly in Checked/Debug instead. worker_thread_ is null under trace replay,
  // where there is no separate GPU thread and the invariant holds trivially.
  assert_true(!worker_thread_ ||
              kernel::XThread::IsInThread(worker_thread_.get()));
}

void MetalCommandProcessor::MarkFaultEpochClosed(uint64_t epoch) {
  AssertFaultEpochOwnership();
  // Closing is NOT finalizing: a late callback bearing this epoch can still
  // revise the root downward, so the summary waits for outstanding == 0.
  fault_episodes_.MarkEpochClosed(epoch);
  SweepFinalizedFaultEpisodes();
}

void MetalCommandProcessor::SweepFinalizedFaultEpisodes() {
  for (uint32_t i = 0; i < fault_episodes_.tracked_epoch_count(); ++i) {
    uint64_t epoch = fault_episodes_.tracked_epoch_at(i);
    uint32_t outstanding =
        epoch_outstanding_[epoch % kFaultEpochSlots].load(
            std::memory_order_acquire);
    metal::FaultEpisodeSummary summary =
        fault_episodes_.TryFinalize(epoch, outstanding);
    EmitFaultEpisode(summary, "closed+drained");
  }
}

uint64_t MetalCommandProcessor::NoteFaultEpisodeMember(uint64_t submission,
                                                       uint64_t submit_epoch) {
  metal::EpisodeAdmission admission = metal::EpisodeAdmission::kAdmitted;
  uint64_t episode =
      fault_episodes_.NoteMember(submission, submit_epoch, &admission);
  if (admission == metal::EpisodeAdmission::kNoCapacity &&
      !fault_capture_disabled_) {
    // NEVER evict: an evicted epoch may still receive a late callback, and
    // losing that attribution silently is the failure this accounting exists
    // to prevent. Fail loudly and stop capturing instead.
    fault_capture_disabled_ = true;
    XELOGE(
        "MetalGpuFaultEpisode: episode capacity exhausted ({} live epochs, "
        "none finalizable); DISABLING further episode capture rather than "
        "evicting attribution that may still receive a late callback",
        fault_episodes_.live_epochs());
  }
  return episode;
}

void MetalCommandProcessor::DrainFaultedCommandBuffers() {
  // Owns every epoch mutation and every finalize sweep.
  AssertFaultEpochOwnership();
  std::vector<FaultedCompletion> faulted;
  {
    std::lock_guard<std::mutex> lock(fault_mutex_);
    faulted.swap(faulted_completions_);
  }
  std::vector<uint64_t> faulted_ids;
  faulted_ids.reserve(faulted.size());
  for (const FaultedCompletion& completion : faulted) {
    faulted_ids.push_back(completion.submission);
  }
  frame_gpu_fault_count_ += uint32_t(faulted_ids.size());
  // Any epoch that is closed and fully drained can now publish its FINAL root.
  SweepFinalizedFaultEpisodes();
  for (uint64_t id : faulted_ids) {
    faulted_submissions_.insert(id);
    // Bounded: fault-attribution evidence, not a growing ledger.
    if (faulted_submissions_.size() > 256) {
      faulted_submissions_.clear();
      faulted_submissions_.insert(id);
    }
  }
  // C1T-R M4 (mandatory): eagerly invalidate routed textures whose load rode
  // a lost submission — through the shared-memory authority, independent of
  // the bounded fault set above.
  if (shared_texture_cache_ && !faulted_ids.empty()) {
    shared_texture_cache_->OnSubmissionsFaulted(faulted_ids);
  }
  for (const FaultedCompletion& completion : faulted) {
    id<MTLCommandBuffer> command_buffer =
        (__bridge_transfer id<MTLCommandBuffer>)completion.command_buffer;
    const uint64_t faulted_submission = completion.submission;
    // Episode assignment BEFORE logging, so every fault line carries the
    // episode it belongs to and root/collateral can be told apart without
    // reconstructing it from revoke lines afterwards.
    const uint64_t episode =
        NoteFaultEpisodeMember(faulted_submission, completion.submit_epoch);
    const uint32_t s_cb_errors = ++cb_error_count_;
    if (s_cb_errors <= 32 || (s_cb_errors & 255) == 0) {
      LogCommandBufferFault(command_buffer, "frame commit", swap_count_,
                            faulted_submission, episode);
      XELOGE("  state: residency members={} in-flight={} (latest submission "
             "{}, completed {}), texture slots {}/{}, footprint {:.0f} MB",
             residency_members_.size(),
             submission_counter_ -
                 completed_submission_.load(std::memory_order_acquire),
             submission_counter_,
             completed_submission_.load(std::memory_order_acquire),
             texture_cache_ ? texture_cache_->slots_used() : 0,
             texture_cache_ ? texture_cache_->slots_capacity() : 0,
             ProcessFootprintMiB());
      XELOGE("  committed by {}; recent loads: {}",
             submission_counter_ - faulted_submission < 64
                 ? metal::SeamBoundaryReasonName(metal::SeamBoundaryReason(
                       submission_reason_ring_[faulted_submission % 64]))
                 : "(unknown)",
             shared_texture_cache_ ? shared_texture_cache_->DescribeRecentLoads()
                                   : std::string("(no shared cache)"));
      {
        std::map<std::pair<uint64_t, uint64_t>, std::pair<uint32_t, uint32_t>>
            pairs;
        for (const DrawPairNote& note : draw_pair_ring_) {
          if (note.submission == faulted_submission) {
            auto& entry = pairs[{note.vs, note.ps}];
            entry.first += note.count;
            entry.second = note.prim;
          }
        }
        std::string draws;
        for (const auto& [pair, entry] : pairs) {
          draws += fmt::format(" {:016X}/{:016X}:{}x{}", pair.first,
                               pair.second, entry.second, entry.first);
        }
        XELOGE("  draws (vs/ps:prim x count):{}",
               draws.empty() ? std::string(" (none recorded)") : draws);
        // The same runs in issue order, by draw index, to place them in the
        // encoders the execution status names (draws@ labels).
        std::string sequence;
        uint32_t runs = 0;
        for (uint32_t i = 0; i < 8192; ++i) {
          const DrawPairNote& note =
              draw_pair_ring_[(draw_pair_next_ + i) % 8192];
          if (note.submission != faulted_submission) {
            continue;
          }
          if (++runs > 400) {
            sequence += " ...";
            break;
          }
          sequence += fmt::format(" @{}:{:08X}/{:08X}:{}x{}", note.first_draw,
                                  uint32_t(note.vs), uint32_t(note.ps),
                                  note.prim, note.count);
        }
        if (!sequence.empty()) {
          XELOGE("  draw sequence:{}", sequence);
        }
        std::string rects;
        for (uint32_t i = 0; i < 256; ++i) {
          const RectDrawNote& note = rect_draw_ring_[(rect_draw_next_ + i) % 256];
          if (note.submission != faulted_submission) {
            continue;
          }
          rects += fmt::format(" @{}:ps={:08X} pso={} n={} fmt={}/{}", note.draw,
                               uint32_t(note.ps), note.pipeline,
                               note.index_count, note.color_format,
                               note.depth_format);
        }
        if (!rects.empty()) {
          XELOGE("  rect draws:{}", rects);
        }
      }
      if (s_cb_errors > 32) {
        XELOGE("Metal GPU FAULT: {} total this session", s_cb_errors);
      }
    }
    // AUTO-RECOVERY: error code 4 (access revoked) LATCHES — recreate the
    // queue (GPU thread; the provider/presenter aren't touched from the
    // completion-handler thread). Throttled against fault storms.
    if (command_buffer.error && command_buffer.error.code == 4) {
      static uint32_t s_last_recovery_swap = 0;
      if (swap_count_ - s_last_recovery_swap > 120 ||
          s_last_recovery_swap == 0) {
        s_last_recovery_swap = swap_count_;
        auto* provider = static_cast<xe::ui::metal::MetalProvider*>(
            graphics_system_->provider());
        if (provider && provider->RecreateQueue()) {
          if (auto* presenter = static_cast<xe::ui::metal::MetalPresenter*>(
                  graphics_system_->presenter())) {
            presenter->SetCommandQueue(provider->command_queue());
          }
          // Epoch bump defines episode membership: everything that failed
          // before this recreate belongs to the episode now closing.
          // Close the episode for the epoch being retired, then advance.
          // Late callbacks carrying the OLD epoch still resolve correctly
          // because membership keys on the submission's own epoch.
          MarkFaultEpochClosed(fault_episodes_.epoch());
          fault_episodes_.BumpEpoch();
          XELOGE(
              "Metal GPU FAULT: queue revoked -> RECREATED (swap#{}, "
              "epoch={}); display should resume",
              swap_count_, fault_episodes_.epoch());
        }
      }
    }
  }
}


bool MetalCommandProcessor::ArenaAllocate(uint32_t size, uint32_t alignment,
                                          MetalUploadAllocation* out) {
  if (!upload_arena_) {
    return false;
  }
  if (upload_arena_->Allocate(size, alignment, out)) {
    return true;
  }
  // Ring full. Reclaim first runs only at completion pumps, so through a long
  // run of draws the regions of submissions the GPU already finished still
  // count as live: reclaim them now (pure bookkeeping, safe mid-draw).
  upload_arena_->Reclaim(completed_submission_.load(std::memory_order_acquire));
  if (upload_arena_->Allocate(size, alignment, out)) {
    return true;
  }
  // Then wait for committed submissions, oldest first, until the space is
  // free. Before this, every caller skipped its draw on a full ring: GTA IV
  // dropped up to 900k draws a run once the GPU thread ran far enough ahead.
  // The open submission is never waited for (submission_counter_ is the last
  // committed one); if it alone fills the ring the draw still fails.
  while (completed_submission_.load(std::memory_order_acquire) <
         submission_counter_) {
    const uint64_t next =
        completed_submission_.load(std::memory_order_acquire) + 1;
    if (!SeamTimedDirectWait(metal::SeamDirectWait::kArenaReclaim, next)) {
      break;
    }
    upload_arena_->Reclaim(
        completed_submission_.load(std::memory_order_acquire));
    if (upload_arena_->Allocate(size, alignment, out)) {
      return true;
    }
  }
  return false;
}

void MetalCommandProcessor::PumpCompletedActions() {
  // GPU-thread only: completion_actions_ isn't synchronized; only the
  // published counter crosses threads.
  DrainFaultedCommandBuffers();
  uint64_t completed = completed_submission_.load(std::memory_order_acquire);
  while (!completion_actions_.empty() &&
         completion_actions_.front().first <= completed) {
    auto action = std::move(completion_actions_.front().second);
    completion_actions_.pop_front();
    action();
  }
  // Query slots are submission-gated the same way: a visibility counter is
  // only readable once the command buffer that wrote it has completed.
  PumpQueryResolves();
}

void MetalCommandProcessor::ClearCaches() {
  CommandProcessor::ClearCaches();
  // Latch only. The request arrives through GraphicsSystem::ClearCaches ->
  // CallInThread (F5 / GPU menu) or from a trace player rewinding to an
  // earlier command, so it can land mid-encoder with submissions in flight.
  // Releasing here would free resources the GPU is still reading. D3D12 makes
  // the same choice for the same reason.
  cache_clear_requested_ = true;
}

void MetalCommandProcessor::ExecuteDeferredCacheClear(bool publication_failed) {
  // No-request hot path: a single predictable branch. No commit, no wait, no
  // allocation for a title that never requests a clear.
  if (!cache_clear_requested_) {
    return;
  }
  // At most three passes -- quiesce, publish, execute. Each pass satisfies at
  // most one outstanding precondition; anything still unsatisfied leaves the
  // request LATCHED for the next boundary rather than dropping it or
  // releasing early.
  for (int pass = 0; pass < 3; ++pass) {
    metal::CacheClearAdmissionInputs in{};
    in.request_latched = cache_clear_requested_;
    in.encoder_open = frame_open_;
    in.has_unsubmitted_work = frame_command_buffer_ != nullptr;
    in.last_submitted_submission = submission_counter_;
    in.completed_submission =
        completed_submission_.load(std::memory_order_acquire);
    in.has_pending_producers =
        !pending_writebacks_.empty() || !pending_memexports_.empty();
    in.publication_failed = publication_failed;
    in.can_end_submission = true;
    in.can_publish_pending = true;
    switch (metal::DecideCacheClearAdmission(in)) {
      case metal::CacheClearAdmission::kEndSubmissionFirst:
        // Steps 1-3: end the encoder, commit, await every submission, and pump
        // completion actions so submission-gated retirement finishes before
        // anything is released. At the swap boundary the frame's own
        // EndFrameEncoderAndWait has already done this, so this is a no-op
        // there; it is what makes the routine safe from any other boundary.
        EndFrameEncoderAndWait(metal::SeamBoundaryReason::kCacheClear);
        // EndFrameEncoderAndWait waits only for a buffer it ended itself. An
        // async submission committed earlier (the swap's own frontbuffer
        // resolve) can still be running, and the admission check then asked
        // for this same step on every pass: Tiger Woods 14 and Silent Hill:
        // Homecoming kept the clear latched on nearly every swap.
        if (completed_submission_.load(std::memory_order_acquire) <
                submission_counter_ &&
            WaitForSubmission(submission_counter_, 4000, nullptr)) {
          PumpCompletedActions();
        }
        continue;
      case metal::CacheClearAdmission::kPublishPendingFirst: {
        // Step 4: completing a submission makes a drain POSSIBLE without
        // performing it. A queued memexport or render-target writeback is
        // guest-visible data that has not yet reached RAM -- authoritative
        // state under the cross-writer authority contract, not derived cache
        // content -- so it must land before anything is released. Same
        // full-domain publication the swap performs, through the same
        // chronological authority executor.
        metal::GuestRangeSet publication_domain;
        publication_domain.Add(metal::GuestRange::FromBaseLength(
            0, static_cast<uint32_t>(metal::GuestRange::kGuestPhysicalSize)));
        if (!ResolveRamConsumerDependencies(metal::ConsumerKind::kHostCpuRead,
                                            publication_domain)) {
          // Fail closed: keep the pending set intact and the request latched.
          publication_failed = true;
        }
        continue;
      }
      case metal::CacheClearAdmission::kExecute:
        // Step 5: every precondition holds -- encoder closed, every submission
        // complete, completion actions pumped, and all GPU-produced guest data
        // published to RAM. Only now may anything be released.
        if (!ReleaseCachesForClear()) {
          // A precondition failed and nothing was released, so the request is
          // NOT satisfied: leave it latched and do not count it.
          return;
        }
        // A GUEST logical report open across this clear (BEGIN seen, END not
        // yet) is the one ZPD state a clear could strand: the pool and its
        // in-flight resolves are retained, but the report must still retire
        // afterwards. Record only handles actually observed in that state --
        // never a merely in-flight resolve, which the boundary has already
        // drained -- so PumpQueryResolves can report the matching retirement.
        // Ordinary titles never populate this set.
        if (zpd_active_segment_.logical_active &&
            zpd_active_segment_.report_handle != kInvalidReportHandle) {
          zpd_handles_spanning_clear_.insert(zpd_active_segment_.report_handle);
          XELOGI("MetalZPD: report handle={} spans cache clear (swap #{})",
                 zpd_active_segment_.report_handle, swap_count_);
        }
        // Step 6: the request is satisfied. Consume the latch and publish the
        // completed clear (release, so the release work above is visible to
        // whichever thread reads the count).
        cache_clear_requested_ = false;
        {
          const uint32_t executed =
              cache_clears_executed_.fetch_add(1, std::memory_order_release) +
              1;
          if (executed <= 4 || (executed & 63) == 0) {
            XELOGI("MetalCommandProcessor: cache clear #{} executed at swap#{}",
                   executed, swap_count_);
          }
        }
        return;
      case metal::CacheClearAdmission::kDefer:
      case metal::CacheClearAdmission::kNoRequest:
        return;
    }
  }
  // Three passes ran out with the request still latched (a producer that the
  // publication pass leaves pending keeps asking for another publish).
  static uint32_t s_unsatisfied_logs = 0;
  if (s_unsatisfied_logs++ < 4 || (s_unsatisfied_logs & 255) == 0) {
    XELOGW("MetalCommandProcessor: cache clear still latched after 3 passes "
           "at swap#{} (writebacks {}, memexports {}, publication_failed {})",
           swap_count_, pending_writebacks_.size(), pending_memexports_.size(),
           publication_failed);
    const uint64_t completed =
        completed_submission_.load(std::memory_order_acquire);
    for (size_t i = 0; i < pending_writebacks_.size() && i < 4; ++i) {
      const PendingWriteback& wb = pending_writebacks_[i];
      XELOGW("  retained writeback {:08X}+{:X} {}x{} seq={} sub={} "
             "completed={} committed={} gpu_current={} lazy_armed={} "
             "staging={}",
             wb.guest_addr, wb.range_bytes(), wb.width, wb.height,
             wb.authority_sequence, wb.submission, completed,
             submission_counter_, wb.gpu_current ? 1 : 0,
             uint32_t(wb.lazy_armed), wb.staging ? 1 : 0);
    }
  }
}

bool MetalCommandProcessor::ReleaseCachesForClear() {
  // Step 5 of the deferred cache-clear ordering. Reached only through
  // ExecuteDeferredCacheClear's kExecute decision, which is what guarantees
  // the device is idle and every GPU-produced guest write has already reached
  // RAM. Every release below is therefore immediate rather than retired.
  //
  // DURABLE PIPELINE STORAGE IS DELIBERATELY NOT TOUCHED HERE (task 3.3f of
  // implement-metal-shader-pipeline-lifetime). The promoted cache-clearing
  // decision already retains pipelines and MSC-translated shaders by design and
  // records that shader/pipeline lifetime is not covered by it, so the on-disk
  // store follows the same rule as its in-memory counterparts. A clear releases
  // DERIVED state that can be rebuilt from guest memory; the durable store is
  // not derived from guest memory at all, and erasing it would turn a
  // cache-control request into a permanent cold start for that title — every
  // stall the census measured, paid again, with no guest-visible benefit.
  // Deleting it is a separate, separately gated behavior if it is ever wanted.
  //
  // ALL preconditions are checked FIRST, before a single object is released,
  // so a failure is reported with everything still intact rather than half way
  // through a partial release. Both of these describe submission-gated state
  // that step 3's completion pumping must already have drained at a boundary
  // where every submission has completed; a survivor of either would name
  // resources this function is about to free.
  uint32_t queued_actions = uint32_t(completion_actions_.size());
  uint32_t consumed_ranges =
      shared_memory_ ? shared_memory_->consumed_range_count() : 0;
  if (queued_actions || consumed_ranges) {
    XELOGE(
        "MetalCommandProcessor: cache clear aborted -- {} completion action(s) "
        "and {} consumed range(s) still held at a quiesced boundary; "
        "submission-gated retirement did not drain",
        queued_actions, consumed_ranges);
    assert_always();
    return false;  // nothing released; the request stays latched.
  }

  // Resource-return evidence (task 4.5). Sampled only on the clear path, so a
  // title that never requests one pays nothing. Footprint is read through the
  // shared sampler both here and after the release, so the pair is measured
  // the same way -- see the log below for what it can and cannot show.
  struct ClearResourceSample {
    uint32_t textures = 0;
    uint32_t bridges = 0;
    uint32_t snapshots = 0;
    uint32_t slots_used = 0;
    uint32_t slots_free = 0;
    uint32_t slots_stale = 0;
    double footprint_mib = 0.0;
  };
  auto sample_resources = [this]() {
    ClearResourceSample s;
    if (texture_cache_) {
      s.textures = texture_cache_->cached_texture_count();
      s.bridges = texture_cache_->resolved_bridge_count();
      s.slots_used = texture_cache_->slots_used();
      s.slots_free = texture_cache_->slots_free();
      s.slots_stale = texture_cache_->slots_stale();
    }
    if (render_target_cache_) {
      s.snapshots = render_target_cache_->resolve_snapshot_count();
    }
    s.footprint_mib = ProcessFootprintMiB();
    return s;
  };
  const ClearResourceSample before = sample_resources();

  // The order is load-bearing, not cosmetic: every step that RETIRES into the
  // legacy cache's pools must run before the step that DRAINS them.

  // 1. The shared TextureCache subclass FIRST: it retires its binding slots
  //    and views into the LEGACY cache's pools.
  if (shared_texture_cache_) {
    shared_texture_cache_->ClearCache();
  }
  // 2. Classify the resolve-snapshot bridges and release the derived ones
  //    (current-generation RAM-backed color: the clear published their
  //    writebacks in step 4, so guest RAM holds THIS generation's content and
  //    their serve path already reads it).
  //    This also retires into the legacy pools, so it precedes the drain.
  //    Bridges that are !generation_ram_backed (this content generation was
  //    never written to guest RAM, so the snapshot is the only copy) or
  //    is_depth (served from the snapshot regardless of RAM) are retained.
  std::vector<std::pair<uint32_t, void*>> released_bridges;
  if (texture_cache_) {
    texture_cache_->ReleaseDerivedResolveBridges(&released_bridges);
  }
  // 3. Release exactly the snapshot textures those bridges named, plus the
  //    command-processor-owned tip textures and per-base resolve metadata for
  //    the same bases. Nothing else's snapshot is touched.
  uint32_t released_snapshots = 0;
  std::vector<uint32_t> released_snapshot_bases;
  if (render_target_cache_ && !released_bridges.empty()) {
    released_snapshots = render_target_cache_->ReleaseResolveSnapshotsForBases(
        released_bridges, &released_snapshot_bases);
  }
  // Per-base state is keyed off what was ACTUALLY released, never off what was
  // requested. A skipped identity mismatch means a newer snapshot generation
  // lives at that base, and its tip texture, RAM colour layout, snapshot
  // generation, and held writeback content belong to that generation -- they
  // must survive whole, exactly like the snapshot itself.
  for (uint32_t base : released_snapshot_bases) {
    auto tip_it = tip_view_textures_.find(base);
    if (tip_it != tip_view_textures_.end()) {
      if (tip_it->second) {
        id<MTLTexture> released =
            (__bridge_transfer id<MTLTexture>)tip_it->second;
        (void)released;
      }
      tip_view_textures_.erase(tip_it);
    }
    ram_color_layouts_.erase(base);
    resolve_snapshot_generation_.erase(base);
    held_writeback_content_.erase(base);
  }
  // 4. The legacy cache DRAIN: cached textures, their descriptors, the slot
  //    pools, and both retire lists -- including everything steps 1 and 2 just
  //    retired into them.
  if (texture_cache_) {
    texture_cache_->ClearCache();
  }
  // 5. Render targets: drops derived state keyed by render-target identity and
  //    drains deferred releases, then the shared clear keeps every target still
  //    owning EDRAM data. Canonical EDRAM is untouched.
  if (render_target_cache_) {
    render_target_cache_->ClearCache();
  }
  // 6. Shared memory. The consumed-range precondition was verified at the top,
  //    before anything was released; re-check here only to catch a release
  //    path above that somehow recorded a new hazard range.
  if (shared_memory_) {
    uint32_t consumed_now = shared_memory_->consumed_range_count();
    if (consumed_now) {
      XELOGE(
          "MetalCommandProcessor: {} consumed range(s) appeared DURING the "
          "cache-clear release -- a release path is recording hazard state",
          consumed_now);
      assert_always();
    }
    shared_memory_->ClearCache();
  }
  // 7. Metal-owned transient pools with no shared equivalent. The arena reset
  //    is a hard ring reset -- documented as safe only when nothing is in
  //    flight, which is exactly what this boundary proves. It is unconditional:
  //    the S7 arena-reset bisect switch governs per-frame reclamation policy,
  //    not whether a cache clear releases the pool.
  if (upload_arena_) {
    upload_arena_->Reset();
    ResetConstantAllocCache();
  }
  for (auto& pair : dummy_depth_textures_) {
    if (pair.second) {
      id<MTLTexture> released = (__bridge_transfer id<MTLTexture>)pair.second;
      (void)released;
    }
  }
  dummy_depth_textures_.clear();

  // NOT released, and each for a stated reason:
  //   - pipeline_cache_ (pipeline states + MSC-translated shaders): the D3D12
  //     contract retains what live pipelines reference; destroying them would
  //     make this a translation-layer reset and risk post-clear draw skips.
  //   - sampler_states_/sampler_slot_cache_ and depth_stencil_states_:
  //     immutable state objects of the same class as pipelines.
  //   - the ZPD visibility pool, zpd_resolves_in_flight_, and the active
  //     segment: D3D12's clear does not touch its query pool either, and a
  //     logical report can span the request.
  //   - canonical EDRAM and EDRAM-owning render targets: authoritative guest
  //     state, retained by the shared clear's own rule.

  // Retire-list consistency: nothing may remain queued against a submission
  // whose resources were just released. Completion actions are pumped by step
  // 3 at a boundary where every submission has completed, so this must already
  // be empty -- verify rather than assume, since a survivor would run against
  // caches that no longer hold what it expects.
  // Re-check: nothing above may have enqueued new submission-gated work.
  if (!completion_actions_.empty()) {
    XELOGE(
        "MetalCommandProcessor: cache clear ENQUEUED {} completion action(s) "
        "while releasing -- a release path is retiring against a submission "
        "that will never be revisited",
        uint32_t(completion_actions_.size()));
    assert_always();
  }
  // Every retained bridge must satisfy the documented retention invariant.
  if (texture_cache_ && !texture_cache_->retained_bridges_are_authoritative()) {
    XELOGE(
        "MetalCommandProcessor: cache clear retained a current-generation "
        "RAM-backed color resolve bridge (generation_ram_backed) -- derived "
        "state was classified as authoritative");
    assert_always();
  }
  // One machine-parsable before->after line per executed clear. The ENUMERABLE
  // cache counters are the evidence that derived state was actually returned:
  // they are exact, owned by this backend, and bounded by construction.
  //
  // footprint_mib is reported for completeness and is deliberately NOT an
  // acceptance criterion. Releasing a Metal object returns it to the driver's
  // and the allocator's pools, which need not shrink the process's physical
  // footprint at that instant or ever; a flat or rising number here is not
  // evidence that a cache retained anything, and a falling one would not prove
  // it released everything. What the counters prove is cache-level return to
  // baseline; what footprint cannot prove is either direction of that claim.
  const ClearResourceSample after = sample_resources();
  XELOGI(
      "MetalCacheClearStats swap={} textures={}->{} "
      "bridges={}->{}(released={},retained={}) "
      "snapshots={}->{}(released={}) slots_used={}->{} slots_free={}->{} "
      "slots_stale={}->{} slots_capacity={} footprint_mib={:.2f}->{:.2f}",
      swap_count_, before.textures, after.textures, before.bridges,
      after.bridges, uint32_t(released_bridges.size()), after.bridges,
      before.snapshots, after.snapshots, released_snapshots, before.slots_used,
      after.slots_used, before.slots_free, after.slots_free,
      before.slots_stale, after.slots_stale,
      texture_cache_ ? texture_cache_->slots_capacity() : 0,
      before.footprint_mib, after.footprint_mib);
  return true;
}

void MetalCommandProcessor::ResetDerivedReplayState() {
  // Quiescent replay-boundary derived-state retirement
  // (fix-metal-trace-replay-state-reset tasks 2.1-2.3). Invoked ONLY from
  // TracePlayer's frame-initial playback entry -- immediately BEFORE the
  // trace's kMemoryRead / kEdramSnapshot commands re-deliver authoritative
  // guest RAM + EDRAM -- and from conformance harnesses via the same public
  // method. ALL-or-nothing with NO live retention rules: under replay
  // restoration the cache clear's "the snapshot is the only copy of
  // guest-visible content" retention is exactly inverted (restored RAM/EDRAM
  // is about to become the only authority), so every derived carrier dies:
  //   C1 resolve-snapshot textures        (render-target cache)
  //   C2 resolved-target bridge registry  (texture cache)
  //   C3 descriptor/view-heap slot state  (texture cache drain/rebind-null)
  //   C4 per-base resolve metadata        (this class -- incl. the
  //      held_writeback_content_ hold-last-value guard, a genuine cross-loop
  //      content carrier)
  //   C5 RT-pool texel lineage            (render-target cache, STRONGER than
  //      the shared ClearCache: ownership is re-seeded by the imminent
  //      restore)
  // plus the shared texture cache and shared memory for uniformity with the
  // deferred clear's release order. Canonical EDRAM, pipelines/shaders,
  // sampler/depth-stencil states, and the ZPD pool are retained for the same
  // stated reasons as ReleaseCachesForClear.

  // Live-path guard (task 2.2): replay/test context must have been declared
  // (TracePlayer does so on this thread before any playback command; a
  // harness must call SetTracePlaybackContext()). The live frame path never
  // does either, so a trip here is a wiring bug -- fail closed, retire
  // nothing, and leave live behavior untouched.
  if (!trace_playback_context()) {
    XELOGE(
        "MetalCommandProcessor: ResetDerivedReplayState invoked OUTSIDE "
        "trace-playback/test context -- live-path invocation is forbidden; "
        "nothing was retired");
    assert_always();
    return;
  }

  // Defensive quiesce: a strict no-op at the sanctioned boundary (the
  // previous loop's swap already ended the frame encoder, awaited every
  // submission, and pumped completion actions; the first playback starts
  // from process-initial state with nothing open). Kept so the seam is safe
  // from any future call site at zero cost when already quiesced.
  EndFrameEncoderAndWait(metal::SeamBoundaryReason::kReplayReset);
  PumpCompletedActions();

  // Quiescence assert (task 2.1): the SAME inputs the deferred cache-clear
  // admission predicate decides on, but demanded to ALREADY hold --
  // can_end_submission/can_publish_pending are false because this seam cures
  // nothing: a violated invariant means the replay-boundary contract is
  // broken, and retiring would release resources in-flight work can touch.
  metal::CacheClearAdmissionInputs in{};
  in.request_latched = true;  // Value-form reuse: evaluate the preconditions.
  in.encoder_open = frame_open_;
  in.has_unsubmitted_work = frame_command_buffer_ != nullptr;
  in.last_submitted_submission = submission_counter_;
  in.completed_submission =
      completed_submission_.load(std::memory_order_acquire);
  in.has_pending_producers =
      !pending_writebacks_.empty() || !pending_memexports_.empty();
  in.publication_failed = false;
  in.can_end_submission = false;
  in.can_publish_pending = false;
  uint32_t queued_actions = uint32_t(completion_actions_.size());
  uint32_t consumed_ranges =
      shared_memory_ ? shared_memory_->consumed_range_count() : 0;
  if (metal::DecideCacheClearAdmission(in) !=
          metal::CacheClearAdmission::kExecute ||
      queued_actions || consumed_ranges) {
    XELOGE(
        "MetalCommandProcessor: replay-reset boundary NOT quiescent "
        "(encoder_open={} unsubmitted_work={} submitted={} completed={} "
        "pending_producers={} completion_actions={} consumed_ranges={}) -- "
        "fail closed, NOTHING retired; this loop replays against stale "
        "derived state and any determinism gate on it must fail",
        in.encoder_open, in.has_unsubmitted_work,
        in.last_submitted_submission, in.completed_submission,
        in.has_pending_producers, queued_actions, consumed_ranges);
    assert_always();
    return;
  }

  const uint32_t bridges_before =
      texture_cache_ ? texture_cache_->resolved_bridge_count() : 0;
  const uint32_t textures_before =
      texture_cache_ ? texture_cache_->cached_texture_count() : 0;
  const uint32_t snapshots_before =
      render_target_cache_ ? render_target_cache_->resolve_snapshot_count()
                           : 0;

  // The order is the deferred clear's, for the same load-bearing reason:
  // every step that RETIRES into the legacy texture cache's pools must run
  // before the step that DRAINS them.
  // 1. Shared TextureCache subclass first (retires its binding slots/views
  //    into the legacy pools).
  if (shared_texture_cache_) {
    shared_texture_cache_->ClearCache();
  }
  // 2. C2: EVERY bridge registration -- no classification, no retention.
  if (texture_cache_) {
    texture_cache_->RetireAllResolvedTargets();
  }
  // 3. C1: EVERY resolve snapshot texture, color and depth alike.
  uint32_t snapshots_released =
      render_target_cache_ ? render_target_cache_->ReleaseAllResolveSnapshots()
                           : 0;
  // 4. C4: per-base resolve metadata for ALL bases (the clear erases only
  //    released bases; here every generation is about to be superseded by
  //    the restore). held_writeback_content_ is the one genuine content
  //    carrier -- loop N-1 words re-injected into loop N's writebacks.
  for (auto& tip_pair : tip_view_textures_) {
    if (tip_pair.second) {
      id<MTLTexture> released =
          (__bridge_transfer id<MTLTexture>)tip_pair.second;
      (void)released;
    }
  }
  tip_view_textures_.clear();
  ram_color_layouts_.clear();
  resolve_snapshot_generation_.clear();
  held_writeback_content_.clear();
  // 5. C3 drain: frees cached textures and everything steps 1-2 retired,
  //    returning every freed view-heap descriptor to the null texture.
  if (texture_cache_) {
    texture_cache_->ClearCache();
  }
  // 6. C5: the RT pool, stronger than the shared ClearCache -- all pool
  //    textures (incl. MSAA companions), presentable target, d2c lineage,
  //    deferred releases. Ownership is re-seeded by the imminent restore.
  if (render_target_cache_) {
    render_target_cache_->ResetForReplayRestore();
  }
  // 7. Shared memory + Metal-owned transients, mirroring the clear's tail.
  if (shared_memory_) {
    shared_memory_->ClearCache();
  }
  if (upload_arena_) {
    upload_arena_->Reset();
    ResetConstantAllocCache();
  }
  for (auto& pair : dummy_depth_textures_) {
    if (pair.second) {
      id<MTLTexture> released = (__bridge_transfer id<MTLTexture>)pair.second;
      (void)released;
    }
  }
  dummy_depth_textures_.clear();

  replay_resets_executed_.fetch_add(1, std::memory_order_release);
  XELOGI(
      "MetalReplayResetStats swap={} bridges_retired={} textures_released={} "
      "snapshots_released={}/{} resets_executed={}",
      swap_count_, bridges_before, textures_before, snapshots_released,
      snapshots_before,
      replay_resets_executed_.load(std::memory_order_relaxed));
}

void MetalCommandProcessor::EnsureZPDQueryResources() {
  if (GetZPDMode() == ZPDMode::kFake) {
    return;
  }
  auto* provider = static_cast<xe::ui::metal::MetalProvider*>(
      graphics_system_->provider());
  if (!provider || !provider->device()) {
    return;
  }
  zpd_visibility_pool_.EnsureInitialized(provider->device(),
                                         kZPDQueryPoolCapacity);
}

void MetalCommandProcessor::ShutdownZPDQueryResources() {
  zpd_resolves_in_flight_.clear();
  zpd_handles_spanning_clear_.clear();
  zpd_query_open_ = false;
  encoder_has_zpd_visibility_ = false;
  zpd_visibility_pool_.Shutdown();
}

bool MetalCommandProcessor::IsZPDQueryPoolReady() const {
  return zpd_visibility_pool_.is_initialized();
}

bool MetalCommandProcessor::ZPDSegmentPending() const {
  return GetZPDMode() != ZPDMode::kFake && !zpd_force_fake_fallback_ &&
         zpd_active_segment_.logical_active &&
         zpd_active_segment_.segment_pending_begin;
}

bool MetalCommandProcessor::CanOpenZPDQuery() const {
  // Only "a render encoder exists". Deliberately NOT "and it carries the
  // visibility buffer": the shared OpenQuerySegment tests this BEFORE calling
  // EnsureZPDQueryResources, so requiring the buffer here would stop the pool
  // from ever being created, and would also skip the fake-fallback latch that
  // a failed pool creation is supposed to trigger. Whether this particular
  // encoder can carry a query is decided in OpenZPDQuery, which defers.
  return frame_open_ && frame_render_encoder_ != nullptr;
}

CommandProcessor::QueryOpenResult MetalCommandProcessor::OpenZPDQuery(
    ReportHandle report_handle, bool can_close_submission) {
  // Drain first, so the admission decision sees slots freed by already
  // completed submissions rather than declaring a false exhaustion.
  if (!zpd_visibility_pool_.has_free_indices()) {
    PumpQueryResolves();
  }

  ZPDMode mode = GetZPDMode();
  ZPDQueryAdmissionInputs admission;
  admission.pool_ready = zpd_visibility_pool_.is_initialized();
  admission.query_already_open = zpd_query_open_;
  admission.encoder_can_carry_query =
      CanOpenZPDQuery() && encoder_has_zpd_visibility_;
  admission.has_free_slot = zpd_visibility_pool_.has_free_indices();
  admission.fast_mode = mode == ZPDMode::kFast || mode == ZPDMode::kFastAlt;
  admission.has_pending_resolve = !zpd_resolves_in_flight_.empty();
  admission.oldest_pending_submission =
      admission.has_pending_resolve ? zpd_resolves_in_flight_.front().submission
                                    : 0;
  admission.current_encoding_submission = CurrentEncodingSubmission();
  admission.can_close_submission = can_close_submission;

  const ZPDQueryAdmission admission_decision =
      DecideZPDQueryAdmission(admission);
  if (metal::GetMetalEnvFlags().zpd_trace) {
    XELOGI(
        "MetalZPDTrace open draw={} handle={} decision={} encoder_open={} "
        "encoder_has_vis={} free_slot={} already_open={}",
        trace_draw_index_, report_handle, uint32_t(admission_decision),
        frame_open_ && frame_render_encoder_ != nullptr,
        encoder_has_zpd_visibility_, admission.has_free_slot,
        zpd_query_open_);
  }
  switch (admission_decision) {
    case ZPDQueryAdmission::kAcquire:
      break;
    case ZPDQueryAdmission::kDefer:
      return QueryOpenResult::kDeferred;
    case ZPDQueryAdmission::kDeferAfterClosingSubmission:
      EndFrameEncoder(metal::SeamBoundaryReason::kQueryAdmission);
      return QueryOpenResult::kDeferred;
    case ZPDQueryAdmission::kPoolExhausted:
      return QueryOpenResult::kPoolExhausted;
    case ZPDQueryAdmission::kFailed:
      return QueryOpenResult::kFailed;
    case ZPDQueryAdmission::kWaitForOldestResolve:
      if (!SeamTimedDirectWait(metal::SeamDirectWait::kZpdAdmission,
                               admission.oldest_pending_submission)) {
        return QueryOpenResult::kFailed;
      }
      PumpQueryResolves();
      if (!zpd_visibility_pool_.has_free_indices()) {
        return QueryOpenResult::kPoolExhausted;
      }
      break;
  }

  uint32_t index = 0;
  uint32_t generation = 0;
  size_t offset = 0;
  if (!zpd_visibility_pool_.Acquire(index, generation, offset)) {
    return QueryOpenResult::kFailed;
  }
  // Through the stream: the draws before it may still be recording.
  encode_stream_->SetVisibilityResultMode(MTLVisibilityResultModeCounting,
                                          offset);
  zpd_active_index_ = index;
  zpd_active_generation_ = generation;
  zpd_active_offset_ = offset;
  zpd_query_open_ = true;
  return QueryOpenResult::kOpened;
}

bool MetalCommandProcessor::RetireActiveZPDQuery(ReportHandle report_handle,
                                                 uint64_t* out_submission) {
  if (metal::GetMetalEnvFlags().zpd_trace) {
    XELOGI("MetalZPDTrace retire draw={} handle={} query_open={} frame_open={} "
           "encoder_has_vis={} slot={}",
           trace_draw_index_, report_handle, zpd_query_open_, frame_open_,
           encoder_has_zpd_visibility_, zpd_active_index_);
  }
  if (!zpd_query_open_) {
    return false;
  }
  // If the encoder already ended, counting stopped with it and there is
  // nothing to disable -- but the slot still has a pending GPU write, so it
  // must be queued either way.
  //
  // Disable at the segment's own offset. The offset passed with Disabled is
  // still used by the pass, and a pass resets every offset it uses, so offset
  // 0 here would wipe pool slot 0 before its owner's count is read, and that
  // report would resolve as fully occluded.
  if (frame_open_ && frame_render_encoder_ && encoder_has_zpd_visibility_) {
    encode_stream_->SetVisibilityResultMode(MTLVisibilityResultModeDisabled,
                                            zpd_active_offset_);
  }

  MetalZPDResolve resolve;
  // The command buffer being encoded now is the one that will write this slot.
  resolve.submission = CurrentEncodingSubmission();
  resolve.index = zpd_active_index_;
  resolve.generation = zpd_active_generation_;
  resolve.report_handle = report_handle;
  zpd_resolves_in_flight_.push_back(resolve);
  if (out_submission) {
    *out_submission = resolve.submission;
  }
  zpd_query_open_ = false;
  return true;
}

bool MetalCommandProcessor::CloseZPDQuery(ReportHandle report_handle,
                                          uint64_t& out_submission) {
  return RetireActiveZPDQuery(report_handle, &out_submission);
}

bool MetalCommandProcessor::DiscardZPDQuery() {
  // kInvalidReportHandle: the slot is reclaimed on completion but its count is
  // attributed to nothing.
  return RetireActiveZPDQuery(kInvalidReportHandle, nullptr);
}

void MetalCommandProcessor::PumpQueryResolves() {
  if (!zpd_visibility_pool_.is_initialized()) {
    return;
  }
  uint64_t completed = completed_submission_.load(std::memory_order_acquire);
  while (!zpd_resolves_in_flight_.empty() &&
         zpd_resolves_in_flight_.front().submission <= completed) {
    MetalZPDResolve resolve = zpd_resolves_in_flight_.front();
    zpd_resolves_in_flight_.pop_front();
    if (!zpd_visibility_pool_.IsGenerationCurrent(resolve.index,
                                                  resolve.generation)) {
      // The slot was recycled out from under this resolve; attributing it now
      // would corrupt whichever report owns the slot.
      continue;
    }
    // A faulted submission still publishes as completed while its GPU work
    // never ran. The slot was zeroed at acquire, so such a report reads 0
    // rather than stale content.
    uint64_t raw_samples = zpd_visibility_pool_.Read(resolve.index);
    zpd_visibility_pool_.Release(resolve.index, resolve.generation);
    if (resolve.report_handle != kInvalidReportHandle) {
      XELOGD("MetalZPD: resolved handle={} slot={} submission={} samples={}",
             resolve.report_handle, resolve.index, resolve.submission,
             raw_samples);
      OnZPDQueryResolved(resolve.report_handle, raw_samples);
      // Cache-clear span observability. The set is empty for every title that
      // never spans a clear, so an ordinary resolve pays one branch.
      if (!zpd_handles_spanning_clear_.empty()) {
        auto spanning = zpd_handles_spanning_clear_.find(resolve.report_handle);
        if (spanning != zpd_handles_spanning_clear_.end() &&
            logical_zpd_reports_.find(resolve.report_handle) ==
                logical_zpd_reports_.end()) {
          // The report that was live across a clear has now completed the
          // shared retirement path (accumulated, committed, and erased) rather
          // than being stranded by the release.
          XELOGI("MetalZPD: clear-spanning report handle={} retired",
                 resolve.report_handle);
          zpd_handles_spanning_clear_.erase(spanning);
        }
      }
    }
  }
}

bool MetalCommandProcessor::AwaitQueryResolve(ReportHandle report_handle,
                                              uint64_t wait_for_submission) {
  if (GetZPDMode() == ZPDMode::kFake) {
    return false;
  }
  PumpQueryResolves();

  auto report = logical_zpd_reports_.find(report_handle);
  if (report == logical_zpd_reports_.end()) {
    return true;
  }
  if (report->second.pending_segments == 0 && report->second.ended) {
    return true;
  }
  if (!wait_for_submission) {
    return false;
  }

  if (wait_for_submission >= CurrentEncodingSubmission()) {
    if (!frame_command_buffer_) {
      return false;
    }
    // The segment is in the command buffer still open; commit it so it can
    // complete. Strict mode's stall backstops bound how often this happens.
    EndFrameEncoder(metal::SeamBoundaryReason::kQueryAwait);
  }
  if (wait_for_submission >
          completed_submission_.load(std::memory_order_acquire) &&
      !SeamTimedDirectWait(metal::SeamDirectWait::kQueryResolve,
                           wait_for_submission)) {
    return false;
  }
  PumpQueryResolves();

  report = logical_zpd_reports_.find(report_handle);
  return report == logical_zpd_reports_.end() ||
         (report->second.pending_segments == 0 && report->second.ended);
}

void MetalCommandProcessor::EndRenderEncoder(metal::MetalPassEndReason reason,
                                             uint32_t detail,
                                             bool resolve_touches_pass) {
  if (!frame_open_) {
    // Whoever ends a pass is about to use the frame command buffer.
    DrainUndrainedPassEnd();
    return;
  }
  if (PassCensusEnabled()) {
    pass_census_.EndPass(reason, detail, resolve_touches_pass);
  }
  // The encoder is a query-segment boundary (Metal's analogue of a Vulkan
  // render pass): close the active segment while setVisibilityResultMode can
  // still be issued. The logical report survives and reopens on the next
  // visibility-carrying encoder.
  if (zpd_query_open_) {
    CloseQuerySegment();
  }
  if (frame_encoder_deferred_) {
    encode_stream_->EndRenderPass();
    frame_render_encoder_ = nullptr;
    frame_encoder_deferred_ = false;
    frame_open_ = false;
    encoder_has_zpd_visibility_ = false;
    // BeginFrameEncoder ending the pass for the next one: that pass's begin
    // is recorded behind this end, so no wait (its guard drains if it is not).
    // Every other end hands the command buffer to the command processor.
    if (ending_for_next_pass_) {
      encode_stream_->Commit();
      pass_end_undrained_ = true;
    } else {
      encode_stream_->Drain();
    }
    return;
  }
  if (encode_stream_) {
    // Every recorded op of this encoder is replayed before it ends.
    encode_stream_->SetEncoder(nil);
    encode_stream_->Drain();
  }
  id<MTLRenderCommandEncoder> encoder =
      (__bridge_transfer id<MTLRenderCommandEncoder>)frame_render_encoder_;
  frame_render_encoder_ = nullptr;
  frame_open_ = false;
  encoder_has_zpd_visibility_ = false;
  [encoder endEncoding];
}

bool MetalCommandProcessor::DeferredPassLifecycle() const {
  // Render pass begin/end on the encoder thread: discrete AMD only by default.
  // Needs the encoder thread, and no per-encoder residency sweep (it runs on
  // the encoder object at creation). Apple GPUs (residency set) keep pass
  // begin/end on the command processor: there it measured no gain (M1 Max
  // Mafia II 81.4 vs 81.3) and Judgment's command buffers failed with
  // IOGPUCommandQueueErrorDomain 256 "Internal Error" every run on the M1 Max
  // (35-55 faults a route, ~20% of draws lost), 0 with it off.
  // XE_METAL_ENCODE_PASSES=0 keeps it off everywhere, =1 also enables it on
  // Apple GPUs.
  static const int s_mode = [] {
    const char* v = std::getenv("XE_METAL_ENCODE_PASSES");
    if (v && !v[1] && (v[0] == '0' || v[0] == '1')) {
      return v[0] - '0';
    }
    return -1;
  }();
  if (!s_mode || !encode_stream_ || !encode_stream_->deferred()) {
    return false;
  }
  if (residency_set_) {
    return s_mode == 1;
  }
  auto* provider =
      static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider());
  return provider && !ResidentSweepEnabled(
                         (__bridge id<MTLDevice>)provider->device());
}

void MetalCommandProcessor::DrainUndrainedPassEnd() {
  if (!pass_end_undrained_) {
    return;
  }
  pass_end_undrained_ = false;
  encode_stream_->Drain();
}

bool MetalCommandProcessor::SeamTimingEnabled() {
  // Exact-1 opt-in, warn-once fail-closed, per the house flag contract. An
  // enabled run is an ATTRIBUTION condition (clock reads per boundary), never
  // comparable to the pinned performance baselines.
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_SEAM_TIMING");
    if (!value || !value[0]) {
      return false;
    }
    if (value[0] == '1' && !value[1]) {
      return true;
    }
    if (!(value[0] == '0' && !value[1])) {
      XELOGW(
          "XE_METAL_SEAM_TIMING='{}' is malformed; failing closed to off "
          "(use 0 or 1)",
          value);
    }
    return false;
  }();
  return s_enabled;
}


bool MetalCommandProcessor::SeamTimedDirectWait(metal::SeamDirectWait site,
                                                uint64_t submission) {
  ScopedPacingWaitSite pacing_site(kPacingSeamDirect);
  if (!SeamTimingEnabled()) {
    return WaitForSubmission(submission);
  }
  auto& d = seam_timing_.direct[uint32_t(site)];
  ++d.calls;
  const uint64_t t0 = SeamNowNs();
  bool did_block = false;
  bool ok = WaitForSubmission(submission, 4000, &did_block);
  d.wait.Record(SeamNowNs() - t0);
  if (did_block) {
    ++d.blocked;
  }
  if (!ok) {
    ++d.timeouts;
  }
  return ok;
}

void MetalCommandProcessor::EmitSeamTimingReport(const char* site) {
  if (!SeamTimingEnabled() || !seam_timing_.AnyActivity()) {
    return;
  }
  char reasons_buf[1536];
  char consumers_buf[2048];
  char direct_buf[512];
  seam_timing_.FormatReasons(reasons_buf, sizeof(reasons_buf));
  seam_timing_.FormatConsumers(consumers_buf, sizeof(consumers_buf));
  seam_timing_.FormatDirect(direct_buf, sizeof(direct_buf));
  XELOGI("MetalSeamTiming[{}]: reasons{} | consumers{} | direct{}", site,
         reasons_buf, consumers_buf, direct_buf);
  seam_timing_.Reset();
}

void MetalCommandProcessor::EmitNeedBasedWaitReport(const char* site) {
  const bool enabled = NeedBasedWaitsEnabled();
  // Printed even when nothing reached the corridor: "requests=0" is the honest
  // denominator of a run that never needed a consumer boundary (route-all JC2
  // serves every texture consumer GPU-ordered), and gate arms read this line as
  // the flag banner that proves which wait mode ran.
  char buf[512];
  need_wait_meter_.Format(buf, sizeof(buf), enabled);
  // The meter is NOT reset here. Seam timing resets per emission because it
  // reports rates within a window; this reports the session's engagement, which
  // a gate arm reads once from the final line -- resetting would make the last
  // line describe only the tail of the run.
  XELOGI("MetalNeedBasedWaits[{}]: {}{}", site, buf,
         enabled && !need_wait_meter_.Engaged()
             ? " ENGAGEMENT=NONE (an enabled arm that never published "
               "immediately and never took a narrow wait is invalid, not data)"
             : "");
}

void MetalCommandProcessor::EmitLifecycleReports(const char* site) {
  EmitSeamTimingReport(site);
  EmitNeedBasedWaitReport(site);
  if (PassCensusEnabled()) {
    XELOGI("{}", pass_census_.Format(site, /*window=*/false));
  }
}

void MetalCommandProcessor::EndFrameEncoder(metal::SeamBoundaryReason reason) {
  const bool seam_on = SeamTimingEnabled();
  // Clock starts at ENTRY so `close` includes EndRenderEncoder -- "encoder
  // close through commit" measured as claimed. A noop (no buffer) is counted
  // but never timed; the entry read is the only cost it pays.
  const uint64_t seam_t0 = seam_on ? SeamNowNs() : 0;
  EndRenderEncoder(metal::MetalPassEndReason::kSubmission, uint32_t(reason));
  if (!frame_command_buffer_) {
    if (seam_on) {
      // Free call: no buffer to close. Counted apart so boundary frequency is
      // never inflated by no-ops.
      ++seam_timing_.reason[uint32_t(reason)].noop_calls;
    }
    return;
  }
  uint64_t seam_close_ns = 0;   // entry through [command_buffer commit]
  uint64_t seam_wait_ns = 0;    // the actual GPU stall (see header)
  id<MTLCommandBuffer> command_buffer =
      (__bridge_transfer id<MTLCommandBuffer>)frame_command_buffer_;
  frame_command_buffer_ = nullptr;
  ++frame_commit_count_;
  draws_since_commit_ = 0;
  // S7/S8: assign this commit its submission id; the completion handler
  // publishes it and records faults (drained + logged + auto-recovered on
  // the GPU thread from PumpCompletedActions — a fault otherwise fails the
  // command buffer SILENTLY and reads on-screen as a freeze).
  uint64_t submission = ++submission_counter_;
  submission_reason_ring_[submission % 64] = uint8_t(reason);
  signal_since_commit_.store(0, std::memory_order_release);
  // Epoch AT SUBMISSION: a late callback must still join its original episode.
  //
  // CONCURRENCY INVARIANT (GPU THREAD ONLY): reading the epoch and reserving
  // its outstanding slot must not interleave with BumpEpoch()/the finalize
  // sweep, or a recreate could observe zero outstanding and finalize an epoch
  // between our read and our increment -- publishing a root that this
  // submission could still revise. Both sides are serialized by running on the
  // GPU thread: this path, and PumpCompletedActions ->
  // DrainFaultedCommandBuffers (documented GPU-thread-only) which owns every
  // epoch mutation and every finalize. The ONLY cross-thread participant is the
  // completion handler's DECREMENT, which is why the counter is atomic. If
  // submission ever moves off the GPU thread, this pair needs real
  // synchronization shared with the epoch mutations.
  AssertFaultEpochOwnership();
  const uint64_t submit_epoch = fault_episodes_.epoch();
  epoch_outstanding_[submit_epoch % kFaultEpochSlots].fetch_add(
      1, std::memory_order_release);
  // The reservation is released by the completion handler below. This guard
  // releases it if we return before that handler is attached -- today there is
  // no such path, but a future early-out would otherwise leak the reservation
  // and the epoch could NEVER finalize.
  struct ReservationGuard {
    std::atomic<uint32_t>* counter;
    ~ReservationGuard() {
      if (counter) {
        counter->fetch_sub(1, std::memory_order_release);
      }
    }
  } reservation{&epoch_outstanding_[submit_epoch % kFaultEpochSlots]};
  [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
    if (GpuBusyTimingEnabled()) {
      NoteGpuBusyInterval(cb.GPUStartTime, cb.GPUEndTime);
    }
    if (cb.status == MTLCommandBufferStatusError) {
      std::lock_guard<std::mutex> lock(fault_mutex_);
      faulted_completions_.push_back(
          FaultedCompletion{(__bridge_retained void*)cb, submission,
                            submit_epoch});
    }
    // Ordered: this epoch stops being outstanding BEFORE the submission is
    // published, so a finalize sweep can never observe published-but-still-
    // outstanding and emit a provisional root.
    epoch_outstanding_[submit_epoch % kFaultEpochSlots].fetch_sub(
        1, std::memory_order_release);
    PublishCompletedSubmission(submission);
  }];
  // Ownership of the reservation has transferred to the handler.
  reservation.counter = nullptr;
  // Stamp the upload ring: everything allocated since the previous mark is
  // owned by this submission until it completes.
  ResetConstantAllocCache();
  if (upload_arena_) {
    upload_arena_->MarkSubmission(submission);
  }
  // Discrete mirror: GPU-produced ranges back to the CPU mirror, last in
  // this submission (every producer encoder has ended).
  EncodeDiscreteMirrorReadback((__bridge void*)command_buffer, submission);
  // Side loads first: the queue runs command buffers in commit order, and
  // the frame's draws read what they loaded.
  FlushResidencySet();
  CommitSideCommandBuffer(submission, submit_epoch);
  [command_buffer commit];
  if (lazy_rearm_needed_.exchange(false, std::memory_order_acq_rel)) {
    RearmLazyPublications();
  }
  if (seam_on) {
    // `close` ends HERE, at the commit: entry -> commit, nothing after.
    seam_close_ns = SeamNowNs() - seam_t0;
  }
  // Zero-copy cost evidence, counted AT the commit: this is the submission
  // cadence, not an inference from frames or swaps.
  zero_copy_cost_.Count(metal::ZeroCopyCostCounter::kSubmissionCommits);
  // S8: NO synchronous wait — the GPU pipelines behind CPU encoding.
  // PROMOTED default (async). XE_METAL_SYNC_WAIT restores the commit+wait on
  // the ring/tags lifetime (arm-B diagnostic); XE_METAL_ASYNC=0 restores the
  // full pre-promotion sync semantics via AsyncSubmissionEnabled().
  const bool s_sync_wait =
      metal::GetMetalEnvFlags().sync_wait || !AsyncSubmissionEnabled();
  // Bisect lever: XE_METAL_SYNC_WAIT_REASONS=<hex mask of SeamBoundaryReason>
  // waits for completion only after commits for those reasons.
  static const uint32_t s_sync_wait_reasons = [] {
    const char* v = std::getenv("XE_METAL_SYNC_WAIT_REASONS");
    return v ? uint32_t(strtoul(v, nullptr, 16)) : 0u;
  }();
  if (s_sync_wait || (s_sync_wait_reasons >> uint32_t(reason)) & 1u) {
    // Counted on the branch that actually stalls, not from the mode flag: a
    // commit that returns and a commit that waits for the GPU are different
    // costs, and only the taken branch is evidence of which one happened.
    zero_copy_cost_.Count(metal::ZeroCopyCostCounter::kSyncCommitWaits);
    // Seam timing: THIS is the principal GPU wait on the default path. It is
    // recorded as its own stage precisely so it cannot be mislabeled as
    // "encoder close" wrapper time (and so the AndWait wrapper's pre-satisfied
    // WaitForSubmission cannot masquerade as the stall being free).
    const uint64_t seam_w0 = seam_on ? SeamNowNs() : 0;
    [command_buffer waitUntilCompleted];
    if (seam_on) {
      seam_wait_ns = SeamNowNs() - seam_w0;
    }
    PublishCompletedSubmission(submission);
  } else {
    // Bound the pipeline depth: cap in-flight submissions so a fast CPU
    // can't queue unbounded GPU work (memory + latency + ring pressure).
    // XE_METAL_MAX_IN_FLIGHT=<n>: the depth cap (default 16; 8 was the
    // default before 2026-10-06). Red Dead gameplay commits ~25 command
    // buffers per frame, so a cap of 8 held the command processor a third of
    // a frame ahead of the GPU and stalled it ~1.5 ms/frame in
    // WaitForSubmission while the GPU still had slack: 8 -> 16 measured
    // 24.2 -> 26.7 fps (32: 26.8, +100 MB footprint). USF4 2026-10-04 also
    // showed 10 ms/frame of depth-cap wait at a cap of 8.
    // metal_max_in_flight (cvar) sets the cap when the environment does
    // not; 0 keeps the default. metal_serialize_submissions (user switch,
    // default off) forces 1: with more than one submission in flight Rise of
    // the Tomb Raider's transient ring (CPU scratch interleaved with
    // memexport and resolve destinations, reused as soon as the guest's
    // fence says the GPU is done) produces a whole-frame colour-grading
    // flash in ~8% of gameplay seconds (xenia-mac-evidence
    // tombraider-stretch-20261025 knob census: every serializing arm 0,
    // every non-serializing arm unchanged; ~1/580 s after the 2026-10-27
    // write-commit fixes). The title no longer pins it (M1 Max 30 -> 21
    // fps); remove the switch once the root cause is fixed.
    static const uint64_t kMaxInFlightSubmissions = [] {
      const char* v = std::getenv("XE_METAL_MAX_IN_FLIGHT");
      uint64_t n = v ? strtoull(v, nullptr, 10) : 0;
      if (!n && cvars::metal_serialize_submissions) {
        n = 1;
      }
      if (!n) {
        n = cvars::metal_max_in_flight;
      }
      return n ? n : uint64_t(16);
    }();
    if (submission > kMaxInFlightSubmissions) {
      // Under XE_METAL_ASYNC the depth-cap wait is this boundary's only
      // GPU-side stall; it lands in the same gpu_wait stage, disclosed by the
      // run's environment.
      const uint64_t seam_w0 = seam_on ? SeamNowNs() : 0;
      {
        ScopedPacingWaitSite pacing_site(kPacingInFlightCap);
        WaitForSubmission(submission - kMaxInFlightSubmissions);
      }
      if (seam_on) {
        seam_wait_ns = SeamNowNs() - seam_w0;
      }
    }
  }
  // Reclamation runs once THIS submission has completed: snapshot textures
  // retired mid-frame are then no longer referenced by any in-flight draw,
  // bindless slots can recycle, the upload-ring region frees, and later
  // uploads may rewrite any shared-memory range the submission consumed.
  completion_actions_.emplace_back(submission, [this, submission]() {
    if (upload_arena_) {
      upload_arena_->Reclaim(submission);
    }
    if (render_target_cache_) {
      render_target_cache_->DrainDeferredReleases(submission);
    }
    if (shared_texture_cache_) {
      // LRU destruction gated on completed submissions; retired slots/views
      // land in texture_cache_'s pools reclaimed below/next cycle.
      shared_texture_cache_->CompletedSubmissionUpdated(submission);
    }
    if (texture_cache_) {
      texture_cache_->ReclaimStaleSlots(submission);
    }
    if (shared_memory_) {
      shared_memory_->ReleaseConsumedRanges(submission);
    }
  });
  PumpCompletedActions();
  if (seam_on) {
    // Post-completion work (completion-action bookkeeping + pump) is its own
    // named stage -- neither hidden inside `close` nor inside the wait.
    const uint64_t seam_retire_ns =
        (SeamNowNs() - seam_t0) - seam_close_ns - seam_wait_ns;
    auto& r = seam_timing_.reason[uint32_t(reason)];
    ++r.boundaries;
    r.close.Record(seam_close_ns);
    r.gpu_wait.Record(seam_wait_ns);
    r.retire.Record(seam_retire_ns);
  }
}

void MetalCommandProcessor::EndFrameEncoderAndWait(
    metal::SeamBoundaryReason reason) {
  // For sites that read GPU results on the CPU right after the commit
  // (writeback drains, guest fence waits, EDRAM/RT readbacks, shutdown):
  // full synchronous semantics.
  const bool seam_on = SeamTimingEnabled();
  bool had_buffer = frame_command_buffer_ != nullptr;
  EndFrameEncoder(reason);
  if (had_buffer) {
    // Normally pre-satisfied on the default path (the sync commit already
    // waited and published); recorded separately so a genuinely blocking
    // post-wait is visible and a satisfied one reads as ~0, not as "free
    // stall". Blocked-ness comes from WaitForSubmission's LOCKED re-check
    // (out_did_block), the only exact fact -- never from an unlocked
    // pre-check that races with completion.
    const uint64_t seam_w0 = seam_on ? SeamNowNs() : 0;
    bool did_block = false;
    ScopedPacingWaitSite pacing_site(kPacingSyncWait);
    if (WaitForSubmission(submission_counter_, 4000,
                          seam_on ? &did_block : nullptr)) {
      PumpCompletedActions();
    }
    if (seam_on) {
      auto& r = seam_timing_.reason[uint32_t(reason)];
      r.post_wait.Record(SeamNowNs() - seam_w0);
      if (did_block) {
        ++r.post_wait_blocked;
      }
    }
  }
}

Shader* MetalCommandProcessor::LoadShader(xenos::ShaderType shader_type,
                                          uint32_t guest_address,
                                          const uint32_t* host_address,
                                          uint32_t dword_count) {
  if (!pipeline_cache_) {
    return nullptr;
  }
  return pipeline_cache_->LoadShader(shader_type, host_address, dword_count);
}

// Env-configured, diagnostics-default-off (house rule): XE_METAL_AUTO_TRACE=1
// enables — EXACTLY "1"; anything else fails closed to off. Numeric tuning
// values (_SKIPS / _COOLDOWN / _MAX) must parse completely or the default is
// kept and a warning names the rejected value. Parsed once at first swap on
// the GPU thread.
static bool ParseAutoTraceUint(const char* name, uint32_t* out) {
  const char* value = std::getenv(name);
  if (!value) {
    return false;
  }
  char* end = nullptr;
  unsigned long parsed = std::strtoul(value, &end, 10);
  if (!value[0] || !end || *end || parsed > UINT32_MAX) {
    XELOGW("MetalAutoTrace: malformed {}='{}' ignored; keeping default {}",
           name, value, *out);
    return false;
  }
  *out = uint32_t(parsed);
  return true;
}

static MetalAutoTraceConfig ParseAutoTraceConfigFromEnv() {
  MetalAutoTraceConfig config;
  const char* enabled = std::getenv("XE_METAL_AUTO_TRACE");
  if (enabled && enabled[0]) {
    if (std::strcmp(enabled, "1") == 0) {
      config.enabled = true;
    } else if (std::strcmp(enabled, "0") != 0) {
      XELOGW(
          "MetalAutoTrace: malformed XE_METAL_AUTO_TRACE='{}' fails closed "
          "(off); use 1 to enable",
          enabled);
    }
  }
  ParseAutoTraceUint("XE_METAL_AUTO_TRACE_SKIPS", &config.skip_threshold);
  ParseAutoTraceUint("XE_METAL_AUTO_TRACE_COOLDOWN", &config.cooldown_frames);
  ParseAutoTraceUint("XE_METAL_AUTO_TRACE_MAX", &config.max_captures);
  return config;
}

// Swap-boundary finalization shared by EVERY IssueSwap return path, including
// the suppressed-present and no-presenter/no-queue early exits. Evaluating the
// auto-trace trigger only on successful publication would misattribute faults
// and skips carried across a failed swap to a later good one — and a
// PERSISTENT publication failure (the case most likely caused by GPU faults)
// would never capture at all. Uses its own monotonic index for cooldown math:
// swap_count_ does not advance on suppressed frames.
void MetalCommandProcessor::FinalizeSwapFrame() {
  playback_gpu_written_.clear();
  frame_depth_candidates_.clear();
  // Advance 8-sample Halton(2, 3) sub-pixel jitter sequence for next frame
  // when 3D temporal jitter injection is enabled.
  frame_temporal_jitter_applied_ = false;
  if (temporal_jitter_enabled_.load(std::memory_order_relaxed)) {
    static constexpr float kHalton2[8] = {
        0.0f, -0.25f, 0.25f, -0.375f, 0.125f, -0.125f, 0.375f, -0.4375f,
    };
    static constexpr float kHalton3[8] = {
        1.0f / 3.0f - 0.5f, 2.0f / 3.0f - 0.5f, 1.0f / 9.0f - 0.5f,
        4.0f / 9.0f - 0.5f, 7.0f / 9.0f - 0.5f, 2.0f / 9.0f - 0.5f,
        5.0f / 9.0f - 0.5f, 8.0f / 9.0f - 0.5f,
    };
    const uint32_t idx = temporal_jitter_index_ & 7u;
    temporal_jitter_index_ = (temporal_jitter_index_ + 1u) & 7u;
    frame_temporal_jitter_x_ = kHalton2[idx];
    frame_temporal_jitter_y_ = kHalton3[idx];
  } else {
    frame_temporal_jitter_x_ = 0.0f;
    frame_temporal_jitter_y_ = 0.0f;
  }
  uint64_t finalize_index = ++swap_finalize_index_;
  // Seam-timing per-frame emission FROM THE LIFECYCLE BOUNDARY: this runs for
  // suppressed and early-return swaps too, so boundary attribution can never
  // silently skip a frame that did work but presented nothing. Reset after
  // emission; ShutdownContext / the headless-tool hook emit the remainder.
  {
    char site_buf[32];
    std::snprintf(site_buf, sizeof(site_buf), "swap %llu",
                  (unsigned long long)finalize_index);
    EmitSeamTimingReport(site_buf);
  }
  // Diagnostic (diagnose-jc2-exposure-oscillation, default off):
  // XE_METAL_TRACE_AT_DRAWS=<min_draws_per_frame>,<captures>[,<settle_swaps>]
  // arms single-frame traces on the first <captures> swaps after the frame
  // draw count has stayed >= <min_draws_per_frame> for <settle_swaps> swaps
  // (default 30). A swap-number capture is a lottery on this title (the boot
  // phase runs 40-100 swaps/s and its length varies per run), so the SCENE
  // is the trigger. Traces land under --trace_gpu_prefix like the hotkey's.
  {
    static const std::array<uint32_t, 3> s_trace_at_draws = [] {
      std::array<uint32_t, 3> cfg = {0, 0, 30};
      if (const char* v = std::getenv("XE_METAL_TRACE_AT_DRAWS")) {
        char* end = nullptr;
        cfg[0] = uint32_t(strtoul(v, &end, 10));
        if (end && *end == ',') cfg[1] = uint32_t(strtoul(end + 1, &end, 10));
        if (end && *end == ',') cfg[2] = uint32_t(strtoul(end + 1, &end, 10));
      }
      return cfg;
    }();
    static uint64_t s_last_draw_count = 0;
    static uint32_t s_settled_swaps = 0;
    static uint32_t s_captures_left = s_trace_at_draws[1];
    if (s_trace_at_draws[0] && s_captures_left) {
      // draw_count_ is the cumulative encoded-draw counter (the IssueSwap
      // log's "draws"), so its delta is this frame's draw count.
      uint64_t frame_draws = draw_count_ - s_last_draw_count;
      s_last_draw_count = draw_count_;
      if (frame_draws >= s_trace_at_draws[0]) {
        ++s_settled_swaps;
      } else {
        s_settled_swaps = 0;
      }
      if (s_settled_swaps > s_trace_at_draws[2] &&
          trace_state_ == TraceState::kDisabled) {
        --s_captures_left;
        XELOGW("MetalTraceAtDraws: capturing NEXT frame at swap#{} "
               "(frame draws {}, {} captures left) -> {}",
               swap_count_, frame_draws, s_captures_left,
               xe::path_to_utf8(cvars::trace_gpu_prefix));
        RequestFrameTrace(cvars::trace_gpu_prefix);
      }
    }
  }
  if (!auto_trace_trigger_) {
    auto_trace_trigger_ =
        std::make_unique<MetalAutoTraceTrigger>(ParseAutoTraceConfigFromEnv());
    if (auto_trace_trigger_->config().enabled) {
      XELOGI(
          "MetalAutoTrace: armed (skips>={}, on-fault={}, cooldown={} frames, "
          "budget={})",
          auto_trace_trigger_->config().skip_threshold,
          auto_trace_trigger_->config().on_gpu_fault,
          auto_trace_trigger_->config().cooldown_frames,
          auto_trace_trigger_->config().max_captures);
    }
  }
  // Only arm when no capture is pending or streaming: RequestFrameTrace would
  // reject anyway, but going through it would log a spurious error.
  if (auto_trace_trigger_->config().enabled &&
      trace_state_ == TraceState::kDisabled) {
    MetalAutoTraceTrigger::Decision auto_trace = auto_trace_trigger_->Evaluate(
        finalize_index, draw_skip_accounting_.frame_actionable_count(),
        frame_gpu_fault_count_);
    if (auto_trace.fire) {
      XELOGW(
          "MetalAutoTrace: {} at swap#{} (actionable-skips={} gpu-faults={}); "
          "capturing NEXT frame ({}/{}) -> {}",
          auto_trace.reason, swap_count_,
          draw_skip_accounting_.frame_actionable_count(),
          frame_gpu_fault_count_, auto_trace_trigger_->fired_count(),
          auto_trace_trigger_->config().max_captures,
          xe::path_to_utf8(cvars::trace_gpu_prefix));
      RequestFrameTrace(cvars::trace_gpu_prefix);
    }
  }
  // Task 5.4: bounded overlap evidence on a documented cadence, from the GPU
  // thread's frame boundary rather than from the fault callback that records
  // it. Here rather than in the successful-present body because THIS is the
  // site every IssueSwap return path reaches: a title stuck in persistent
  // publication failure never advances swap_count_, and that is exactly the run
  // whose in-flight CPU rewrite evidence matters most. The schedule itself is a
  // pure predicate over the monotonic finalization index (conformance-pinned in
  // metal_zero_copy_overlap.h); ShutdownContext emits the final line
  // independently of it.
  // The runtime cost line (tasks 6.3/6.4) rides the SAME cadence and the same
  // snapshot: a second schedule would be a second thing to keep honest, and the
  // cost question is asked about the same frame boundaries.
  if (metal::ZeroCopyOverlapReportDue(finalize_index,
                                      kZeroCopyOverlapSwapReportInterval)) {
    ReportZeroCopyLifecycle("swap");
    // Need-based-waits engagement rides this BOUNDED cadence, not the per-swap
    // seam cadence: the meter reports session totals rather than a window, so a
    // per-swap line would restate a growing number ~30x/second while the seam
    // report legitimately prints a fresh window each time.
    EmitNeedBasedWaitReport("swap");
  }
  frame_gpu_fault_count_ = 0;
  draw_skip_accounting_.EndFrame();
}

void MetalCommandProcessor::RecordDrawSkip(MetalDrawSkipReason reason,
                                           const char* site) {
  {
    const int64_t s_draw_trace_skip = metal::GetMetalEnvFlags().draw_trace;
    if (s_draw_trace_skip >= 0 &&
        int64_t(trace_draw_index_) - 1 == s_draw_trace_skip) {
      XELOGW("MetalDrawTrace SKIP draw={} site={}", s_draw_trace_skip, site);
    }
  }
  ++draw_skip_count_;
  if (ZPDCensusEnabled()) {
    NoteZPDCensusDraw(ZPDCensusDraw::kSkipped);
  }
  const RegisterFile& regs = *register_file_;
  uint32_t prim_type =
      uint32_t(regs.Get<reg::VGT_DRAW_INITIATOR>().prim_type);
  const Shader* vs = active_vertex_shader();
  const Shader* ps = active_pixel_shader();
  bool first_in_session = draw_skip_accounting_.Record(
      site, reason, trace_draw_index_, prim_type,
      vs ? vs->ucode_data_hash() : 0, ps ? ps->ucode_data_hash() : 0);
  // One log line per site per session, actionable severities only: the info
  // tier (expected pruning, diagnostic rollbacks) is high-frequency by nature
  // and lives in the swap report / XE_METAL_SKIP_REPORT dump instead.
  if (first_in_session) {
    MetalDrawSkipSeverity severity = MetalDrawSkipSeverityFor(reason);
    if (severity == MetalDrawSkipSeverity::kError) {
      XELOGE("MetalDrawSkip[{}] {} first draw={} prim={} vs={:016X} ps={:016X}",
             MetalDrawSkipReasonName(reason), site, trace_draw_index_,
             prim_type, vs ? vs->ucode_data_hash() : 0,
             ps ? ps->ucode_data_hash() : 0);
    } else if (severity == MetalDrawSkipSeverity::kWarning) {
      XELOGW("MetalDrawSkip[{}] {} first draw={} prim={} vs={:016X} ps={:016X}",
             MetalDrawSkipReasonName(reason), site, trace_draw_index_,
             prim_type, vs ? vs->ucode_data_hash() : 0,
             ps ? ps->ucode_data_hash() : 0);
    }
  }
}

// A write fault over a GPU-owned range whose producer is still in the open
// command buffer (see OnLazyRead) needs that buffer committed before the
// faulting thread can wait for the producer. Serviced from the GPU thread
// only: at each draw, so the commit is an ordinary pass end, and from the idle
// and WAIT_REG_MEM loops (OnIdlePoll), where the writing thread is often the
// one that would have queued the next draw.
void MetalCommandProcessor::ServiceLazyCommitRequest() {
  if (lazy_materialize_pending_.load(std::memory_order_acquire)) {
    std::vector<std::pair<uint32_t, uint32_t>> reqs;
    uint64_t batch_seq = 0;
    {
      std::lock_guard<std::mutex> lock(deferred_watch_mutex_);
      reqs.swap(lazy_materialize_requests_);
      batch_seq = lazy_materialize_next_seq_;
      lazy_materialize_pending_.store(false, std::memory_order_release);
    }
    bool any_mat = false;
    for (const auto& [rstart, rlen] : reqs) {
      if (MaterializeDeferredWritebacksForRange(rstart, rlen,
                                                /*from_cpu=*/true)) {
        any_mat = true;
      }
    }
    if (any_mat) {
      EndFrameEncoder(metal::SeamBoundaryReason::kHazardFlush);
    }
    lazy_materialize_completed_seq_.store(batch_seq, std::memory_order_release);
  }
  const uint64_t requested =
      lazy_commit_request_.load(std::memory_order_acquire);
  if (!requested) {
    return;
  }
  // Not gated on frame_open_: a command buffer recording only compute or blit
  // work (resolves, uploads) has no render encoder open but still holds the
  // requested producer. EndFrameEncoder is a no-op without a buffer.
  if (requested > submission_counter_) {
    EndFrameEncoder(metal::SeamBoundaryReason::kHazardFlush);
  }
  lazy_commit_request_.store(0, std::memory_order_release);
}

// A read fault on a lazily published page whose producer it cannot publish
// yet lets the read see the old bytes, clears the page's read watch and
// leaves the re-arm to the next commit (lazy_rearm_needed_, consumed right
// after [commit]). The producer may be in the open command buffer (its own
// commit re-arms) or, in the fault's locked pass, committed but not finished:
// that commit has already looked at the flag. While the CP sits in a
// WAIT_REG_MEM on the faulting thread no further commit comes, the page is
// never watched again, and the thread keeps reading RAM without the GPU's
// write. Battlefield 3 froze this way ("WAIT_REG_MEM stuck" on its command
// buffer token): each frame a memexport into its job queue releases a gate
// job, the CP then waits for the recording that job starts, and the
// JobManagers' polls of the queue raced the 1 ms stall commit
// (OnWaitRegMemStalled). Stuck state: flag set, every submission complete,
// the queue page still owned by the gate export and not read-watched.
// So re-arm from the idle and wait loops as well, once no armed record is
// left in the open command buffer (those still have a commit coming).
// XE_METAL_IDLE_REARM=0 is the rollback.
void MetalCommandProcessor::ServiceLazyRearm() {
  static const bool s_idle_rearm = metal::ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_IDLE_REARM"), true);
  if (!s_idle_rearm ||
      !lazy_rearm_needed_.load(std::memory_order_acquire)) {
    return;
  }
  const uint64_t encoding = CurrentEncodingSubmission();
  for (const PendingMemexport& me : pending_memexports_) {
    if (me.lazy_armed && me.submission >= encoding) {
      return;
    }
  }
  for (const PendingWriteback& wb : pending_writebacks_) {
    if (wb.lazy_armed && wb.submission >= encoding) {
      return;
    }
  }
  if (lazy_rearm_needed_.exchange(false, std::memory_order_acq_rel)) {
    static std::atomic<uint64_t> s_idle_rearms{0};
    const uint64_t n = ++s_idle_rearms;
    if (n <= 4 || (n & 4095) == 0) {
      XELOGI("MetalLazyRearm: idle re-arm #{} (submission {}, completed {})",
             n, uint64_t(submission_counter_),
             completed_submission_.load(std::memory_order_acquire));
    }
    RearmLazyPublications();
  }
}

void MetalCommandProcessor::InitializeMemoryPressureMonitor() {
  static const bool s_enabled = metal::ParseMetalEnvironmentFlag(
      std::getenv("XE_METAL_MEMORY_PRESSURE"), true);
  if (!s_enabled || memory_pressure_source_) {
    return;
  }
  pending_memory_pressure_ = std::make_shared<std::atomic<uint32_t>>(0);
  dispatch_source_t source = dispatch_source_create(
      DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
      DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
      dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
  if (!source) {
    return;
  }
  // Capture shared_ptr by value so an in-flight GCD callback during shutdown
  // can never dereference a destroyed MetalCommandProcessor.
  std::shared_ptr<std::atomic<uint32_t>> pending = pending_memory_pressure_;
  dispatch_source_set_event_handler(source, ^{
    unsigned long flags = dispatch_source_get_data(source);
    uint32_t level =
        (flags & DISPATCH_MEMORYPRESSURE_CRITICAL) ? 2u : 1u;
    uint32_t cur = pending->load(std::memory_order_relaxed);
    while (level > cur &&
           !pending->compare_exchange_weak(cur, level,
                                           std::memory_order_release,
                                           std::memory_order_relaxed)) {
    }
  });
  dispatch_resume(source);
  memory_pressure_source_ = (__bridge_retained void*)source;
}

void MetalCommandProcessor::ShutdownMemoryPressureMonitor() {
  if (memory_pressure_source_) {
    dispatch_source_t source =
        (__bridge_transfer dispatch_source_t)memory_pressure_source_;
    memory_pressure_source_ = nullptr;
    dispatch_source_cancel(source);
  }
  if (memory_pressure_warning_count_ || memory_pressure_critical_count_) {
    XELOGI("MetalMemoryPressure final: {} warning, {} critical events handled",
           memory_pressure_warning_count_, memory_pressure_critical_count_);
  }
  pending_memory_pressure_.reset();
}

void MetalCommandProcessor::HandlePendingMemoryPressure() {
  if (!pending_memory_pressure_) {
    return;
  }
  const uint32_t level =
      pending_memory_pressure_->exchange(0, std::memory_order_acq_rel);
  if (!level) {
    return;
  }
  const bool critical = level >= 2u;
  if (critical) {
    ++memory_pressure_critical_count_;
  } else {
    ++memory_pressure_warning_count_;
  }
  uint64_t parked_freed = 0;
  uint64_t spares_freed = 0;
  if (texture_cache_) {
    const uint64_t budget = texture_cache_->ParkedBudgetBytes();
    const uint64_t target = critical ? 0ull : (budget > 0 ? budget / 4 : 0ull);
    parked_freed = texture_cache_->TrimParkedTextures(target);
  }
  if (render_target_cache_) {
    spares_freed =
        render_target_cache_->TrimColdSnapshotSparesForMemoryPressure(critical);
  }
  XELOGI(
      "MetalMemoryPressure: {} (trimmed {:.1f} MiB parked textures, "
      "{:.1f} MiB cold snapshot spares)",
      critical ? "CRITICAL" : "WARNING",
      double(parked_freed) / (1024.0 * 1024.0),
      double(spares_freed) / (1024.0 * 1024.0));
}


// Compile this backend's own copy of the PM4 execute loop, statically bound to
// MetalCommandProcessor so its Issue*/LoadShader overrides are the ones called
// (mirrors the vulkan/d3d12 backends; included inside the namespace).
#define COMMAND_PROCESSOR MetalCommandProcessor
#include "../pm4_command_processor_implement.h"

}  // namespace metal
}  // namespace gpu
}  // namespace xe
