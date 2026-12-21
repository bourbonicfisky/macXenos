/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_cp_internal.h"

namespace xe {
namespace gpu {
namespace metal {

namespace {
// metal_completion_wait: on / off, or auto = the title's hint; the
// XE_METAL_EXPOSURE_WAIT env (0/1) overrides. Anything else reads as auto.
inline bool CompletionWaitEnabled() {
  static const int s_env = [] {
    const char* v = std::getenv("XE_METAL_EXPOSURE_WAIT");
    return v && (v[0] == '0' || v[0] == '1') && !v[1] ? v[0] - '0' : -1;
  }();
  const std::string& mode = cvars::metal_completion_wait;
  const bool enabled = s_env >= 0       ? s_env == 1
                       : mode == "on"  ? true
                       : mode == "off" ? false
                                       : cvars::metal_completion_wait_title;
  static int s_logged = -1;
  if (s_logged != int(enabled)) {
    s_logged = int(enabled);
    XELOGI("Metal completion wait: mode={} title={} env={} -> {}", mode,
           cvars::metal_completion_wait_title, s_env,
           enabled ? "wait" : "commit only");
  }
  return enabled;
}


// Concrete task-3.3 memexport RAM-convergence target: publishes the completed
// export's exact bytes from the shared buffer to guest RAM and invalidates
// overlapping legacy texture-cache entries (the same direct call the drain
// used before). It never touches shared-memory page validity -- the shared
// buffer is the authoritative source of the converged bytes and is left
// exactly as-is.
//
// The byte movement itself is delegated to MetalSharedMemory, which owns the
// backing and is therefore the only place that can prove whether destination
// and source are one allocation (zero-copy pre-gate task 4.2). This target
// keeps the invalidation and reports the shared memory's FACTUAL byte count --
// zero on a proven alias, `length` on a real mirror copy -- so nothing
// downstream has to infer copying from the backing mode.
class MetalMemexportConvergenceTarget
    : public metal::MemexportConvergenceTarget {
 public:
  MetalMemexportConvergenceTarget(CommandProcessor* command_processor,
                                  Memory* memory,
                                  MetalSharedMemory* shared_memory,
                                  metal::MetalTextureCache* texture_cache)
      : command_processor_(command_processor),
        memory_(memory),
        shared_memory_(shared_memory),
        texture_cache_(texture_cache) {}

  bool CopyBufferToRam(uint32_t base, uint32_t length,
                       uint32_t* invalidated_entries,
                       uint64_t* bytes_copied) override {
    // Every out parameter is defined on EVERY exit, including the early
    // failures below. A caller that read an untouched `bytes_copied` would be
    // reporting stack garbage as evidence of a publication.
    *invalidated_entries = 0;
    *bytes_copied = 0;
    if (!memory_ || !shared_memory_) {
      return false;
    }
    // Pre-write journal notify (fix-replay-guest-ram-rollback 1.2). Under the
    // diagnostic zero-copy alias the GPU already wrote these bytes at draw
    // execution, so the captured pre-image is unsound there — an accepted
    // limitation of two diagnostic-only modes coinciding; production mirror
    // mode captures before the only RAM write, this copy.
    if (owned_only_) {
      // A lazily armed record copies only the pages it still owns: the rest
      // were published on first touch, discarded by a host overwrite or
      // superseded, and RAM there may hold newer CPU data. Copying them from
      // the buffer again clobbered Banjo-Kazooie's command buffers and shader
      // microcode (ring allocator reusing export scratch) with exports routed.
      const uint64_t end = uint64_t(base) + length;
      for (const auto& [owned_start, owned_length] : *owned_only_) {
        uint64_t sub_start = std::max<uint64_t>(base, owned_start);
        uint64_t sub_end =
            std::min<uint64_t>(end, uint64_t(owned_start) + owned_length);
        if (sub_end <= sub_start) {
          continue;
        }
        uint32_t sub_length = uint32_t(sub_end - sub_start);
        if (command_processor_) {
          command_processor_->NotifyGuestRamWrite(uint32_t(sub_start),
                                                  sub_length);
        }
        metal::SharedBufferConvergenceOutcome published =
            pre_image_
                ? shared_memory_->ConvergeChangedWordsToRam(
                      uint32_t(sub_start), sub_length,
                      pre_image_->data() + (uint32_t(sub_start) -
                                            pre_image_base_))
                : shared_memory_->ConvergeRangeToRam(uint32_t(sub_start),
                                                     sub_length);
        *bytes_copied += published.bytes_copied;
        if (!published.converged) {
          return false;
        }
      }
    } else {
      if (command_processor_) {
        command_processor_->NotifyGuestRamWrite(base, length);
      }
      metal::SharedBufferConvergenceOutcome published =
          shared_memory_->ConvergeRangeToRam(base, length);
      *bytes_copied = published.bytes_copied;
      if (!published.converged) {
        // Missing backing, missing RAM mapping, or an alias claim the addresses
        // do not support: publish nothing and let the caller retain the
        // record.
        return false;
      }
    }
    if (texture_cache_) {
      // Task 5.3 proved the earlier RangeWrittenByGpu watch is equivalent in
      // normal mode, but trace playback unregisters that global watch and
      // skips queue draining. Keep this direct retirement globally so replayed
      // memexports cannot leave aliases or resolved bridges stale.
      *invalidated_entries = texture_cache_->InvalidateRange(
          base, length,
          metal::MetalTextureCache::InvalidationScope::kAllRepresentations,
          "lazy-publish");
    }
    return true;
  }

  // Restricts the next copies to these guest ranges (a lazily armed record's
  // still-owned pages); nullptr copies whole records.
  void SetOwnedOnly(const std::vector<std::pair<uint32_t, uint32_t>>* owned) {
    owned_only_ = owned;
  }

  // The owned-only copies of the next record move only the words that differ
  // from its pre-image (indexed from `base`); nullptr copies whole pages.
  void SetPreImage(uint32_t base, const std::vector<uint8_t>* pre_image) {
    pre_image_base_ = base;
    pre_image_ = pre_image;
  }

 private:
  CommandProcessor* command_processor_;
  Memory* memory_;
  MetalSharedMemory* shared_memory_;
  metal::MetalTextureCache* texture_cache_;
  const std::vector<std::pair<uint32_t, uint32_t>>* owned_only_ = nullptr;
  uint32_t pre_image_base_ = 0;
  const std::vector<uint8_t>* pre_image_ = nullptr;
};


inline uint32_t xe_lineage_stridehash(const void* p, size_t n) {
  const uint8_t* b = static_cast<const uint8_t*>(p);
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < n; i += 37) h = (h ^ b[i]) * 16777619u;
  return h;
}


inline bool FenceCommitEnabled() {
  static const bool s_enabled = [] {
    const char* value = std::getenv("XE_METAL_FENCE_COMMIT");
    return !(value && value[0] == '0' && !value[1]);
  }();
  return s_enabled;
}

}  // namespace

// metal_eager_publish_title: demand-driven publication is on or off for a
// whole title, and off is exactly the XE_METAL_LAZY_PUBLISH=0 state (no read
// callback, so nothing arms and swaps / fence packets publish eagerly). Rise
// of the Tomb Raider needs it off: its XenonFlush thread writes pages that a
// memory export in the open or just-committed submission still owns about
// once every two seconds of gameplay (MetalLazyStale, 153 in a 260 s run on
// an M5 Max), and the frame flashes white, draws its snow particles as huge
// rings, or goes false-colour at about that rate. Which copy is wrong is not
// established: waiting under the lock (XE_METAL_LAZY_LOCKED_WAIT=1) left 42
// stale writes, all owned by the open submission, and as many flashes;
// completion waits and serialized submissions change nothing. Eager
// publication: 0 flash frames in 725 one-second shots (2026-11-14).
// The mode only changes while nothing is armed, so a record is never left
// owning pages that no callback serves.
void MetalCommandProcessor::UpdateLazyPublicationForTitle() {
  if (!memory_ || trace_playback_context()) {
    return;
  }
  const bool want = LazyPublishEnabled() && !cvars::metal_eager_publish_title;
  if (want == (lazy_read_callback_handle_ != nullptr)) {
    return;
  }
  if (want) {
    lazy_read_callback_handle_ = memory_->RegisterPhysicalMemoryReadCallback(
        &MetalCommandProcessor::LazyReadCallbackThunk, this);
    XELOGI("MetalCommandProcessor: lazy RAM publication ON (read watches)");
    return;
  }
  bool armed = false;
  for (const PendingWriteback& wb : pending_writebacks_) {
    armed = armed || wb.lazy_armed;
  }
  for (const PendingMemexport& me : pending_memexports_) {
    armed = armed || me.lazy_armed;
  }
  if (armed) {
    XELOGW("MetalCommandProcessor: metal_eager_publish_title ignored, lazy "
           "records are still armed");
    return;
  }
  memory_->UnregisterPhysicalMemoryReadCallback(lazy_read_callback_handle_);
  lazy_read_callback_handle_ = nullptr;
  XELOGI("MetalCommandProcessor: lazy RAM publication OFF for this title "
         "(metal_eager_publish_title)");
}

void MetalCommandProcessor::InitializeShaderStorage(
    const std::filesystem::path& cache_root, uint32_t title_id, bool blocking,
    std::function<void()> completion_callback) {
  CommandProcessor::InitializeShaderStorage(cache_root, title_id, blocking,
                                            nullptr);
  // Title/session boundary, after the title's config is loaded: apply the
  // per-title publication mode.
  UpdateLazyPublicationForTitle();
  // Title/session boundary: start a fresh unrouted-export reporting session.
  // Touches only the reporter's own counters -- no cache state, no guest state.
  memexport_gap_reporter_.Reset();
  // Title/session boundary: the base class re-seeds its default ramp without
  // invoking the write hook, so re-arm rather than trusting the flag to have
  // survived.
  gamma_ramp_dirty_ = true;
  if (pipeline_cache_) {
    pipeline_cache_->InitializeDurableStorage(cache_root, title_id);
    // After the durable caches open, so rebuilt pipelines hit them.
    pipeline_cache_->InitializeShaderStorage(cache_root, title_id);
  }
  if (completion_callback) {
    completion_callback();
  }
}

void MetalCommandProcessor::SaveShaderStorageToDisk() {
  // The app quits through std::quick_exit right after this (GPU paused), so it
  // is the last point at which the session's new pipelines can be persisted.
  if (pipeline_cache_) {
    pipeline_cache_->SaveBinaryArchive("exit", true);
    pipeline_cache_->ShutdownShaderStorage();
  }
}



bool MetalCommandProcessor::EncodeSwapFxaa(void* command_buffer_ptr,
                                           void* mailbox_ptr, bool extreme) {
  id<MTLCommandBuffer> command_buffer =
      (__bridge id<MTLCommandBuffer>)command_buffer_ptr;
  id<MTLTexture> mailbox = (__bridge id<MTLTexture>)mailbox_ptr;
  id<MTLDevice> device = mailbox.device;
  const uint32_t index = extreme ? 1 : 0;
  if (swap_fxaa_pipeline_format_ != uint64_t(mailbox.pixelFormat)) {
    for (uint32_t i = 0; i < 2; ++i) {
      if (swap_fxaa_pipelines_[i]) {
        id<MTLRenderPipelineState> old_pipeline =
            (__bridge_transfer id<MTLRenderPipelineState>)
                swap_fxaa_pipelines_[i];
        (void)old_pipeline;
        swap_fxaa_pipelines_[i] = nullptr;
      }
      swap_fxaa_pipeline_failed_[i] = false;
    }
    swap_fxaa_pipeline_format_ = uint64_t(mailbox.pixelFormat);
  }
  if (!swap_fxaa_pipelines_[index]) {
    if (swap_fxaa_pipeline_failed_[index]) {
      return false;
    }
    NSError* error = nil;
    id<MTLLibrary> library =
        [device newLibraryWithSource:(extreme ? kMetalFxaaExtremeShader
                                              : kMetalFxaaShader)
                             options:nil
                               error:&error];
    id<MTLRenderPipelineState> pipeline = nil;
    if (library) {
      MTLRenderPipelineDescriptor* descriptor =
          [[MTLRenderPipelineDescriptor alloc] init];
      descriptor.label = extreme ? @"cp:swap-fxaa-extreme" : @"cp:swap-fxaa";
      descriptor.vertexFunction = [library newFunctionWithName:@"xe_fxaa_vs"];
      descriptor.fragmentFunction =
          [library newFunctionWithName:@"xe_fxaa_fs"];
      descriptor.colorAttachments[0].pixelFormat = mailbox.pixelFormat;
      pipeline = [device newRenderPipelineStateWithDescriptor:descriptor
                                                        error:&error];
    }
    if (!pipeline) {
      XELOGE("MetalFxaa: pipeline creation failed: {}",
             error ? error.localizedDescription.UTF8String : "unknown");
      swap_fxaa_pipeline_failed_[index] = true;
      return false;
    }
    swap_fxaa_pipelines_[index] = (__bridge_retained void*)pipeline;
  }
  if (!swap_fxaa_sampler_) {
    MTLSamplerDescriptor* descriptor = [[MTLSamplerDescriptor alloc] init];
    descriptor.minFilter = MTLSamplerMinMagFilterLinear;
    descriptor.magFilter = MTLSamplerMinMagFilterLinear;
    descriptor.mipFilter = MTLSamplerMipFilterNotMipmapped;
    descriptor.sAddressMode = MTLSamplerAddressModeClampToEdge;
    descriptor.tAddressMode = MTLSamplerAddressModeClampToEdge;
    id<MTLSamplerState> sampler =
        [device newSamplerStateWithDescriptor:descriptor];
    if (!sampler) {
      return false;
    }
    swap_fxaa_sampler_ = (__bridge_retained void*)sampler;
  }
  // The pass cannot read the texture it renders to, so it reads a copy, kept
  // at the mailbox's size and format.
  id<MTLTexture> source = (__bridge id<MTLTexture>)swap_fxaa_source_texture_;
  if (source && (source.width != mailbox.width ||
                 source.height != mailbox.height ||
                 source.pixelFormat != mailbox.pixelFormat)) {
    id<MTLTexture> old_source =
        (__bridge_transfer id<MTLTexture>)swap_fxaa_source_texture_;
    (void)old_source;
    swap_fxaa_source_texture_ = nullptr;
    source = nil;
  }
  if (!source) {
    MTLTextureDescriptor* descriptor = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:mailbox.pixelFormat
                                     width:mailbox.width
                                    height:mailbox.height
                                 mipmapped:NO];
    descriptor.usage = MTLTextureUsageShaderRead;
    descriptor.storageMode = MTLStorageModePrivate;
    source = [device newTextureWithDescriptor:descriptor];
    if (!source) {
      return false;
    }
    source.label = @"cp:swap-fxaa-source";
    swap_fxaa_source_texture_ = (__bridge_retained void*)source;
  }
  id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
  [blit copyFromTexture:mailbox
            sourceSlice:0
            sourceLevel:0
           sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(mailbox.width, mailbox.height, 1)
              toTexture:source
       destinationSlice:0
       destinationLevel:0
      destinationOrigin:MTLOriginMake(0, 0, 0)];
  [blit endEncoding];
  MTLRenderPassDescriptor* pass =
      [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = mailbox;
  pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
  pass.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLRenderCommandEncoder> encoder =
      [command_buffer renderCommandEncoderWithDescriptor:pass];
  [encoder setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                      swap_fxaa_pipelines_[index]];
  [encoder setFragmentTexture:source atIndex:0];
  [encoder setFragmentSamplerState:(__bridge id<MTLSamplerState>)
                                       swap_fxaa_sampler_
                           atIndex:0];
  [encoder drawPrimitives:MTLPrimitiveTypeTriangle
              vertexStart:0
              vertexCount:3];
  [encoder endEncoding];
  if (!swap_fxaa_applications_++) {
    XELOGI("MetalFxaa: anti-aliasing the guest output ({}, {}x{})",
           extreme ? "fxaa_extreme" : "fxaa", uint32_t(mailbox.width),
           uint32_t(mailbox.height));
  }
  return true;
}

// The base implementation is preserved by calling through, so guest ramp
// tracking is unchanged.
void MetalCommandProcessor::OnGammaRamp256EntryTableValueWritten() {
  CommandProcessor::OnGammaRamp256EntryTableValueWritten();
  // Mark stale so the next swap re-uploads. Deliberately unconditional on the
  // switch: the flag is a single bool with no allocation behind it, and gating
  // it would let a ramp written while disabled be missed if the switch were
  // ever flipped at runtime. Nothing is uploaded until IssueSwap looks.
  gamma_ramp_dirty_ = true;
}

void MetalCommandProcessor::OnGammaRampPWLValueWritten() {
  CommandProcessor::OnGammaRampPWLValueWritten();
  ++gamma_pwl_writes_;
}

bool MetalCommandProcessor::PwlGammaSelected() {
  if (!cvars::metal_pwl_gamma) {
    return false;
  }
  const uint32_t control = (*register_file_)[XE_GPU_REG_DC_LUTA_CONTROL];
  if (control == kPwlGammaControlIncrement3) {
    return true;
  }
  if (control) {
    // Never observed (docs/dev/metal_pwl_gamma_audit.md): present through the
    // 256-entry table rather than guess the field layout.
    static bool s_logged = false;
    if (!s_logged) {
      s_logged = true;
      XELOGW("MetalPwlGamma: DC_LUTA_CONTROL {:08X} is not the observed "
             "increment-3 PWL encoding; using the 256-entry table",
             control);
    }
  }
  return false;
}

void* MetalCommandProcessor::PwlRampBufferForSwap(void* device_opaque) {
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_opaque;
  void*& slot = pwl_ramp_ring_[swap_count_ % kGammaRampRing];
  if (!slot) {
    id<MTLBuffer> buf =
        [device newBufferWithLength:kPwlGammaTableBytes
                            options:MTLResourceStorageModeShared];
    if (!buf) {
      return nullptr;
    }
    buf.label = @"cp:gamma-pwl";
    slot = (__bridge_retained void*)buf;
  }
  id<MTLBuffer> buf = (__bridge id<MTLBuffer>)slot;
  // A ring slot is reused only after the swaps that could read it retired.
  std::memcpy(buf.contents, gamma_ramp_pwl_rgb(), kPwlGammaTableBytes);
  return slot;
}

void* MetalCommandProcessor::PwlGammaPipeline(void* device_opaque,
                                              uint64_t pixel_format,
                                              bool array) {
  void*& slot = array ? pwl_pipeline_array_ : pwl_pipeline_2d_;
  if (slot) {
    id<MTLRenderPipelineState> ps = (__bridge id<MTLRenderPipelineState>)slot;
    (void)ps;
    return slot;
  }
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_opaque;
  NSError* err = nil;
  id<MTLLibrary> lib =
      [device newLibraryWithSource:kMetalPwlGammaShader
                           options:MetalPwlGammaCompileOptions()
                             error:&err];
  if (!lib) {
    XELOGE("MetalPwlGamma: library failed: {}",
           err ? err.localizedDescription.UTF8String : "unknown");
    return nullptr;
  }
  MTLRenderPipelineDescriptor* d = [[MTLRenderPipelineDescriptor alloc] init];
  d.vertexFunction = [lib newFunctionWithName:@"xe_pwl_vs"];
  d.fragmentFunction =
      [lib newFunctionWithName:array ? @"xe_pwl_fs_array" : @"xe_pwl_fs_2d"];
  d.colorAttachments[0].pixelFormat = MTLPixelFormat(pixel_format);
  id<MTLRenderPipelineState> ps =
      [device newRenderPipelineStateWithDescriptor:d error:&err];
  if (!ps) {
    XELOGE("MetalPwlGamma: pipeline failed: {}",
           err ? err.localizedDescription.UTF8String : "unknown");
    return nullptr;
  }
  slot = (__bridge_retained void*)ps;
  return slot;
}

// Guest gamma-state census — implement-metal-pwl-gamma-ramp task 1.5, and the
// instrument that would LIFT that change's NO-GO. Bounded: logs only when the
// structured signature below changes.
//
// COST WHEN DISABLED, stated accurately rather than as "zero": one call and one
// predictable branch on a function-local static per SWAP (not per draw), one
// unconditional increment in OnGammaRampPWLValueWritten, and 24 bytes of member
// state. The table hash and the asymmetry scan happen only when enabled. That is
// small enough to leave in, and it is not nothing.
//
// RETAINED rather than removed with the rest of the audit scaffolding: the
// audit stopped because DC_LUTA_CONTROL has only ever been observed holding two
// values and no title with asymmetric PWL channels has been found
// (docs/dev/metal_pwl_gamma_audit.md §7). More census coverage over more titles is
// precisely what would settle the bit layout, the valid increment domain, and
// the RGB write order. Re-run it over any new corpus.
//
// Deliberately reports RAW state and performs NO engagement classification. Two
// reasons, both measured: the default PWL table is nonzero and byte-identical
// to 4D5307E6's sRGB setup ramp, so content proves nothing; and SetGammaRamp's
// trace-restore path fires the written-callback, so a nonzero write count
// proves nothing either. The removed PWL identity classifier failed on exactly
// the first of these.
void MetalCommandProcessor::CensusGammaState() {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_GAMMA_CENSUS");
    return v && v[0] == '1';
  }();
  if (!s_enabled) {
    return;
  }
  const auto& regs = *register_file_;
  const uint32_t control = regs[XE_GPU_REG_DC_LUTA_CONTROL];
  const uint32_t rw_mode = regs[XE_GPU_REG_DC_LUT_RW_MODE];
  const uint32_t write_en = regs[XE_GPU_REG_DC_LUT_WRITE_EN_MASK];
  const uint32_t black_b = regs[XE_GPU_REG_DC_LUTA_BLACK_OFFSET_BLUE];
  const uint32_t black_g = regs[XE_GPU_REG_DC_LUTA_BLACK_OFFSET_GREEN];
  const uint32_t black_r = regs[XE_GPU_REG_DC_LUTA_BLACK_OFFSET_RED];
  const uint32_t white_b = regs[XE_GPU_REG_DC_LUTA_WHITE_OFFSET_BLUE];
  const uint32_t white_g = regs[XE_GPU_REG_DC_LUTA_WHITE_OFFSET_GREEN];
  const uint32_t white_r = regs[XE_GPU_REG_DC_LUTA_WHITE_OFFSET_RED];

  // Content hash of the full PWL table, plus whether the three channels are
  // byte-identical. Channel ASYMMETRY is the fact that would let the corpus
  // resolve the unverified R,G,B write order; symmetric tables cannot.
  const reg::DC_LUT_PWL_DATA* pwl = gamma_ramp_pwl_rgb();
  const uint64_t pwl_hash = XXH3_64bits(pwl, sizeof(reg::DC_LUT_PWL_DATA) * 128 * 3);
  bool channels_asymmetric = false;
  bool pwl_all_zero = true;
  for (uint32_t entry = 0; entry < 128; ++entry) {
    const reg::DC_LUT_PWL_DATA* triple = pwl + entry * 3;
    if (triple[0].value != triple[1].value || triple[1].value != triple[2].value) {
      channels_asymmetric = true;
    }
    if (triple[0].value || triple[1].value || triple[2].value) {
      pwl_all_zero = false;
    }
  }
  // Structured signature over EVERY field this line reports. A hand-rolled XOR
  // of a subset was the first attempt and it was a real blind spot: write_en,
  // four of the six offsets and the exact write count could all change without
  // producing a new line — in an instrument whose entire job is catching rare
  // state. Packing the reported fields and hashing the struct makes "reported"
  // and "compared" the same set by construction, so adding a field to the log
  // without adding it here is no longer possible without editing this struct.
  struct CensusSignatureFields {
    uint64_t pwl_hash;
    uint64_t pwl_writes;
    uint32_t control;
    uint32_t rw_mode;
    uint32_t write_en;
    uint32_t black_b, black_g, black_r;
    uint32_t white_b, white_g, white_r;
    uint32_t channels_asymmetric;
    uint32_t pwl_all_zero;
  } fields = {pwl_hash,   gamma_pwl_writes_,
              control,    rw_mode,
              write_en,   black_b,
              black_g,    black_r,
              white_b,    white_g,
              white_r,    channels_asymmetric ? 1u : 0u,
              pwl_all_zero ? 1u : 0u};
  const uint64_t signature = XXH3_64bits(&fields, sizeof(fields));
  if (signature == gamma_census_signature_ && gamma_census_reports_) {
    return;
  }
  gamma_census_signature_ = signature;
  ++gamma_census_reports_;
  XELOGI(
      "GammaCensus|swap={}|DC_LUTA_CONTROL={:08X}|RW_MODE={:08X}|WRITE_EN={:08X}"
      "|pwl_writes={}|pwl_hash={:016X}|pwl_all_zero={}|channels_asymmetric={}"
      "|black_bgr={:08X}/{:08X}/{:08X}|white_bgr={:08X}/{:08X}/{:08X}",
      swap_count_, control, rw_mode, write_en, gamma_pwl_writes_, pwl_hash,
      pwl_all_zero ? 1 : 0, channels_asymmetric ? 1 : 0, black_b, black_g,
      black_r, white_b, white_g, white_r);
}

void MetalCommandProcessor::InitializeTrace() {
  // Warm-entry and shared-memory trace initialization read arbitrary guest RAM
  // ranges. Converge every pending producer once before either sweep so the
  // trace never captures an older RAM version. Do this before writing any
  // initial trace command so a convergence failure leaves no partial capture.
  // With no pending producers this query performs no commit, wait, or drain.
  if (!PrepareGuestMemoryForHostRead(
          0, static_cast<uint32_t>(SharedMemory::kBufferSize))) {
    XELOGE("MetalCommandProcessor: failed to converge RAM for trace start");
    AbortTrace("failed to converge Metal guest RAM at trace start");
    return;
  }
  // Base: all register values + gamma ramps.
  CommandProcessor::InitializeTrace();
  // Guest RAM is CPU-authoritative for this backend (uploads read it
  // directly, resolves write back to it through the CPU) — no GPU downloads
  // are needed. PrepareForTraceDownload invalidates every non-GPU-written
  // shared-memory page so all ranges the traced frame consumes re-upload
  // during it (and get recorded by the UploadRanges hook); any collected
  // GPU-written ranges are written straight from RAM.
  // Shared-subclass warm sweep MUST precede WriteTraceInitialState: its
  // page invalidation fires the watches and outdates every routed texture,
  // and the sweep's "would the legacy cache hold a warm entry" condition is
  // the pre-fire up-to-date state. (The route itself disengages for the
  // captured frame — see the IssueDraw prepass — so everything else about
  // the capture is the pure CPU-path recording.)
  if (shared_texture_cache_) {
    shared_texture_cache_->WriteAllCachedTexturesToTrace(trace_writer_);
  }
  if (shared_memory_) {
    shared_memory_->WriteTraceInitialState(trace_writer_);
  }
  // Warm texture-cache entries won't re-upload during the traced frame —
  // record their guest ranges now (RAM holds their current content).
  if (texture_cache_) {
    texture_cache_->WriteAllCachedTexturesToTrace(trace_writer_);
  }
  // EDRAM: encode the current render-target ownership back to guest tile
  // bytes (the replay seeds its RT caches from this snapshot).
  std::vector<uint8_t> edram;
  if (DumpEdramToBuffer(edram) && edram.size() >= xenos::kEdramSizeBytes) {
    trace_writer_.WriteEdramSnapshot(edram.data());
  }
}

std::string MetalCommandProcessor::GetCaptureDeviceInfoJson() const {
  auto* provider = static_cast<xe::ui::metal::MetalProvider*>(
      graphics_system_->provider());
  id<MTLDevice> device =
      provider ? (__bridge id<MTLDevice>)provider->device() : nil;
  if (!device) {
    return std::string();
  }
  const char* device_name =
      device.name.UTF8String ? device.name.UTF8String : "unknown";
  return fmt::format(
      "{{\"device_name\":\"{}\",\"registry_id\":{},"
      "\"unified_memory\":{},\"low_power\":{},\"removable\":{},"
      "\"recommended_max_working_set_size\":{}}}",
      device_name, uint64_t(device.registryID),
      device.hasUnifiedMemory ? "true" : "false",
      device.isLowPower ? "true" : "false",
      device.isRemovable ? "true" : "false",
      uint64_t(device.recommendedMaxWorkingSetSize));
}

void* MetalCommandProcessor::GetRamFrontbufferTexture(uint32_t base,
                                                      uint32_t width,
                                                      uint32_t height) {
  if (!base || !width || !height || width > 4096 || height > 4096) {
    return nullptr;
  }
  const uint8_t* guest = memory_->TranslatePhysical<const uint8_t*>(base);
  if (!guest) {
    return nullptr;
  }
  // The frontbuffer is a tiled k_8_8_8_8 surface (a resolve dest). Bound the
  // readable range by the tiled extent (rows padded to the 32-row macro tile).
  uint32_t pitch_aligned = (width + 31u) & ~31u;
  uint32_t rows_padded = (height + 31u) & ~31u;
  uint64_t range_bytes = uint64_t(pitch_aligned) * rows_padded * 4;
  constexpr uint64_t kPhysicalMemorySize = 512ull * 1024 * 1024;
  if (uint64_t(base) + range_bytes > kPhysicalMemorySize) {
    return nullptr;
  }
  // The decode below depends on the resolve layout (presence, endian,
  // copy_dest_swap) recorded for this base, not just the raw bytes. Fold that
  // metadata AND the snapshot generation into the reuse key so identical guest
  // bytes decoded under changed metadata can't reuse a stale decoded texture.
  auto layout_it = ram_color_layouts_.find(base);
  bool has_resolve_layout = layout_it != ram_color_layouts_.end();
  RamColorLayout resolve_layout =
      has_resolve_layout ? layout_it->second : RamColorLayout{};
  struct DecodeKey {
    uint64_t bytes_hash;
    uint32_t present;
    uint32_t endian;
    uint32_t swap_rb;
    uint32_t generation;
  } decode_key{XXH3_64bits(guest, size_t(range_bytes)),
               has_resolve_layout ? 1u : 0u, resolve_layout.endian,
               resolve_layout.swap_rb, resolve_layout.generation};
  uint64_t hash = XXH3_64bits(&decode_key, sizeof(decode_key));
  id<MTLTexture> tex = (__bridge id<MTLTexture>)fb_ram_texture_;
  if (tex && fb_ram_width_ == width && fb_ram_height_ == height &&
      fb_ram_content_hash_ == hash) {
    return fb_ram_texture_;  // unchanged frame (video below refresh rate).
  }
  auto* provider =
      static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider());
  id<MTLDevice> device =
      provider ? (__bridge id<MTLDevice>)provider->device() : nil;
  if (!device) {
    return nullptr;
  }
  if (!tex || fb_ram_width_ != width || fb_ram_height_ != height) {
    if (fb_ram_texture_) {
      CFRelease(fb_ram_texture_);
      fb_ram_texture_ = nullptr;
    }
    MTLTextureDescriptor* desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                     width:width
                                    height:height
                                 mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    tex = [device newTextureWithDescriptor:desc];
    if (!tex) {
      return nullptr;
    }
    tex.label = @"cp:ram-frontbuffer";
    fb_ram_texture_ = (__bridge_retained void*)tex;
    fb_ram_width_ = width;
    fb_ram_height_ = height;
  }
  fb_ram_content_hash_ = hash;
  // Untile guest RAM -> linear RGBA. GPU resolve destinations carry their
  // exact endian / copy_dest_swap packing, which is reversed here. Buffers
  // without a recorded resolve layout are CPU-produced scanout (FMV) in
  // [A][R][G][B] byte order, retained via the legacy rotate-right-8 path.
  std::vector<uint32_t> linear(size_t(width) * height);
  uint32_t* out = linear.data();
  auto untile_row = [&](size_t y) {
    for (uint32_t x = 0; x < width; ++x) {
      uint32_t off = uint32_t(texture_address::Tiled2D(
          int32_t(x), int32_t(y), pitch_aligned, 2));
      uint32_t v;
      std::memcpy(&v, guest + off, 4);
      if (has_resolve_layout) {
        if (resolve_layout.endian <=
            uint32_t(xenos::Endian128::k16in32)) {
          v = xenos::GpuSwapInline(
              v, xenos::Endian(resolve_layout.endian));
        }
        if (resolve_layout.swap_rb) {
          v = (v & 0xFF00FF00u) | ((v & 0xFFu) << 16) |
              ((v >> 16) & 0xFFu);
        }
        out[y * width + x] = v;
      } else {
        out[y * width + x] = (v >> 8) | (v << 24);
      }
    }
  };
  dispatch_apply(height, DISPATCH_APPLY_AUTO,
                 ^(size_t y) { untile_row(y); });
  [tex replaceRegion:MTLRegionMake2D(0, 0, width, height)
         mipmapLevel:0
           withBytes:linear.data()
         bytesPerRow:size_t(width) * 4];
  static uint32_t s_fb_ram_logs = 0;
  if (s_fb_ram_logs++ < 8) {
    XELOGI("MetalCommandProcessor: RAM frontbuffer present {}x{} @ {:08X}",
           width, height, base);
  }
  return fb_ram_texture_;
}

// Stage-1 widening (optimize-metal-gpu-resident-resolve-coherence): route
// eligibility for one binding. The promoted RGBA8 class keeps its exact
// predicates (and the signed corridor, applied by the callers); every other
// table format routes both signs on the shared shape rules.
bool MetalCommandProcessor::SharedRouteEligible(
    const xenos::xe_gpu_texture_fetch_t& fetch_in, bool is_signed,
    uint32_t width, uint32_t height, uint32_t pitch_texels,
    bool* corridor_required_out) {
  // A raw minimum level above the maximum (Banjo's 512x512 k_8 fetches: min 1,
  // max 0) is one level by GetSubresourcesFromFetchConstant: the base when the
  // fetch has no mip page, else mip `min` alone. The cache key and the sampler
  // already take those levels; the predicates below read the raw fields and
  // refused both shapes, leaving each such draw on the CPU-wait path (M1 Max:
  // 11k blocked fetches, Banjo 20 fps; routed, 0 and 30 fps).
  // XE_METAL_TEX_ROUTE_INVERTED_MIPS=0 restores the refusal.
  static const bool s_inverted_mips = [] {
    const char* v = std::getenv("XE_METAL_TEX_ROUTE_INVERTED_MIPS");
    return !(v && v[0] == '0' && !v[1]);
  }();
  xenos::xe_gpu_texture_fetch_t fetch = fetch_in;
  if (s_inverted_mips && fetch.mip_min_level > fetch.mip_max_level) {
    uint32_t min_level = 0, max_level = 0;
    texture_util::GetSubresourcesFromFetchConstant(
        fetch_in, nullptr, nullptr, nullptr, nullptr, nullptr, &min_level,
        &max_level);
    fetch.mip_min_level = min_level;
    fetch.mip_max_level = max_level;
  }
  const bool rgba8_class =
      fetch.format == xenos::TextureFormat::k_8_8_8_8 ||
      fetch.format == xenos::TextureFormat::k_8_8_8_8_AS_16_16_16_16;
  // The signed-RGBA8 corridor is lifted by default since the 2026-09-27
  // counted gate (every signed RGBA8 fetch routes, not only those overlapping
  // a pending GPU-current record; the SF4 4942 drift is 16 px / MAE 0.0025).
  // XE_METAL_TEX_ROUTE_SIGNED_ALL=0 restores the corridor.
  static const bool s_signed_all = [] {
    const char* v = std::getenv("XE_METAL_TEX_ROUTE_SIGNED_ALL");
    return !(v && v[0] == '0' && !v[1]);
  }();
  if (corridor_required_out) {
    *corridor_required_out = rgba8_class && is_signed && !s_signed_all;
  }
  // Stacked RGBA8 is outside the strict class (single-slice direct loads)
  // and takes the generic family route like every other stacked format.
  // The strict RGBA8 class is the tiled 2D promotion; a linear or cube RGBA8
  // fetch takes the general predicates (family loaders) like any other
  // format, else it stayed on the legacy cache (RE5's cube map 2026-10-16).
  const bool rgba8_general =
      !fetch.tiled ||
      fetch.dimension == xenos::DataDimension::kCube ||
      fetch.dimension == xenos::DataDimension::k3D;
  if (rgba8_class && !rgba8_general && !fetch.stacked) {
    if (is_signed) {
      if (metal::IsStrictRgba8SignedRouteEligible(fetch, width, height,
                                                  pitch_texels)) {
        return true;
      }
      // Signed mipped RGBA8: served as a Snorm view of the mipped texture,
      // the same as the unsigned mipped class, once the corridor is lifted.
      return s_signed_all &&
             metal::IsSharedRouteMipEligible(fetch, true, width, height,
                                             pitch_texels);
    }
    return metal::IsStrictRgba8RouteEligible(fetch, false, width, height,
                                             pitch_texels) ||
           metal::IsStrictRgba8MipRouteEligible(fetch, false, width, height,
                                                pitch_texels);
  }
  return metal::IsSharedRouteEligible(fetch, is_signed, width, height,
                                      pitch_texels) ||
         metal::IsSharedRouteMipEligible(fetch, is_signed, width, height,
                                         pitch_texels);
}

bool MetalCommandProcessor::FetchOverlapsPendingGpuCurrent(
    const xenos::xe_gpu_texture_fetch_t& fetch) {
  if (pending_writebacks_.empty() && pending_memexports_.empty()) {
    return false;
  }
  metal::FetchGuestRanges rng = ComputeFetchGuestRanges(fetch);
  auto base_range = metal::GuestRange::FromBounds(rng.base_begin,
                                                  rng.base_end);
  auto mip_range = metal::GuestRange::FromBounds(rng.mip_begin, rng.mip_end);
  auto overlaps = [&](uint32_t base, uint32_t length) {
    auto pr = metal::GuestRange::FromBaseLength(base, length);
    if (!pr) {
      return false;
    }
    return (base_range && pr->Overlaps(*base_range)) ||
           (mip_range && pr->Overlaps(*mip_range));
  };
  for (const PendingWriteback& pending : pending_writebacks_) {
    if (pending.gpu_current &&
        overlaps(pending.guest_addr, pending.range_bytes())) {
      return true;
    }
  }
  // Memexport records are buffer-resident like GPU-current resolves and are
  // ordering-servable (order_memexport_producers): a signed fetch covered by
  // MEMEXPORT ordering that dropped to the legacy RAM path here would read
  // unconverged bytes with the wait elided.
  for (const PendingMemexport& pending : pending_memexports_) {
    if (overlaps(pending.base_address, pending.size_bytes)) {
      return true;
    }
  }
  return false;
}

void MetalCommandProcessor::SnapshotPendingProducersInto(
    std::vector<metal::PendingProducer>& out, std::vector<metal::PendingProducer>& scratch) const {
  // Same records and order as SnapshotPendingProducers, without allocating
  // once the vectors have grown: each queue is appended in registration
  // order, so a stable two-way merge by sequence reproduces the stable sort
  // (which remains the fallback when a queue is out of order). `scratch`
  // holds the writebacks, then the memexports after them.
  scratch.clear();
  bool sorted = true;
  for (const PendingWriteback& wb : pending_writebacks_) {
    auto range = metal::GuestRange::FromBaseLength(wb.guest_addr, wb.range_bytes());
    if (range) {
      if (!scratch.empty() && scratch.back().sequence > wb.authority_sequence) {
        sorted = false;
      }
      scratch.push_back({*range,
                         wb.gpu_current ? metal::TransitState::kGpuCurrentShared
                                        : metal::TransitState::kPendingResolve,
                         wb.submission, wb.authority_sequence});
    }
  }
  const size_t writebacks = scratch.size();
  for (const PendingMemexport& me : pending_memexports_) {
    auto range = metal::GuestRange::FromBaseLength(me.base_address, me.size_bytes);
    if (range) {
      if (scratch.size() > writebacks && scratch.back().sequence > me.authority_sequence) {
        sorted = false;
      }
      scratch.push_back(
          {*range, metal::TransitState::kPendingMemexport, me.submission, me.authority_sequence});
    }
  }
  auto by_sequence = [](const metal::PendingProducer& a, const metal::PendingProducer& b) {
    return a.sequence < b.sequence;
  };
  out.clear();
  if (sorted) {
    std::merge(scratch.begin(), scratch.begin() + writebacks, scratch.begin() + writebacks,
               scratch.end(), std::back_inserter(out), by_sequence);
  } else {
    out.assign(scratch.begin(), scratch.end());
    std::stable_sort(out.begin(), out.end(), by_sequence);
  }
}

std::vector<metal::PendingProducer>
MetalCommandProcessor::SnapshotPendingProducers() const {
  // Non-owning read of the two existing pending-producer queues into the
  // device-free authority vocabulary. Ranges are normalized/clamped by
  // GuestRange; a record whose extent has no in-bounds byte is skipped (it can
  // never be a real dependency). The existing records carry one cross-kind
  // registration sequence so the seam sees chronological producer order even
  // though the two backing queues are stored and drained separately.
  std::vector<metal::PendingProducer> producers;
  producers.reserve(pending_writebacks_.size() + pending_memexports_.size());
  for (const PendingWriteback& wb : pending_writebacks_) {
    auto range = metal::GuestRange::FromBaseLength(wb.guest_addr,
                                                   wb.range_bytes());
    if (range) {
      // Stage B: a record whose bytes the GPU scatter already placed in the
      // shared buffer is GPU-current, not merely pending. It still owes RAM
      // its bytes -- only its publication method and who may skip waiting for
      // it differ.
      producers.push_back({*range,
                           wb.gpu_current
                               ? metal::TransitState::kGpuCurrentShared
                               : metal::TransitState::kPendingResolve,
                           wb.submission, wb.authority_sequence});
    }
  }
  for (const PendingMemexport& me : pending_memexports_) {
    auto range =
        metal::GuestRange::FromBaseLength(me.base_address, me.size_bytes);
    if (range) {
      producers.push_back({*range, metal::TransitState::kPendingMemexport,
                           me.submission, me.authority_sequence});
    }
  }
  std::stable_sort(producers.begin(), producers.end(),
                   [](const metal::PendingProducer& a,
                      const metal::PendingProducer& b) {
                     return a.sequence < b.sequence;
                   });
  return producers;
}

namespace {

inline void SetPageRangeBits(std::array<uint64_t, 128>& bits, uint32_t first,
                             uint32_t last) {
  if (first >= 8192u || first > last) {
    return;
  }
  if (last >= 8192u) {
    last = 8191u;
  }
  const uint32_t w0 = first >> 6;
  const uint32_t w1 = last >> 6;
  const uint64_t lo_mask = ~uint64_t(0) << (first & 63u);
  const uint64_t hi_mask = ~uint64_t(0) >> (63u - (last & 63u));
  if (w0 == w1) {
    bits[w0] |= lo_mask & hi_mask;
  } else {
    bits[w0] |= lo_mask;
    for (uint32_t w = w0 + 1u; w < w1; ++w) {
      bits[w] = ~uint64_t(0);
    }
    bits[w1] |= hi_mask;
  }
}

inline bool AnyPageRangeBitSet(const std::array<uint64_t, 128>& bits,
                               uint32_t first, uint32_t last) {
  if (first >= 8192u || first > last) {
    return false;
  }
  if (last >= 8192u) {
    last = 8191u;
  }
  const uint32_t w0 = first >> 6;
  const uint32_t w1 = last >> 6;
  const uint64_t lo_mask = ~uint64_t(0) << (first & 63u);
  const uint64_t hi_mask = ~uint64_t(0) >> (63u - (last & 63u));
  if (w0 == w1) {
    return (bits[w0] & (lo_mask & hi_mask)) != 0;
  }
  if (bits[w0] & lo_mask) {
    return true;
  }
  for (uint32_t w = w0 + 1u; w < w1; ++w) {
    if (bits[w]) {
      return true;
    }
  }
  return (bits[w1] & hi_mask) != 0;
}

template <typename Fn>
inline void ForEachSetPageInRange(const std::array<uint64_t, 128>& bits,
                                  uint32_t first, uint32_t last, Fn&& fn) {
  if (first >= 8192u || first > last) {
    return;
  }
  if (last >= 8192u) {
    last = 8191u;
  }
  const uint32_t w0 = first >> 6;
  const uint32_t w1 = last >> 6;
  const uint64_t lo_mask = ~uint64_t(0) << (first & 63u);
  const uint64_t hi_mask = ~uint64_t(0) >> (63u - (last & 63u));
  for (uint32_t w = w0; w <= w1; ++w) {
    uint64_t mask = ~uint64_t(0);
    if (w == w0) {
      mask &= lo_mask;
    }
    if (w == w1) {
      mask &= hi_mask;
    }
    uint64_t m = bits[w] & mask;
    while (m) {
      const uint32_t page = (w << 6) + uint32_t(__builtin_ctzll(m));
      m &= m - 1u;
      fn(page);
    }
  }
}

}  // namespace

bool MetalCommandProcessor::IndexRangeOverlapsProducers(
    uint32_t start, uint32_t end, bool gpu_current_writebacks,
    bool memexports) const {
  if (end <= start) {
    return false;
  }
  EnsureProducerIndex();
  const ProducerIndex& index = producer_index_;
  if (index.producers.empty()) {
    return false;
  }
  const uint32_t first = start >> 16;
  uint32_t last = (end - 1u) >> 16;
  if (first >= 8192u) {
    return false;
  }
  if (last >= 8192u) {
    last = 8191u;
  }
  static const bool s_kind_bitmaps = [] {
    const char* v = std::getenv("XE_METAL_KIND_PAGE_BITMAPS");
    return !(v && v[0] == '0' && !v[1]);
  }();
  const uint32_t w0 = first >> 6;
  const uint32_t w1 = last >> 6;
  const uint64_t lo_mask = ~uint64_t(0) << (first & 63u);
  const uint64_t hi_mask = ~uint64_t(0) >> (63u - (last & 63u));
  const uint32_t mask_words = index.mask_words;
  for (uint32_t w = w0; w <= w1; ++w) {
    uint64_t range_mask = ~uint64_t(0);
    if (w == w0) {
      range_mask &= lo_mask;
    }
    if (w == w1) {
      range_mask &= hi_mask;
    }
    uint64_t occupied;
    if (s_kind_bitmaps) {
      occupied =
          (gpu_current_writebacks ? index.pages_gpu_current[w] : 0) |
          (memexports ? index.pages_memexport[w] : 0);
    } else {
      occupied = index.pages[w];
    }
    uint64_t m = occupied & range_mask;
    while (m) {
      const uint32_t page = (w << 6) + uint32_t(__builtin_ctzll(m));
      m &= m - 1u;
      if (mask_words) {
        const uint64_t* pmask =
            index.page_masks.data() +
            size_t(index.page_mask_slot[page]) * mask_words;
        for (uint32_t pw = 0; pw < mask_words; ++pw) {
          uint64_t pbits = pmask[pw];
          while (pbits) {
            const uint32_t idx = (pw << 6) + uint32_t(__builtin_ctzll(pbits));
            pbits &= pbits - 1u;
            const metal::PendingProducer& p = index.producers[idx];
            const bool kind_ok =
                (gpu_current_writebacks &&
                 p.state == metal::TransitState::kGpuCurrentShared) ||
                (memexports &&
                 p.state == metal::TransitState::kPendingMemexport);
            if (kind_ok && p.range.start() < end && p.range.end() > start) {
              return true;
            }
          }
        }
      } else {
        for (uint32_t k = index.page_begin[page]; k < index.page_end[page];
             ++k) {
          const metal::PendingProducer& p =
              index.producers[index.page_entries[k]];
          const bool kind_ok =
              (gpu_current_writebacks &&
               p.state == metal::TransitState::kGpuCurrentShared) ||
              (memexports &&
               p.state == metal::TransitState::kPendingMemexport);
          if (kind_ok && p.range.start() < end && p.range.end() > start) {
            return true;
          }
        }
      }
    }
  }
  return false;
}

void MetalCommandProcessor::EnsureProducerIndex() const {
  ProducerIndex& index = producer_index_;
  if (!index.valid || index.writebacks != pending_writebacks_.size() ||
      index.memexports != pending_memexports_.size() ||
      index.sequence != memory_authority_sequence_) {
    // XE_METAL_LEAN_INDEX_REBUILD=0 restores the allocating snapshot. The
    // index rebuilds ~65 times per Red Dead frame (every registration and
    // retirement); the lean path reuses the vectors and merges the two
    // queues, each already in registration order, instead of stable-sorting
    SnapshotPendingProducersInto(index.producers, index.snapshot_scratch);
    index.pages.fill(0);
    index.pages_gpu_current.fill(0);
    index.pages_memexport.fill(0);
    index.closure_ready = 0;
    index.mask_words = 0;
    if (index.producers.empty()) {
      index.page_entries.clear();
      index.writebacks = pending_writebacks_.size();
      index.memexports = pending_memexports_.size();
      index.sequence = memory_authority_sequence_;
      index.valid = true;
      ++index.rebuilds;
      return;
    }
    const bool use_masks =
        ClosureBitsEnabled() && index.producers.size() <= 1024u;
    if (use_masks) {
      // Bitset-only index: skips CSR page_begin/page_end/page_entries and
      // per-producer stamp vectors completely (~50% less rebuild work).
      for (const metal::PendingProducer& p : index.producers) {
        if (!p.range.length()) {
          continue;
        }
        const uint32_t first = p.range.start() >> 16;
        const uint32_t last = (p.range.end() - 1u) >> 16;
        SetPageRangeBits(index.pages, first, last);
        if (p.state == metal::TransitState::kGpuCurrentShared) {
          SetPageRangeBits(index.pages_gpu_current, first, last);
        } else if (p.state == metal::TransitState::kPendingMemexport) {
          SetPageRangeBits(index.pages_memexport, first, last);
        }
      }
      const uint32_t words = uint32_t((index.producers.size() + 63u) / 64u);
      if (index.page_mask_slot.size() != 8192u) {
        index.page_mask_slot.assign(8192u, 0);
      }
      uint32_t slots = 0;
      for (uint32_t word = 0; word < 128u; ++word) {
        uint64_t bits = index.pages[word];
        while (bits) {
          index.page_mask_slot[(word << 6) + uint32_t(__builtin_ctzll(bits))] =
              slots++;
          bits &= bits - 1u;
        }
      }
      index.page_masks.assign(size_t(slots) * words, 0);
      for (size_t i = 0; i < index.producers.size(); ++i) {
        const metal::PendingProducer& p = index.producers[i];
        if (!p.range.length()) {
          continue;
        }
        const uint32_t first = p.range.start() >> 16;
        const uint32_t last = std::min((p.range.end() - 1u) >> 16, 8191u);
        const uint64_t pbit = uint64_t(1) << (i & 63u);
        const size_t woff = i >> 6;
        for (uint32_t page = first; page <= last; ++page) {
          index.page_masks[size_t(index.page_mask_slot[page]) * words + woff] |=
              pbit;
        }
      }
      index.candidate_bits.resize(words);
      index.mask_words = words;
      index.page_entries.clear();
    } else {
      if (index.page_begin.size() != 8192u) {
        index.page_begin.assign(8192u, 0);
        index.page_end.assign(8192u, 0);
      }
      // Count per occupied page (page_end is the counter, zeroed when the
      // page's bit is first set in this rebuild).
      for (const metal::PendingProducer& p : index.producers) {
        if (!p.range.length()) {
          continue;
        }
        const uint32_t first = p.range.start() >> 16;
        const uint32_t last = (p.range.end() - 1u) >> 16;
        std::array<uint64_t, 128>* kind_pages =
            p.state == metal::TransitState::kGpuCurrentShared
                ? &index.pages_gpu_current
            : p.state == metal::TransitState::kPendingMemexport
                ? &index.pages_memexport
                : nullptr;
        for (uint32_t page = first; page <= last && page < 8192u; ++page) {
          const uint64_t bit = uint64_t(1) << (page & 63u);
          if (!(index.pages[page >> 6] & bit)) {
            index.pages[page >> 6] |= bit;
            index.page_end[page] = 0;
          }
          if (kind_pages) {
            (*kind_pages)[page >> 6] |= bit;
          }
          ++index.page_end[page];
        }
      }
      // Ranges in ascending page order (the dense CSR's layout), then fill in
      // producer order so each page's list keeps registration order.
      uint32_t entry_count = 0;
      for (uint32_t word = 0; word < 128u; ++word) {
        uint64_t bits = index.pages[word];
        while (bits) {
          const uint32_t page = word * 64u + uint32_t(__builtin_ctzll(bits));
          bits &= bits - 1u;
          const uint32_t count = index.page_end[page];
          index.page_begin[page] = entry_count;
          index.page_end[page] = entry_count;
          entry_count += count;
        }
      }
      index.page_entries.assign(entry_count, 0);
      {
        const size_t count = std::min<size_t>(index.producers.size(), 65535);
        for (size_t i = 0; i < count; ++i) {
          const metal::PendingProducer& p = index.producers[i];
          if (!p.range.length()) {
            continue;
          }
          const uint32_t first = p.range.start() >> 16;
          const uint32_t last = (p.range.end() - 1u) >> 16;
          for (uint32_t page = first; page <= last && page < 8192u; ++page) {
            index.page_entries[index.page_end[page]++] = uint16_t(i);
          }
        }
      }
      index.candidate_stamp.assign(index.producers.size(), 0);
      index.selected_stamp.assign(index.producers.size(), 0);
      index.query_stamp = 0;
    }
    index.writebacks = pending_writebacks_.size();
    index.memexports = pending_memexports_.size();
    index.sequence = memory_authority_sequence_;
    index.valid = true;
    ++index.rebuilds;
  }
}

const std::vector<metal::PendingProducer>&
MetalCommandProcessor::IndexedPendingProducers(
    bool* any_page_hit, const metal::ConsumerRequest& request) const {
  EnsureProducerIndex();
  ProducerIndex& index = producer_index_;
  ++index.queries;
  bool hit = false;
  if (!index.producers.empty()) {
    auto scan = [&](const metal::GuestRangeSet& set) {
      for (const metal::GuestRange& r : set.ranges()) {
        if (hit || !r.length()) {
          continue;
        }
        if (AnyPageRangeBitSet(index.pages, r.start() >> 16,
                               (r.end() - 1u) >> 16)) {
          hit = true;
          break;
        }
      }
    };
    scan(request.resolve_ranges);
    if (!hit) {
      scan(request.memexport_ranges);
    }
  }
  if (!hit) {
    ++index.fast_empty;
  }
  if (SeamTimingEnabled() && (index.queries & 65535) == 0) {
    XELOGI("MetalProducerIndex: queries={} fast-empty={} indexed={} "
           "memo-hits={} rebuilds={} pending={} verify-mismatches={} "
           "page-entries={} seed-steps={} closure-steps={} selected={}",
           index.queries, index.fast_empty, index.indexed_decisions,
           index.memo_hits, index.rebuilds, index.producers.size(),
           index.verify_mismatches, index.page_entries.size(),
           index.seed_steps, index.closure_steps, index.selected_total);
  }
  *any_page_hit = hit;
  return index.producers;
}

bool MetalCommandProcessor::HostReadFastEnabled() {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_HOSTREAD_FAST");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return s_enabled;
}

bool MetalCommandProcessor::EncoderDedupeEnabled() {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_ENCODER_DEDUPE");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return s_enabled;
}

bool MetalCommandProcessor::StateDedupeEnabled() {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_STATE_DEDUPE");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return s_enabled;
}

void MetalCommandProcessor::ResetEncoderDedupe() {
  encoder_fixed_state_ = EncoderFixedState{};
  encoder_declared_resources_.Clear();
  encoder_heaps_declared_ = 0;
  encoder_heap_stages_ = 0;
  encoder_static_stages_ = 0;
  encoder_static_uav_stages_ = 0;
  encoder_static_ab_ = nullptr;
  encoder_static_ab_stages_ = 0;
  sysconst_fast_.valid = false;
  for (auto& stage : encoder_buffer_binds_) {
    for (EncoderBufferBind& bind : stage) {
      bind = EncoderBufferBind{};
    }
  }
}

bool MetalCommandProcessor::LeanDecisionEnabled() {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_LEAN_DECISION");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return s_enabled;
}

// One-entry memo over the indexed decision. Its inputs are the request, the
// index snapshot (rebuilt whenever a producer registers or retires or the
// memory authority sequence moves; `rebuilds` counts the snapshots) and the
// completed submission, so an equal key returns the identical decision.
// Burnout: ~7,700 draws a frame, consecutive draws asking about the same
// texture ranges, the per-page producer walk ~4.5% of the command-processor
// thread (2026-10-18 line profile). XE_METAL_DECISION_MEMO=0 disables.
bool MetalCommandProcessor::ClosureBitsEnabled() {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_CLOSURE_BITS");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return s_enabled;
}

const metal::ConsumerDecision& MetalCommandProcessor::DecideConsumerIndexed(
    metal::ConsumerKind consumer, const metal::ConsumerRequest& request,
    uint64_t completed_submission) const {
  static const bool s_memo = [] {
    const char* v = std::getenv("XE_METAL_DECISION_MEMO");
    return !(v && v[0] == '0' && !v[1]);
  }();
  ProducerIndex& index = producer_index_;
  if (!s_memo) {
    index.scratch_decision =
        DecideConsumerIndexedImpl(consumer, request, completed_submission);
    return index.scratch_decision;
  }
  auto same_ranges = [](const std::vector<metal::GuestRange>& cached,
                        const metal::GuestRangeSet& set) {
    const std::vector<metal::GuestRange>& ranges = set.ranges();
    if (cached.size() != ranges.size()) {
      return false;
    }
    for (size_t i = 0; i < ranges.size(); ++i) {
      if (cached[i].start() != ranges[i].start() ||
          cached[i].end() != ranges[i].end()) {
        return false;
      }
    }
    return true;
  };
  for (uint32_t i = 0; i < ProducerIndex::kDecisionMemoEntries; ++i) {
    const ProducerIndex::DecisionMemo& memo = index.memo[i];
    if (memo.valid && memo.rebuilds == index.rebuilds &&
        memo.completed == completed_submission && memo.consumer == consumer &&
        memo.access == request.access &&
        memo.order_memexport_producers == request.order_memexport_producers &&
        same_ranges(memo.resolve_ranges, request.resolve_ranges) &&
        same_ranges(memo.memexport_ranges, request.memexport_ranges)) {
      ++index.memo_hits;
      return memo.decision;
    }
  }
  ProducerIndex::DecisionMemo& slot =
      index.memo[index.memo_next++ % ProducerIndex::kDecisionMemoEntries];
  slot.valid = true;
  slot.rebuilds = index.rebuilds;
  slot.completed = completed_submission;
  slot.consumer = consumer;
  slot.access = request.access;
  slot.order_memexport_producers = request.order_memexport_producers;
  slot.resolve_ranges = request.resolve_ranges.ranges();
  slot.memexport_ranges = request.memexport_ranges.ranges();
  slot.decision =
      DecideConsumerIndexedImpl(consumer, request, completed_submission);
  return slot.decision;
}

metal::ConsumerDecision MetalCommandProcessor::DecideConsumerIndexedImpl(
    metal::ConsumerKind consumer, const metal::ConsumerRequest& request,
    uint64_t completed_submission) const {
  ProducerIndex& index = producer_index_;
  const std::vector<metal::PendingProducer>& producers = index.producers;
  metal::ConsumerDecision decision;
  decision.consumer = consumer;
  // `requested` has no production reader (only the pure DecideConsumer's
  // conformance cases inspect it); building it copied and sorted the
  // request's ranges on every query. XE_METAL_LEAN_DECISION=0 restores it.
  if (!LeanDecisionEnabled()) {
    decision.requested = request.Combined();
  }
  decision.revalidate_gpu_bytes = metal::ConsumerReadsSharedBuffer(consumer);
  if (producers.empty()) {
    return decision;
  }
  const uint32_t mask_words = index.mask_words;
  uint32_t stamp = 0;
  if (!mask_words) {
    if (++index.query_stamp == 0) {
      std::fill(index.candidate_stamp.begin(), index.candidate_stamp.end(), 0);
      std::fill(index.selected_stamp.begin(), index.selected_stamp.end(), 0);
      index.query_stamp = 1;
    }
    stamp = index.query_stamp;
  }
  // Producers sharing a page with [start, end): the superset of every
  // producer whose range overlaps it.
  auto for_each_candidate = [&](uint32_t start, uint32_t end, auto&& fn) {
    if (end <= start) {
      return;
    }
    ForEachSetPageInRange(
        index.pages, start >> 16, (end - 1u) >> 16, [&](uint32_t page) {
          if (mask_words) {
            const uint64_t* mask =
                index.page_masks.data() +
                size_t(index.page_mask_slot[page]) * mask_words;
            for (uint32_t w = 0; w < mask_words; ++w) {
              uint64_t bits = mask[w];
              while (bits) {
                const uint32_t i = (w << 6) + uint32_t(__builtin_ctzll(bits));
                bits &= bits - 1u;
                fn(i);
              }
            }
          } else {
            for (uint32_t k = index.page_begin[page]; k < index.page_end[page];
                 ++k) {
              fn(index.page_entries[k]);
            }
          }
        });
  };
  std::vector<uint32_t>& frontier = index.frontier_scratch;
  frontier.clear();
  // Seed: producers intersecting the request (state-specific ranges).
  auto seed_from = [&](const metal::GuestRangeSet& set) {
    if (mask_words) {
      uint64_t* cand = index.candidate_bits.data();
      for (const metal::GuestRange& r : set.ranges()) {
        if (!r.length()) {
          continue;
        }
        ForEachSetPageInRange(
            index.pages, r.start() >> 16, (r.end() - 1u) >> 16,
            [&](uint32_t page) {
              const uint64_t* mask =
                  index.page_masks.data() +
                  size_t(index.page_mask_slot[page]) * mask_words;
              for (uint32_t w = 0; w < mask_words; ++w) {
                cand[w] |= mask[w];
              }
            });
      }
      return;
    }
    for (const metal::GuestRange& r : set.ranges()) {
      for_each_candidate(r.start(), r.end(), [&](uint32_t i) {
        if (index.candidate_stamp[i] == stamp) {
          return;  // already examined for this query
        }
        index.candidate_stamp[i] = stamp;
        const metal::PendingProducer& producer = producers[i];
        if (request.ForProducer(producer.state).OverlapsAny(producer.range)) {
          index.selected_stamp[i] = stamp;
          frontier.push_back(i);
        }
      });
    }
  };
  // Both range sets usually name the same pages (every RAM-backed fetch adds
  // its ranges to both), so walk the page-interval union once instead of
  // each set in turn: the page walk and the per-page "already examined"
  // checks were ~6% of Red Dead's command-processor thread. Every candidate
  // still meets the same state-specific overlap test, and the frontier is
  // sorted below, so the decision is identical
  // (XE_METAL_PRODUCER_INDEX_VERIFY=1 checks it). XE_METAL_SEED_PAGE_UNION=0
  // walks the two sets separately.
  static const bool s_seed_union = [] {
    const char* v = std::getenv("XE_METAL_SEED_PAGE_UNION");
    return !(v && v[0] == '0' && !v[1]);
  }();
  if (s_seed_union) {
    std::vector<std::pair<uint32_t, uint32_t>>& spans = index.seed_spans;
    spans.clear();
    auto add_spans = [&](const metal::GuestRangeSet& set) {
      for (const metal::GuestRange& r : set.ranges()) {
        if (r.end() > r.start()) {
          spans.emplace_back(r.start() >> 16, (r.end() - 1u) >> 16);
        }
      }
    };
    add_spans(request.resolve_ranges);
    const size_t first_set_end = spans.size();
    add_spans(request.memexport_ranges);
    if (spans.size() <= 16u) {
      std::sort(spans.begin(), spans.end());
    } else {
      const auto middle = spans.begin() + ptrdiff_t(first_set_end);
      if (std::is_sorted(spans.begin(), middle) &&
          std::is_sorted(middle, spans.end())) {
        std::inplace_merge(spans.begin(), middle, spans.end());
      } else {
        std::sort(spans.begin(), spans.end());
      }
    }
    uint32_t cur_first = 0, cur_last = 0;
    bool have = false;
    if (mask_words) {
      std::fill(index.candidate_bits.begin(), index.candidate_bits.end(), 0);
    }
    auto walk = [&](uint32_t first, uint32_t last) {
      if (mask_words) {
        uint64_t* cand = index.candidate_bits.data();
        ForEachSetPageInRange(index.pages, first, last, [&](uint32_t page) {
          const uint64_t* mask =
              index.page_masks.data() +
              size_t(index.page_mask_slot[page]) * mask_words;
          for (uint32_t w = 0; w < mask_words; ++w) {
            cand[w] |= mask[w];
          }
        });
        return;
      }
      ForEachSetPageInRange(index.pages, first, last, [&](uint32_t page) {
        index.seed_steps += index.page_end[page] - index.page_begin[page];
        for (uint32_t k = index.page_begin[page]; k < index.page_end[page];
             ++k) {
          const uint32_t i = index.page_entries[k];
          if (index.candidate_stamp[i] == stamp) {
            continue;
          }
          index.candidate_stamp[i] = stamp;
          const metal::PendingProducer& producer = producers[i];
          if (request.ForProducer(producer.state).OverlapsAny(producer.range)) {
            index.selected_stamp[i] = stamp;
            frontier.push_back(i);
          }
        }
      });
    };
    for (const auto& [first, last] : spans) {
      if (have && first <= cur_last + 1) {
        cur_last = std::max(cur_last, last);
        continue;
      }
      if (have) {
        walk(cur_first, cur_last);
      }
      cur_first = first;
      cur_last = last;
      have = true;
    }
    if (have) {
      walk(cur_first, cur_last);
    }
    // Candidates in index order: the same records, tested once each.
    for (uint32_t w = 0; w < mask_words; ++w) {
      uint64_t bits = index.candidate_bits[w];
      while (bits) {
        const uint32_t i = w * 64u + uint32_t(__builtin_ctzll(bits));
        bits &= bits - 1u;
        ++index.seed_steps;
        const metal::PendingProducer& producer = producers[i];
        if (request.ForProducer(producer.state).OverlapsAny(producer.range)) {
          frontier.push_back(i);
        }
      }
    }
  } else {
    if (mask_words) {
      std::fill(index.candidate_bits.begin(), index.candidate_bits.end(), 0);
    }
    seed_from(request.resolve_ranges);
    seed_from(request.memexport_ranges);
    for (uint32_t w = 0; w < mask_words; ++w) {
      uint64_t bits = index.candidate_bits[w];
      while (bits) {
        const uint32_t i = w * 64u + uint32_t(__builtin_ctzll(bits));
        bits &= bits - 1u;
        ++index.seed_steps;
        const metal::PendingProducer& producer = producers[i];
        if (request.ForProducer(producer.state).OverlapsAny(producer.range)) {
          frontier.push_back(i);
        }
      }
    }
  }
  if (frontier.empty()) {
    return decision;
  }
  // Far Cry 2: ~100 pending records averaging 17 pages each, and a decision
  // selecting ~63 of them walked ~1,800 page entries for the closure below,
  // re-walked by the ~20 decisions between two rebuilds (2026-10-31
  // counters). The closure depends only on the snapshot, so build it once
  // per rebuild as bitsets and OR the seeds' closures. Index order is
  // sequence order, so the set bits in ascending order are the sorted
  // frontier. Up to 1024 records (128 bytes per closure); beyond that the
  // walk below. XE_METAL_CLOSURE_BITS=0 always walks (and drops the page
  // masks).
  if (ClosureBitsEnabled() && producers.size() <= 1024u) {
    const uint32_t words = uint32_t((producers.size() + 63u) / 64u);
    if (index.closure_ready == 0) {
      index.closure_words = words;
      index.closure_bits.resize(size_t(words) * producers.size());
      index.selected_bits.resize(words);
    }
    uint32_t newest_seed = 0;
    for (uint32_t i : frontier) {
      newest_seed = std::max(newest_seed, i);
    }
    while (index.closure_ready <= newest_seed) {
      const uint32_t n = index.closure_ready;
      uint64_t* own = index.closure_bits.data() + size_t(n) * words;
      std::fill(own, own + words, 0);
      own[n >> 6] |= uint64_t(1) << (n & 63u);
      const metal::PendingProducer& newer = producers[n];
      auto absorb = [&](uint32_t i) {
        ++index.closure_steps;
        // A record already in the closure brought its own closure with it.
        if (i >= n || (own[i >> 6] >> (i & 63u)) & 1u) {
          return;
        }
        const metal::PendingProducer& older = producers[i];
        if (older.sequence >= newer.sequence ||
            !older.range.Overlaps(newer.range)) {
          return;
        }
        const uint64_t* theirs = index.closure_bits.data() + size_t(i) * words;
        for (uint32_t w = 0; w <= (i >> 6); ++w) {
          own[w] |= theirs[w];
        }
      };
      if (index.mask_words == words && newer.range.length()) {
        // Older records sharing a page with `newer`, each tested once,
        // newest first so later absorbs are mostly already covered.
        uint64_t* cand = index.candidate_bits.data();
        std::fill(cand, cand + words, 0);
        const uint32_t first = newer.range.start() >> 16;
        const uint32_t last = (newer.range.end() - 1u) >> 16;
        for (uint32_t page = first; page <= last && page < 8192u; ++page) {
          const uint64_t* mask =
              index.page_masks.data() +
              size_t(index.page_mask_slot[page]) * words;
          for (uint32_t w = 0; w <= (n >> 6); ++w) {
            cand[w] |= mask[w];
          }
        }
        for (uint32_t w = (n >> 6) + 1; w-- > 0;) {
          uint64_t bits = cand[w];
          while (bits) {
            const uint32_t b = 63u - uint32_t(__builtin_clzll(bits));
            bits &= ~(uint64_t(1) << b);
            absorb(w * 64u + b);
          }
        }
      } else {
        for_each_candidate(newer.range.start(), newer.range.end(), absorb);
      }
      ++index.closure_ready;
    }
    uint64_t* sel = index.selected_bits.data();
    std::fill(sel, sel + words, 0);
    for (uint32_t i : frontier) {
      const uint64_t* theirs = index.closure_bits.data() + size_t(i) * words;
      for (uint32_t w = 0; w <= (i >> 6); ++w) {
        sel[w] |= theirs[w];
      }
    }
    frontier.clear();
    for (uint32_t w = 0; w < words; ++w) {
      uint64_t bits = sel[w];
      while (bits) {
        frontier.push_back(w * 64u + uint32_t(__builtin_ctzll(bits)));
        bits &= bits - 1u;
      }
    }
  } else {
    // Closure over older overlapping predecessors (same rule as DecideConsumer;
    // the candidates for `newer` are the producers sharing its pages).
    for (size_t f = 0; f < frontier.size(); ++f) {
      const metal::PendingProducer& newer = producers[frontier[f]];
      for_each_candidate(newer.range.start(), newer.range.end(), [&](uint32_t i) {
        ++index.closure_steps;
        if (index.selected_stamp[i] == stamp) {
          return;
        }
        const metal::PendingProducer& older = producers[i];
        if (older.sequence >= newer.sequence ||
            !older.range.Overlaps(newer.range)) {
          return;
        }
        index.selected_stamp[i] = stamp;
        frontier.push_back(i);
      });
    }
    std::sort(frontier.begin(), frontier.end());  // producers are sequence-sorted
  }
  index.selected_total += frontier.size();
  bool all_gpu_current = request.access == metal::ConsumerAccess::kSharedBuffer;
  for (uint32_t i : frontier) {
    if (!all_gpu_current) {
      break;
    }
    const metal::PendingProducer& p = producers[i];
    if (p.state == metal::TransitState::kGpuCurrentShared) {
      continue;
    }
    if (p.state == metal::TransitState::kPendingMemexport &&
        request.order_memexport_producers) {
      continue;
    }
    all_gpu_current = false;
  }
  decision.selected.reserve(frontier.size());
  for (uint32_t i : frontier) {
    const metal::PendingProducer& producer = producers[i];
    decision.selected.push_back(producer);
    if (all_gpu_current) {
      decision.requires_gpu_ordering = true;
      if (producer.submission > decision.max_order_submission) {
        decision.max_order_submission = producer.submission;
      }
      continue;
    }
    if (!metal::ProducerComplete(producer, completed_submission)) {
      decision.await = true;
      if (producer.submission > decision.max_wait_submission) {
        decision.max_wait_submission = producer.submission;
      }
    }
  }
  if (all_gpu_current) {
    decision.drain = false;
    decision.action = metal::AuthorityAction::kOrderAgainstGpuProducers;
  } else {
    decision.drain = true;
    decision.action = decision.await
                          ? metal::AuthorityAction::kAwaitProducer
                          : metal::AuthorityAction::kDrainMatchingRecords;
  }
  ++index.indexed_decisions;
  return decision;
}

const metal::ConsumerDecision&
MetalCommandProcessor::QueryPendingProducerDependencies(
    metal::ConsumerKind consumer,
    const metal::ConsumerRequest& request) const {
  // Task 4.1's one multi-range query. It selects only intersecting records
  // from the two existing producer queues and owns no authority state. The
  // caller executes the promoted one-boundary commit/wait and selective
  // drain policy for the returned decision.
  bool any_page_hit = false;
  IndexedPendingProducers(&any_page_hit, request);
  const uint64_t completed =
      completed_submission_.load(std::memory_order_acquire);
  if (!any_page_hit) {
    metal::ConsumerDecision& none = producer_index_.empty_decision;
    none.consumer = consumer;
    none.action = metal::AuthorityAction::kNoDependency;
    none.await = false;
    none.drain = false;
    none.revalidate_gpu_bytes = metal::ConsumerReadsSharedBuffer(consumer);
    none.max_wait_submission = 0;
    none.requires_gpu_ordering = false;
    none.max_order_submission = 0;
    none.selected.clear();
    if (!LeanDecisionEnabled()) {
      none.requested = request.Combined();
    }
    return none;
  }
  return DecideConsumerIndexed(consumer, request, completed);
}

void MetalCommandProcessor::DrainPendingMemexports(
    metal::MemexportBoundaryEvidence boundary_evidence, uint32_t filter_base,
    uint32_t filter_size, uint64_t filter_authority_sequence,
    uint64_t completed,
    std::vector<std::pair<uint32_t, uint32_t>>& published_ranges,
    metal::ProducerDrainOutcome& outcome) {
  auto filter_range =
      metal::GuestRange::FromBaseLength(filter_base, filter_size);
  auto in_filter = [&](uint32_t base, uint32_t size,
                       uint64_t authority_sequence) {
    if (filter_authority_sequence &&
        authority_sequence != filter_authority_sequence) {
      return false;
    }
    auto producer_range = metal::GuestRange::FromBaseLength(base, size);
    return filter_range && producer_range &&
           filter_range->Overlaps(*producer_range);
  };
  // Memexport drains first: exports are linear and already guest-endian in
  // the shared-memory buffer (MTLStorageModeShared), so RAM coherence is a
  // plain memcpy once the exporting submission has completed. Invalidate
  // cached texture uploads overlapping the range so the next fetch re-reads.
  if (!pending_memexports_.empty()) {
    std::vector<PendingMemexport> still_pending_exports;
    const bool exact_sequence = filter_authority_sequence != 0;
    auto export_begin = pending_memexports_.begin();
    auto export_end = pending_memexports_.end();
    if (exact_sequence) {
      export_begin = std::lower_bound(
          pending_memexports_.begin(), pending_memexports_.end(),
          filter_authority_sequence,
          [](const PendingMemexport& pending, uint64_t sequence) {
            return pending.authority_sequence < sequence;
          });
      export_end =
          export_begin != pending_memexports_.end() &&
                  export_begin->authority_sequence == filter_authority_sequence
              ? export_begin + 1
              : export_begin;
    } else {
      still_pending_exports.reserve(pending_memexports_.size());
    }
    bool retire_exact_export = false;
    id<MTLBuffer> me_shared_buffer = shared_memory_
                                         ? (__bridge id<MTLBuffer>)
                                               shared_memory_->GetCpuBuffer()
                                         : nil;
    const uint8_t* me_contents =
        static_cast<const uint8_t*>(me_shared_buffer.contents);
    MetalMemexportConvergenceTarget convergence_target(
        this, memory_, shared_memory_.get(), texture_cache_.get());
    for (auto export_it = export_begin; export_it != export_end; ++export_it) {
      const PendingMemexport& me = *export_it;
      // The completed-submission half of this test now lives in the shared
      // production gate (metal::ConvergeCompletedMemexportRam) so it is the
      // same code conformance runs. Only the queue-filter half is local.
      if (!in_filter(me.base_address, me.size_bytes, me.authority_sequence)) {
        if (!exact_sequence) {
          still_pending_exports.push_back(me);
        }
        continue;
      }
      std::optional<metal::GuestRange> range =
          metal::GuestRange::FromBaseLength(me.base_address, me.size_bytes);
      if (!range) {
        // Invalid decision (no in-bounds byte): unreachable in practice,
        // since both the destination-preparation and publication seams
        // already reject out-of-domain ranges before a record is
        // registered, but retain rather than drop so a record is never
        // silently discarded outside the explicit success path.
        if (!exact_sequence) {
          still_pending_exports.push_back(me);
        }
        continue;
      }
      if (shared_memory_) {
        shared_memory_->EnsureCpuCurrent(me.base_address, me.size_bytes);
      }
      bool me_log = false;
      uint32_t old_hash = 0, new_hash = 0;
      // The store-landing oracle below compares guest RAM against the shared
      // buffer. That comparison only carries information while the two are
      // DISTINCT allocations: when the buffer aliases guest RAM they are the
      // same bytes by construction, so equality says nothing about whether the
      // shader's stores landed and must not be reported as a failed store.
      const bool me_store_oracle_meaningful =
          shared_memory_ && !shared_memory_->is_zero_copy();
      // Routed through the typed task-3.3 convergence seam: exact
      // shared-buffer bytes -> RAM, no shared-buffer invalidation, and the
      // record is retired only when the copy itself reports success.
      metal::PendingProducer producer{*range,
                                      metal::TransitState::kPendingMemexport,
                                      me.submission, me.authority_sequence};
      // XE_METAL_MEMEXPORT_DRAIN_OWNED=0 restores whole-record copies of
      // armed records (diagnostic rollback).
      static const bool s_drain_owned_only = [] {
        const char* v = std::getenv("XE_METAL_MEMEXPORT_DRAIN_OWNED");
        return !(v && v[0] == '0' && !v[1]);
      }();
      std::vector<std::pair<uint32_t, uint32_t>> me_owned;
      if (s_drain_owned_only && me.lazy_armed) {
        lazy_publication_.OwnedRangesOf(me.authority_sequence, &me_owned);
        convergence_target.SetOwnedOnly(&me_owned);
        convergence_target.SetPreImage(me.base_address, me.pre_image.get());
      } else {
        convergence_target.SetOwnedOnly(nullptr);
        convergence_target.SetPreImage(0, nullptr);
      }
      // ONE gate, shared with conformance. A tagged record is decided by its
      // own submission -- the ordinary shape since the async promotion -- while
      // an untagged one (submission 0: the XE_METAL_ASYNC=0 rollback, an S7
      // kill switch, or a pre-submission registration) is publishable only
      // under the caller's synchronous-boundary evidence, which arrives as a
      // parameter and is never derived here.
      metal::GatedMemexportConvergence gated =
          metal::ConvergeCompletedMemexportRam(
              producer, completed, boundary_evidence, convergence_target,
              [&]() {
                // Pre-attempt observation. It runs INSIDE the gate, after a
                // completion proof and immediately before publication, because
                // it READS the GPU-written export bytes: sampling them for a
                // record that has not been proven final would report an
                // in-flight export as a failed store. The sampling counter
                // lives here too, so the sample rate counts publications rather
                // than gate consultations.
                static uint32_t s_me_drains = 0;
                // First 8, then a 3-drain sample every 512 (~once per 170
                // frames at 3 exports/frame) — steady-state gameplay content
                // stays observable.
                me_log = s_me_drains < 8 || (s_me_drains & 511) < 3;
                ++s_me_drains;
                if (!me_log || !me_contents || !me_store_oracle_meaningful) {
                  return;
                }
                // Store-landing oracle: if the buffer content equals the RAM it
                // was primed from, the shader's UAV stores never landed (silent
                // RAM->buffer->RAM round-trip) — a binding problem, not a
                // content problem. Read before the seam's copy so this never
                // races the convergence write into the same guest bytes.
                uint8_t* me_dest_peek =
                    memory_->TranslatePhysical<uint8_t*>(me.base_address);
                if (me_dest_peek) {
                  old_hash = xe_lineage_stridehash(me_dest_peek, me.size_bytes);
                }
                new_hash = xe_lineage_stridehash(me_contents + me.base_address,
                                                 me.size_bytes);
              });
      const metal::MemexportConvergenceResult& result = gated.result;
      if (!gated.retires()) {
        // Not published: a factual disagreement (or a producer whose finality
        // is not proven), not a silent drop -- retain the record for retry.
        if (!exact_sequence) {
          still_pending_exports.push_back(me);
        }
        if (!gated.attempted()) {
          // Bounded, and named. Reaching this from the normal consumer path
          // would mean the boundary evidence did not survive the threading, so
          // it is a warning rather than an expected state.
          static uint32_t s_ungated_exports = 0;
          if (s_ungated_exports++ < 8) {
            XELOGW(
                "MetalMemexport: {:08X}(+{}) not converged ({}, submission={} "
                "completed={} evidence={}); retained",
                me.base_address, me.size_bytes,
                metal::MemexportConvergenceGateName(gated.gate), me.submission,
                completed,
                metal::MemexportBoundaryEvidenceName(boundary_evidence));
          }
          continue;
        }
        static uint32_t s_failed_convergences = 0;
        if (s_failed_convergences++ < 8) {
          XELOGE(
              "MetalMemexport: convergence failed for {:08X}(+{}); "
              "retaining pending record for retry",
              me.base_address, me.size_bytes);
        }
        continue;
      }
      ++outcome.drained_records;
      ++outcome.memexport_records;
      if (me.lazy_armed) {
        lazy_publication_.Retire(me.authority_sequence);
      }
      published_ranges.emplace_back(me.base_address, me.size_bytes);
      outcome.invalidated_entries += result.invalidated_entries;
      // Guest-RAM write census (fix-replay-guest-ram-rollback 1.1). `copied`
      // is the factual byte count: 0 on an aliased backing (where the GPU
      // already wrote guest RAM directly), length on a mirror copy.
      static const bool s_ram_write_census =
          std::getenv("XE_GPU_RAM_WRITE_CENSUS") != nullptr;
      if (s_ram_write_census) {
        XELOGI(
            "RamWriteCensus writer=memexport base={:08X} len={} copied={} "
            "swap={}",
            me.base_address, me.size_bytes, result.bytes_copied, swap_count_);
      }
      // Factual, from the shared memory's physical operation: zero on an
      // aliased backing, the record's length on a mirror copy. Retirement above
      // is counted independently, so a zero-byte publication still retires.
      outcome.memexport_bytes_copied += result.bytes_copied;
      // Same split for the session-long cost evidence, at the same site: the
      // retirement is counted as an event and the bytes as bytes. A record that
      // was retained (unproven finality, failed copy, or a drain stopped short)
      // never reaches this line, so retentions can never be read as retirements
      // -- and an alias run that moved zero bytes still shows its retirements.
      zero_copy_cost_.Count(metal::ZeroCopyCostCounter::kMemexportRetirements);
      zero_copy_cost_.Add(
          metal::ZeroCopyCostCounter::kMemexportConvergenceBytesCopied,
          result.bytes_copied);
      // Census the PUBLICATION SIDE EFFECT, not just the value transfer:
      // convergence invalidates overlapping texture-cache entries, which can
      // retire a resolve-backed bridge and change what a later fetch is served
      // from -- an image delta with no value consumer at all. Attribution has
      // to be able to tell those two causes apart.
      if (MemexportWatchOverlaps(me.base_address, me.size_bytes)) {
        XELOGW(
            "MetalMemexportWatch converge range={:08X}(+{}) submission={} "
            "invalidated_texture_entries={}",
            me.base_address, me.size_bytes, me.submission,
            result.invalidated_entries);
      }
      // Producer half of the JOIN: FNV-1a over the bytes convergence just
      // wrote into guest RAM. A consumer that stages the same range logs the
      // same hash over its RAW pre-swap read, so equality is a byte-level
      // join of producer to consumer rather than two independent "it changed"
      // observations.
      if (me_log || MemexportWatchOverlaps(me.base_address, me.size_bytes)) {
        const uint8_t* converged =
            memory_->TranslatePhysical<const uint8_t*>(me.base_address);
        if (converged) {
          XELOGW(
              "MetalMemexportJoin producer range={:08X}(+{}) "
              "converged_ram_hash={:016X}",
              me.base_address, me.size_bytes,
              metal::MetalMemexportJoinHash(converged, me.size_bytes));
        }
      }
      retire_exact_export = exact_sequence;
      if (me_log && me_contents) {
        const uint32_t* buf_words = reinterpret_cast<const uint32_t*>(
            me_contents + me.base_address);
        uint32_t nonzero = 0;
        uint32_t word_count = me.size_bytes / 4;
        for (uint32_t w = 0; w < word_count; ++w) {
          nonzero += buf_words[w] != 0;
        }
        // The RAM-vs-buffer verdict is only printed where the two are distinct
        // allocations; on an aliased backing the hashes are trivially equal and
        // calling that a failed store would be a false diagnostic.
        const char* store_verdict =
            !me_store_oracle_meaningful
                ? " (aliased backing — RAM/buffer hashes are the same bytes, "
                  "no store verdict)"
                : (old_hash == new_hash
                       ? " (UNCHANGED — stores did not land?)"
                       : " (exported content differs)");
        XELOGI("MetalMemexport: drained {:08X}(+{}) ramHash {:08x} -> "
               "bufHash {:08x} nonzero {}/{} w0={:08X} w1={:08X}{}",
               me.base_address, me.size_bytes, old_hash, new_hash, nonzero,
               word_count, buf_words[0], buf_words[1], store_verdict);
      }
    }
    if (retire_exact_export) {
      pending_memexports_.erase(export_begin);
    } else if (!exact_sequence) {
      pending_memexports_ = std::move(still_pending_exports);
    }
  }
}

void MetalCommandProcessor::DrainPendingResolveWritebacks(
    metal::MemexportBoundaryEvidence boundary_evidence, uint32_t filter_base,
    uint32_t filter_size, uint64_t filter_authority_sequence,
    uint64_t completed,
    std::vector<std::pair<uint32_t, uint32_t>>& published_ranges,
    metal::ProducerDrainOutcome& outcome) {
  auto filter_range =
      metal::GuestRange::FromBaseLength(filter_base, filter_size);
  auto in_filter = [&](uint32_t base, uint32_t size,
                       uint64_t authority_sequence) {
    if (filter_authority_sequence &&
        authority_sequence != filter_authority_sequence) {
      return false;
    }
    auto producer_range = metal::GuestRange::FromBaseLength(base, size);
    return filter_range && producer_range &&
           filter_range->Overlaps(*producer_range);
  };
  std::vector<PendingWriteback> still_pending;
  const bool exact_sequence = filter_authority_sequence != 0;
  auto writeback_begin = pending_writebacks_.begin();
  auto writeback_end = pending_writebacks_.end();
  if (exact_sequence) {
    writeback_begin = std::lower_bound(
        pending_writebacks_.begin(), pending_writebacks_.end(),
        filter_authority_sequence,
        [](const PendingWriteback& pending, uint64_t sequence) {
          return pending.authority_sequence < sequence;
        });
    writeback_end =
        writeback_begin != pending_writebacks_.end() &&
                writeback_begin->authority_sequence == filter_authority_sequence
            ? writeback_begin + 1
            : writeback_begin;
  } else {
    still_pending.reserve(pending_writebacks_.size());
  }
  bool retire_exact_writeback = false;
  for (auto writeback_it = writeback_begin; writeback_it != writeback_end;
       ++writeback_it) {
    PendingWriteback& wb = *writeback_it;
    if (!in_filter(wb.guest_addr, wb.range_bytes(), wb.authority_sequence)) {
      if (!exact_sequence) {
        still_pending.push_back(wb);
      }
      continue;
    }
    // Pages the record owned when its copy began (race census at retire).
    uint32_t lazy_drain_snapshot_pages = 0;
    std::optional<metal::GuestRange> wb_range =
        metal::GuestRange::FromBaseLength(wb.guest_addr, wb.range_bytes());
    if (!wb_range) {
      // No in-bounds byte. Unreachable behind in_filter (which builds the same
      // range and requires it), but retained rather than dropped so a record
      // never leaves the queue outside the explicit success path -- the same
      // rule the memexport half above applies.
      if (!exact_sequence) {
        still_pending.push_back(wb);
      }
      continue;
    }
    // ONE gate for BOTH producer kinds. This half historically tested only
    // `wb.submission > completed`, which reads 0 <= completed as completion and
    // therefore admitted an UNTAGGED resolve record with no proof at all --
    // exactly the publication the memexport half refuses. Route it through the
    // same shared authority predicate (`DecideMemexportConvergenceGate`, named
    // for the seam it was written at, but a rule about tags and evidence that
    // never looks at TransitState): a tagged record is decided by its own tag
    // alone, an untagged one only by the caller's synchronous-boundary proof,
    // and untagged-without-evidence is refused and RETAINED.
    //
    // Behaviour is unchanged for every shape production actually produces. The
    // boundary path mints kSynchronousBoundaryCompleted before draining, so
    // untagged records (the XE_METAL_ASYNC=0 rollback shape) publish as before;
    // the need-based path passes kNone but classifies any untagged record as a
    // fallback, so every record it drains is tagged and retired. What changes
    // is that a future caller pairing kNone with an untagged record now fails
    // CLOSED here instead of publishing bytes the GPU may still be writing.
    metal::PendingProducer wb_producer{*wb_range,
                                       metal::TransitState::kPendingResolve,
                                       wb.submission, wb.authority_sequence};
    const metal::MemexportConvergenceGate wb_gate =
        metal::DecideMemexportConvergenceGate(wb_producer, completed,
                                              boundary_evidence);
    if (!metal::MemexportConvergenceGateAttempts(wb_gate)) {
      if (!exact_sequence) {
        still_pending.push_back(wb);
      }
      if (wb_gate == metal::MemexportConvergenceGate::
                         kNotAttemptedUntaggedWithoutBoundary) {
        // Bounded and named: an in-flight submission is the ordinary "not yet"
        // and stays silent, but reaching this from a consumer corridor would
        // mean the boundary evidence did not survive the threading.
        static uint32_t s_ungated_writebacks = 0;
        if (s_ungated_writebacks++ < 8) {
          XELOGW(
              "MetalCommandProcessor: resolve writeback {:08X}(+{}) not "
              "published ({}, submission={} completed={} evidence={}); "
              "retained",
              wb.guest_addr, wb.range_bytes(),
              metal::MemexportConvergenceGateName(wb_gate), wb.submission,
              completed,
              metal::MemexportBoundaryEvidenceName(boundary_evidence));
        }
      }
      continue;
    }
    uint32_t invalidated_entries = 0;
    metal::RamWritePublicationOutcome publish_outcome;
    // Borrow the retained staging buffer until RAM publication succeeds. A
    // failed mapping/invalidation must keep both the record and its staging
    // ownership so a later drain can retry rather than silently retiring
    // GPU-newer data.
    id<MTLBuffer> staging = (__bridge id<MTLBuffer>)wb.staging;
    uint8_t* dest = memory_->TranslatePhysical<uint8_t*>(wb.guest_addr);
    if (wb.gpu_current) {
      // STAGE B PUBLICATION. The bytes are already at their guest tiled
      // addresses inside the shared buffer, so publishing to RAM repeats the
      // SAME tiled walk and copies only the offsets the scatter wrote.
      //
      // A whole-extent linear copy would be cheaper and is WRONG: the
      // destination extent includes 32-alignment padding rows/columns the
      // scatter never touches (a 1280x720 dest has height_aligned 736), and
      // copying the buffer over them would publish bytes no producer ever
      // wrote. Copying exactly the written offsets is the only publication
      // that is correct without first uploading the destination from RAM.
      id<MTLBuffer> shared_buffer =
          shared_memory_ ? (__bridge id<MTLBuffer>)shared_memory_->GetCpuBuffer()
                         : nil;
      if (shared_memory_) {
        shared_memory_->EnsureCpuCurrent(wb.guest_addr, wb.range_bytes());
      }
      const uint8_t* shared_contents =
          static_cast<const uint8_t*>(shared_buffer.contents);
      if (!dest || !shared_contents) {
        if (!exact_sequence) {
          still_pending.push_back(wb);
        }
        continue;
      }
      uint32_t pitch_aligned = wb.dest_pitch_aligned
                                   ? wb.dest_pitch_aligned
                                   : ((wb.width + 31u) & ~31u);
      const uint32_t block_log2 = xe::log2_floor(wb.bpp);
      const uint8_t* src_base = shared_contents + wb.guest_addr;
      // Aliased backing: RAM and the buffer are the same bytes, so the copy is
      // a proven self-copy and moves nothing. Publication still succeeds --
      // the bytes ARE in RAM -- which is what retires the record.
      const bool aliased = shared_memory_ && shared_memory_->is_zero_copy();
      // Pre-write journal notify + census (fix-replay-guest-ram-rollback):
      // the GPU-current publication is a guest-RAM writer like the CPU
      // scatter — without this, replay rollback misses these ranges and the
      // cross-loop carrier returns with the route ON (Sonic 1762/2090).
      NotifyGuestRamWrite(wb.guest_addr, wb.range_bytes());
      static const bool s_ram_write_census_gc =
          std::getenv("XE_GPU_RAM_WRITE_CENSUS") != nullptr;
      if (s_ram_write_census_gc) {
        XELOGI(
            "RamWriteCensus writer=resolve_gpu_current base={:08X} len={} "
            "swap={}",
            wb.guest_addr, wb.range_bytes(), swap_count_);
      }
      uint64_t published_bytes = 0;
      uint64_t clipped_texels = 0;
      std::vector<std::pair<uint32_t, uint32_t>> owned;
      if (wb.lazy_armed) {
        lazy_publication_.OwnedRangesOf(wb.authority_sequence, &owned);
        for (const auto& owned_range : owned) {
          lazy_drain_snapshot_pages +=
              owned_range.second >> metal::MetalLazyPublication::kPageShift;
        }
      }
      if (!aliased) {
        // Per-row copy, parallelized exactly like the CPU scatter (rows
        // publish disjoint tiled addresses). The 4.2 probes measured the
        // original single-threaded per-texel loop as the route's dominant
        // live cost (48.3 -> 18.0 fps in 4-draw menu frames, ~26 MiB/frame
        // walked serially on the GPU thread). Within a row, tiled addresses
        // are contiguous in runs of TiledPublishRunTexels(bpp) texels: 16
        // bytes for 16bpp and wider (TiledCombine passes oib bits 0-3
        // through; the next bit maps to address bit 5), but only 8 BYTES for
        // 8bpp, where address bit 3 is y bit 1 and x bits 3-4 are the pipe
        // bits. The former flat 16/bpp rule left every 8bpp texel with x
        // bit 3 set unpublished (metal_tiled_publish_run.h). Runs are aligned
        // on the TILED x (destination offset included).
        const uint32_t run_texels = metal::TiledPublishRunTexels(wb.bpp);
        // Array / slice destinations were written with the 3D tiled
        // addresser (the shared resolve shader's XeResolveDestPixelAddress),
        // so publication walks the same 3D addresses of the record's slice;
        // the 2D walk copied slice 0's region for every slice and left the
        // rest of the LUT's RAM untouched. The x run rule is the same: the
        // low address bits are the x bits in both layouts.
        const uint32_t height_aligned =
            wb.dest_height_aligned ? wb.dest_height_aligned
                                   : ((wb.height + 31u) & ~31u);
        // An armed record may already have published some pages on first
        // touch, and the host may have discarded others; RAM there can hold
        // newer CPU data (Halo 4's prologue Bink buffer, read from disc into
        // pages a menu resolve at 02B22000 had published, was zeroed by this
        // drain at the next swap and the decoder looped forever). Copy only
        // the pages the record still owns.
        const bool owned_only = wb.lazy_armed != 0;
        auto copy_run = [&](uint32_t off, uint32_t len) -> uint32_t {
          if (!owned_only) {
            std::memcpy(dest + off, src_base + off, len);
            return len;
          }
          uint32_t copied = 0;
          const uint32_t a0 = wb.guest_addr + off, a1 = a0 + len;
          for (const auto& [r0, rlen] : owned) {
            uint32_t c0 = std::max(a0, r0), c1 = std::min(a1, r0 + rlen);
            if (c0 < c1) {
              std::memcpy(dest + (c0 - wb.guest_addr),
                          src_base + (c0 - wb.guest_addr), c1 - c0);
              copied += c1 - c0;
            }
          }
          return copied;
        };
        auto publish_row = [&](size_t y, uint64_t& row_bytes,
                               uint64_t& row_clipped) {
          for (uint32_t x = 0; x < wb.width;) {
            uint32_t tiled_x = wb.dest_offset_x + x;
            uint32_t run = std::min(
                run_texels - (tiled_x & (run_texels - 1)), wb.width - x);
            uint32_t off =
                wb.dest_is_3d
                    ? uint32_t(texture_address::Tiled3D(
                          int32_t(wb.dest_offset_x + x),
                          int32_t(wb.dest_offset_y + uint32_t(y)),
                          int32_t(wb.dest_slice), pitch_aligned,
                          height_aligned, int32_t(block_log2)))
                    : uint32_t(texture_address::Tiled2D(
                          int32_t(wb.dest_offset_x + x),
                          int32_t(wb.dest_offset_y + uint32_t(y)),
                          pitch_aligned, int32_t(block_log2)));
            uint32_t run_bytes = run * wb.bpp;
            if (wb.dest_extent_bytes &&
                off + run_bytes > wb.dest_extent_bytes) {
              uint32_t fit = wb.dest_extent_bytes > off
                                 ? (wb.dest_extent_bytes - off) / wb.bpp
                                 : 0u;
              row_clipped += run - fit;
              run_bytes = fit * wb.bpp;
            }
            if (run_bytes) {
              row_bytes += copy_run(off, run_bytes);
            }
            x += run;
          }
        };
        if (size_t(wb.width) * wb.height >= 128 * 1024) {
          std::vector<uint64_t> rb(wb.height), rc(wb.height);
          uint64_t* rbp = rb.data();
          uint64_t* rcp = rc.data();
          dispatch_apply(wb.height, DISPATCH_APPLY_AUTO, ^(size_t y) {
            publish_row(y, rbp[y], rcp[y]);
          });
          for (uint32_t y = 0; y < wb.height; ++y) {
            published_bytes += rb[y];
            clipped_texels += rc[y];
          }
        } else {
          for (uint32_t y = 0; y < wb.height; ++y) {
            uint64_t b = 0, c = 0;
            publish_row(y, b, c);
            published_bytes += b;
            clipped_texels += c;
          }
        }
      }
      static uint32_t s_gpu_current_logs = 0;
      if (s_gpu_current_logs++ < 8) {
        XELOGI(
            "MetalCommandProcessor: published GPU-current resolve {:08X} "
            "{}x{} ({} bytes{})",
            wb.guest_addr, wb.width, wb.height, published_bytes,
            aliased ? ", aliased self-copy" : "");
      }
      if (xe_lineage_base() && wb.guest_addr == xe_lineage_base()) {
        uint32_t ram_word = 0, buf_word = 0;
        std::memcpy(&ram_word, dest, sizeof(ram_word));
        std::memcpy(&buf_word, src_base, sizeof(buf_word));
        XELOGW(
            "MetalLineage PUBLISH base={:08X} swap#{} published={} "
            "owned_ranges={} lazy_armed={} seq={} sub={} ram_after={:08X} "
            "buf={:08X}",
            wb.guest_addr, swap_count_, published_bytes, owned.size(),
            uint32_t(wb.lazy_armed), wb.authority_sequence, wb.submission,
            ram_word, buf_word);
      }
      if (clipped_texels) {
        static uint32_t s_clip_logs = 0;
        if (s_clip_logs++ < 8) {
          XELOGW(
              "MetalGpuCurrentPublish CLIPPED dest={:08X} {}x{} clipped={} "
              "extent={} pitch_aligned={} off=({},{})",
              wb.guest_addr, wb.width, wb.height, clipped_texels,
              wb.dest_extent_bytes,
              wb.dest_pitch_aligned ? wb.dest_pitch_aligned
                                    : ((wb.width + 31u) & ~31u),
              wb.dest_offset_x, wb.dest_offset_y);
        }
      }
      // The SAME post-copy publication the staging path performs. Skipping it
      // is why the first wiring retained every record and the corridor
      // reported "failed to publish deferred guest-memory producers": guest
      // RAM had the bytes, but nothing declared them published, so no record
      // ever retired.
      if (texture_cache_) {
        invalidated_entries = texture_cache_->InvalidateRange(
            wb.guest_addr, wb.range_bytes(),
            metal::MetalTextureCache::InvalidationScope::kRamUploadsOnly,
            "resolve-scatter");
        outcome.invalidated_entries += invalidated_entries;
      }
      auto gpu_publication = metal::DecideRamWritePublication(
          metal::WriterKind::kResolve, wb.guest_addr, wb.dest_extent_bytes);
      if (gpu_publication) {
        MetalRamWritePublicationTarget target(
            shared_memory_.get(), texture_cache_.get(),
            metal::MetalTextureCache::InvalidationScope::kRamUploadsOnly);
        publish_outcome = metal::PublishRamWrite(*gpu_publication, target);
        if (publish_outcome.action ==
                metal::AuthorityAction::kInvalidateRamWrite &&
            shared_memory_) {
          // GPU-current publication: buffer and RAM are byte-identical for
          // this extent now (the copy above went buffer -> RAM; padding was
          // committed FROM RAM at dispatch). Restore page validity so the
          // next consumer does not re-upload identical bytes — the probes
          // measured +45% tex uploads/frame from the blanket invalidation.
          // The publication's watches already fired for the content change,
          // and the scoped straddler re-assert below still runs after this.
          if (!wb.lazy_armed) {
            shared_memory_->MarkRangeRamEqual(wb.guest_addr,
                                              wb.dest_extent_bytes);
          } else {
            // Only the pages copied above are equal; the rest of RAM may
            // hold newer CPU data than the buffer.
            const uint32_t extent_end = wb.guest_addr + wb.dest_extent_bytes;
            for (const auto& [r0, rlen] : owned) {
              uint32_t c0 = std::max(r0, wb.guest_addr);
              uint32_t c1 = std::min(r0 + rlen, extent_end);
              if (c0 < c1) {
                shared_memory_->MarkRangeRamEqual(c0, c1 - c0);
              }
            }
          }
        }
      }
    } else if (dest && staging) {
      const uint32_t* src_words =
          static_cast<const uint32_t*>(staging.contents);
      const uint8_t* src_bytes =
          static_cast<const uint8_t*>(staging.contents);
      uint32_t count = wb.width * wb.height;
      const uint32_t words_per_texel = (wb.bpp + 3u) / 4u;
      uint64_t content_sum = 0;
      if (wb.bpp < 4u) {
        for (uint32_t i = 0; i < count * wb.bpp; ++i) {
          content_sum += src_bytes[i];
        }
      } else {
        for (uint32_t i = 0; i < count * words_per_texel; ++i) {
          content_sum += src_words[i] & 0xFFFFFF;  // ignore alpha
        }
      }
      // Scatter through the TILED addresser: resolve dests are tiled guest
      // textures (32bpp: block == pixel, block_log2 == 2). A linear memcpy
      // makes every tiled fetch of the dest read block-scrambled garbage.
      uint32_t pitch_aligned =
          wb.dest_pitch_aligned ? wb.dest_pitch_aligned : ((wb.width + 31) & ~31u);
      uint32_t height_aligned = wb.dest_height_aligned
                                    ? wb.dest_height_aligned
                                    : ((wb.height + 31u) & ~31u);
      const uint32_t block_log2 = xe::log2_floor(wb.bpp);
      auto tiled_offset = [&](uint32_t x, uint32_t y) {
        if (wb.dest_is_3d) {
          return uint32_t(texture_address::Tiled3D(
              int32_t(wb.dest_offset_x + x), int32_t(wb.dest_offset_y + y),
              int32_t(wb.dest_slice), pitch_aligned, height_aligned,
              int32_t(block_log2)));
        }
        return uint32_t(texture_address::Tiled2D(
            int32_t(wb.dest_offset_x + x), int32_t(wb.dest_offset_y + y),
            pitch_aligned, int32_t(block_log2)));
      };
      auto scatter_row = [&](const uint8_t* bytes, size_t y) {
        for (uint32_t x = 0; x < wb.width; ++x) {
          uint32_t off = tiled_offset(x, uint32_t(y));
          if (wb.dest_extent_bytes && off + wb.bpp > wb.dest_extent_bytes) {
            continue;
          }
          const uint8_t* texel_bytes =
              bytes + (y * wb.width + x) * wb.bpp;
          if (wb.packed_bytes) {
            std::memcpy(dest + off, texel_bytes, wb.bpp);
            continue;
          }
          const uint32_t* texel =
              reinterpret_cast<const uint32_t*>(texel_bytes);
          for (uint32_t w = 0; w < words_per_texel; ++w) {
            uint32_t source_word = w;
            uint32_t endian32 = wb.endian;
            if (wb.bpp == 8u && wb.endian ==
                                    uint32_t(xenos::Endian128::k8in64)) {
              source_word ^= 1u;
              endian32 = uint32_t(xenos::Endian128::k8in32);
            } else if (endian32 >
                       uint32_t(xenos::Endian128::k16in32)) {
              endian32 = uint32_t(xenos::Endian128::kNone);
            }
            uint32_t v = texel[source_word];
            if (wb.depth_encode) {
              // Staging holds R32Float depth from the snapshot conversion;
              // pack to the guest D24S8 word (stencil 0 in v1 — extend from
              // the d2c stencil plane if a title needs it in RAM).
              float df;
              std::memcpy(&df, &v, sizeof(df));
              uint32_t d24 = wb.depth_encode == 2
                                 ? xenos::Float32To20e4(df, true)
                                 : xenos::Float32ToUNorm24(df);
              v = PackEdramDepthStencil(d24, 0u);
            }
            if (wb.swap_rb) {
              // RB_COPY_DEST_INFO.copy_dest_swap: hardware packs .bgra
              // (resolve.xesli) — staging is RGBA8, exchange bytes 0/2.
              // (32bpp color only; never set for R32F/RGBA16F.)
              v = (v & 0xFF00FF00u) | ((v & 0xFFu) << 16) |
                  ((v >> 16) & 0xFFu);
            }
            v = xenos::GpuSwapInline(v, xenos::Endian(endian32));
            std::memcpy(dest + off + w * 4, &v, 4);
          }
        }
      };
      // Rows scatter to disjoint tiled addresses — run them concurrently for
      // the big stage-3 writebacks (SF4 scatters several MB per frame on the
      // GPU thread; the single-threaded loop was a visible slice of the live
      // frame).
      auto scatter_bytes = [&](const uint8_t* bytes) {
        if (size_t(wb.width) * wb.height >= 128 * 1024) {
          dispatch_apply(wb.height, DISPATCH_APPLY_AUTO,
                         ^(size_t y) { scatter_row(bytes, y); });
        } else {
          for (uint32_t y = 0; y < wb.height; ++y) {
            scatter_row(bytes, y);
          }
        }
      };
      // Pre-write journal notify (fix-replay-guest-ram-rollback 1.2) — before
      // the tiled scatter (and any zero-hold re-scatter or tip refresh, which
      // write inside the same range) overwrites guest RAM.
      NotifyGuestRamWrite(wb.guest_addr, wb.range_bytes());
      scatter_bytes(src_bytes);
      // Guest-RAM write census (fix-replay-guest-ram-rollback 1.1): one line
      // per publication, by writer kind, so the replay-rollback design knows
      // exactly which ranges a replayed frame writes. Diagnostic-only.
      static const bool s_ram_write_census =
          std::getenv("XE_GPU_RAM_WRITE_CENSUS") != nullptr;
      if (s_ram_write_census) {
        XELOGI("RamWriteCensus writer=resolve{} base={:08X} len={} swap={}",
               wb.depth_encode ? "_depth" : "", wb.guest_addr,
               wb.range_bytes(), swap_count_);
      }
      static uint32_t s_wb_logs = 0;
      if (s_wb_logs++ < 8) {
        XELOGI("MetalCommandProcessor: wrote back {}x{} resolve to {:08X}",
               wb.width, wb.height, wb.guest_addr);
      }
      // STAGE 3: the writeback changed guest RAM — evict cached textures
      // uploaded from that range so the next fetch re-uploads fresh content.
      // Task 5.3 proved this scoped direct leg is required: the following
      // shared publication suppresses global fan-out to preserve the
      // overlapping resolved bridge, so no legacy watch can replace it.
      if (texture_cache_) {
        invalidated_entries =
            texture_cache_->InvalidateRange(
                wb.guest_addr, wb.range_bytes(),
                metal::MetalTextureCache::InvalidationScope::kRamUploadsOnly,
                "resolve-writeback");
        outcome.invalidated_entries += invalidated_entries;
      }
      if (xe_lineage_base() && wb.guest_addr == xe_lineage_base()) {
        // RAM now holds this frame's scattered resolve. This ramHash is what a
        // subsequent fetch's untile WOULD read; compare it to the FETCH ramHash
        // and to the NEXT frame's DRAIN to place the temporal read/write order.
        uint32_t rh = xe_lineage_stridehash(dest, size_t(count) * wb.bpp);
        XELOGW(
            "MetalLineage DRAIN base={:08X} {}x{} bytes={} invalidate=[{:08X},+{}] "
            "ramHash={:08x} (scattered -> RAM, cache evicted)",
            wb.guest_addr, wb.width, wb.height, count * wb.bpp, wb.guest_addr,
            wb.range_bytes(), rh);
      }
      // Exposure telemetry: remember the smallest writeback this frame (the
      // pyramid tip the game's exposure controller actually reads).
      if (wb.bpp >= 4u && count <= 256 &&
          (expo_last_wb_words_ == 0 || count <= expo_last_wb_words_)) {
        expo_last_wb_words_ = count;
        float f;
        std::memcpy(&f, &src_words[0], sizeof(f));
        expo_last_wb_value_ = f;
      }
      // Address-filtered exposure probe (Codex): the "smallest writeback" wb is
      // ambiguous when several tiny writebacks exist. Log EVERY <=256-word
      // writeback with its guest ADDRESS + first float, so the true luminance
      // destination and its per-swap trajectory are unambiguous (grep
      // MetalExpoWB, group by addr). Gated by XE_METAL_EXPO_TRACE.
      if (metal::GetMetalEnvFlags().expo_trace && wb.bpp >= 4u &&
          count <= 256) {
        float f0, f1;
        std::memcpy(&f0, &src_words[0], sizeof(f0));
        std::memcpy(&f1, count > 1 ? &src_words[1] : &src_words[0], sizeof(f1));
        // Also print the HOST VIRTUAL address the guest PPC read lands on
        // (virtual_membase_ + ea + heap host_address_offset). This is the
        // address to hand an LLDB hardware READ watchpoint -- the JIT loads
        // guest RAM through the virtual mirror, NOT the physical_membase mirror
        // that TranslatePhysical/`dest` uses, so a watch must target this one.
        // Given live: `watchpoint set expression -w read -s 4096 -- <hostva>`
        // on a tip (12EA2000 R32F / 1390B000 8888) catches the exposure read
        // and its guest+host PC. raw32 is the first packed guest word (compare
        // Metal vs Vulkan AFTER endian scatter, not the pre-scatter float).
        // hostva = the VIRTUAL-mirror host address the guest PPC load lands on
        // (virtual_membase_ + ea + heap offset). THIS is the LLDB hardware READ
        // watchpoint target -- the JIT reads guest RAM through the virtual
        // mirror, not the physical_membase mirror our scatter writes.
        const void* host_va = memory_->TranslateVirtual<const void*>(
            wb.guest_addr);
        // raw32 = the word we actually scattered into guest RAM, read back from
        // the PHYSICAL mirror (`dest`, texel (0,0) == tiled offset 0) AFTER the
        // GpuSwapInline endian pack. THIS is the post-endian word to compare
        // Metal vs Vulkan, not the pre-scatter src float. (Read from `dest`, not
        // host_va: in the trace-dump harness the virtual mirror does not reflect
        // the physical write; live they alias, so the guest observes this word.)
        uint32_t raw32;
        std::memcpy(&raw32, dest, sizeof(raw32));
        XELOGI(
            "MetalExpoWB swap#{} addr={:08X} words={} v0={:.6f} v1={:.6f} "
            "hostva={} raw32_scattered={:08X}",
            swap_count_, wb.guest_addr, count, f0, f1, host_va, raw32);
      }
      // Diagnostic-only exposure hold. This must never be default behavior:
      // zero, opaque black, alpha-only color, and zero depth are all valid
      // canonical resolve results and guest RAM must observe them exactly.
      static const bool s_wb_hold =
          std::getenv("XE_METAL_WB_HOLD") != nullptr;
      const bool small = wb.bpp >= 4u && count <= 256;
      if (s_wb_hold && small && content_sum == 0) {
        static uint32_t s_zero_wb = 0;
        ++s_zero_wb;
        auto held = held_writeback_content_.find(wb.guest_addr);
        if (held != held_writeback_content_.end() &&
            held->second.size() == count * words_per_texel) {
          // Re-write the last good luminance instead of the black tile. The
          // held words are PRE-swap staging content; scatter like the normal
          // path.
          scatter_bytes(reinterpret_cast<const uint8_t*>(
              held->second.data()));
          if (s_zero_wb <= 24 || (s_zero_wb & 255) == 0) {
            XELOGW("MetalWB HOLD {}x{} @ {:08X} (swap#{}, #{}) — held last value",
                   wb.width, wb.height, wb.guest_addr, swap_count_, s_zero_wb);
          }
        } else if (s_zero_wb <= 24 || (s_zero_wb & 255) == 0) {
          XELOGW("MetalWB ZERO {}x{} @ {:08X} (swap#{}, #{}) — no held value",
                 wb.width, wb.height, wb.guest_addr, swap_count_, s_zero_wb);
        }
      } else if (s_wb_hold && small) {
        // Non-zero small writeback: remember it as the fallback for future
        // zero-content resolves at this address (pre-swap staging words; the
        // hold path re-scatters them like a normal drain).
        auto& held = held_writeback_content_[wb.guest_addr];
        held.assign(src_words, src_words + count * words_per_texel);
      }
      // TIP_SNAP_VIEW: refresh the derived 1x1 exposure view from the
      // POST-HOLD guest word. Updating here (CPU, Shared storage, after the
      // zero-hold ran) instead of a GPU blit from the snapshot puts the
      // guard in the exact path the tonemap samples — a zero resolve tile
      // can no longer latch exposure black. Runs on the GPU thread after
      // submission completion and before the next frame encodes: no race.
      {
        auto tip_it = tip_view_textures_.find(wb.guest_addr);
        if (tip_it != tip_view_textures_.end() && tip_it->second &&
            wb.bpp == 4) {
          uint32_t tip_off = tiled_offset(0u, 0u);
          if (!wb.dest_extent_bytes || tip_off + 4 <= wb.dest_extent_bytes) {
            uint32_t tip_word;
            std::memcpy(&tip_word, dest + tip_off, sizeof(tip_word));
            // dest holds the post-endian packed word; the texture needs the
            // logical float — undo the scatter's endian pack.
            uint32_t layout_endian = wb.layout_endian;
            if (layout_endian <=
                uint32_t(xenos::Endian128::k16in32)) {
              tip_word = xenos::GpuSwapInline(
                  tip_word, xenos::Endian(layout_endian));
            }
            id<MTLTexture> tip_tex = (__bridge id<MTLTexture>)tip_it->second;
            [tip_tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                       mipmapLevel:0
                             slice:0
                         withBytes:&tip_word
                       bytesPerRow:4
                     bytesPerImage:4];
          }
        }
      }
      // Backend-neutral resolve-writeback record (stabilize task 6.2), after
      // the scatter (and any zero-hold re-scatter) so word0/hash are what a
      // guest CPU load observes. Diagnostic-only; no sync, no control flow.
      if (IsResolveWritebackLogEnabled()) {
        uint32_t rec_extent =
            wb.dest_extent_bytes ? wb.dest_extent_bytes : count * wb.bpp;
        uint32_t first_off = tiled_offset(0u, 0u);
        uint32_t word0 = 0;
        if (first_off + 4 <= rec_extent) {
          std::memcpy(&word0, dest + first_off, sizeof(word0));
        }
        ResolveWritebackRecord record;
        record.backend = "metal";
        record.frame = swap_count_;
        record.sequence = wb.draw_index;
        record.guest_address = wb.guest_addr;
        record.width = wb.width;
        record.height = wb.height;
        record.format = wb.dest_format;
        record.endian = wb.layout_endian;
        record.swap = wb.layout_swap_rb;
        record.extent_bytes = rec_extent;
        record.raw_word0 = word0;
        record.guest_hash = HashResolveWritebackExtent(dest, rec_extent);
        record.host_virtual =
            memory_->TranslateVirtual<const void*>(wb.guest_addr);
        record.readback_age_frames = int32_t(swap_count_ - wb.enqueue_swap);
        LogResolveWriteback(record);
      }
      // Writer-audit correction (see the gpu-texture-loads design): the tiled
      // scatter — and any zero-hold re-scatter or tip refresh above — wrote
      // guest RAM through the host physical view, which the guest-mirror
      // write protection does not cover, so the shared-memory authority never
      // sees these writes on its own. Route the publication through the typed
      // task-3.2 seam using the checked destination extent
      // ([guest_addr, guest_addr + dest_extent_bytes); enqueue guarantees the
      // extent is nonzero), after ALL RAM writes for this record, so a later
      // shared-memory consumer revalidates the pages. The shared BUFFER was
      // not written — invalidation, never RangeWrittenByGpu.
      auto publication = metal::DecideRamWritePublication(
          metal::WriterKind::kResolve, wb.guest_addr, wb.dest_extent_bytes);
      if (publication) {
        MetalRamWritePublicationTarget target(
            shared_memory_.get(), texture_cache_.get(),
            metal::MetalTextureCache::InvalidationScope::kRamUploadsOnly);
        publish_outcome = metal::PublishRamWrite(*publication, target);
      }
    }
    if (publish_outcome.action !=
        metal::AuthorityAction::kInvalidateRamWrite) {
      static uint32_t s_failed_resolve_publications = 0;
      if (s_failed_resolve_publications++ < 8) {
        XELOGE(
            "MetalCommandProcessor: retaining unpublished resolve {:08X}+{} "
            "(dest={}, staging={}, shared={})",
            wb.guest_addr, wb.dest_extent_bytes, dest != nullptr,
            staging != nil, shared_memory_ != nullptr);
      }
      if (!exact_sequence) {
        still_pending.push_back(wb);
      }
      continue;
    }
    ++outcome.drained_records;
    ++outcome.resolve_records;
    // Ordering census (XE_METAL_LAZY_ORDER_CENSUS=1, diagnostic): a staging
    // resolve writes RAM, not the shared buffer, so an OLDER record still
    // armed for lazy publication over the same bytes would copy its buffer
    // bytes over this newer RAM content on the first access.
    // =selftest reports any overlapping armed owner regardless of age (the
    // positive control that the query sees live owners at all).
    if (metal::GetMetalEnvFlags().lazy_order_census && !wb.gpu_current) {
      const bool s_selftest =
          metal::GetMetalEnvFlags().lazy_order_census_selftest;
      static uint64_t s_order_checked = 0;
      static uint64_t s_order_hazards = 0;
      uint64_t older = lazy_publication_.OldestOwnerBefore(
          wb.guest_addr, wb.range_bytes(),
          s_selftest ? UINT64_MAX : wb.authority_sequence);
      ++s_order_checked;
      if (older) {
        ++s_order_hazards;
      }
      if ((s_order_checked & 255) == 1) {
        XELOGI(
            "MetalLazyOrderCensus summary: {} staging resolve publications "
            "checked, {} over an armed older owner{}",
            s_order_checked, s_order_hazards, s_selftest ? " (selftest)" : "");
      }
      if (older && s_order_hazards <= 200) {
        const char* older_kind = "resolve";
        for (const PendingMemexport& me : pending_memexports_) {
          if (me.authority_sequence == older) {
            older_kind = "memexport";
            break;
          }
        }
        XELOGW(
            "MetalLazyOrderCensus #{} swap#{}: staging resolve {:08X}+{:X} "
            "seq={} published over armed older {} seq={}",
            s_order_hazards, swap_count_, wb.guest_addr, wb.range_bytes(),
            wb.authority_sequence, older_kind, older);
      }
    }
    if (wb.lazy_armed) {
      const uint32_t still_owned =
          lazy_publication_.Retire(wb.authority_sequence);
      wb.lazy_armed = 0u;
      // Pages that left the table while this drain copied them from its
      // earlier snapshot (a fault published them, or the guest released
      // them): the drain's copy may have landed over the CPU write that
      // fault let through. Counted to learn whether titles hit it.
      if (still_owned < lazy_drain_snapshot_pages) {
        static std::atomic<uint64_t> s_raced{0};
        const uint64_t n = ++s_raced;
        if (n <= 8 || (n & 1023) == 0) {
          XELOGW("MetalLazyRace drain #{}: {} of {} pages of seq={} "
                 "({:08X}+{:X}) left the table during the drain",
                 n, lazy_drain_snapshot_pages - still_owned,
                 lazy_drain_snapshot_pages, wb.authority_sequence,
                 wb.guest_addr, wb.range_bytes());
        }
      }
    }
    published_ranges.emplace_back(wb.guest_addr, wb.range_bytes());
    id<MTLBuffer> released_staging =
        (__bridge_transfer id<MTLBuffer>)wb.staging;
    (void)released_staging;
    wb.staging = nullptr;
    retire_exact_writeback = exact_sequence;
  }
  if (retire_exact_writeback) {
    pending_writebacks_.erase(writeback_begin);
  } else if (!exact_sequence) {
    pending_writebacks_ = std::move(still_pending);
  }
}

void MetalCommandProcessor::ReassertPendingGpuCurrentRanges(
    const std::vector<std::pair<uint32_t, uint32_t>>& published_ranges) {
  // Reopen 3.1 FIX (the confirmed d730 clobber): a publication's
  // page-granular invalidation (16 KiB host pages) over-clears the page a
  // still-pending GPU-current record's base straddles — adjacent resolve
  // destinations are only 4 KiB-aligned — and the next consumer fetch then
  // re-uploads stale guest RAM over unpublished GPU-resolve content in the
  // shared buffer (SF4 10581: the 96x32 = first-12-KiB rects on d730/d752/
  // d754, byte-equal to frame-start RAM). Re-assert GPU-written validity for
  // still-pending GPU-current records — but SCOPED to records whose page
  // span this drain's publications actually touched: the 4.2 probe measured
  // the unscoped form at -54% fps (every drain re-fired global watches for
  // every pending record, +43% texture uploads/frame). Page granule is a
  // conservative 64 KiB so any host page size is covered; a false-positive
  // overlap merely re-asserts a truth. The default path publishes no
  // gpu_current records and keeps zero extra work.
  if (shared_memory_ && !published_ranges.empty()) {
    auto page_span_overlap = [](uint32_t a_base, uint32_t a_len,
                                uint32_t b_base, uint32_t b_len) {
      constexpr uint64_t kGranuleMask = 0xFFFFull;  // 64 KiB
      uint64_t a0 = uint64_t(a_base) & ~kGranuleMask;
      uint64_t a1 = (uint64_t(a_base) + a_len + kGranuleMask) & ~kGranuleMask;
      uint64_t b0 = uint64_t(b_base) & ~kGranuleMask;
      uint64_t b1 = (uint64_t(b_base) + b_len + kGranuleMask) & ~kGranuleMask;
      return a0 < b1 && b0 < a1;
    };
    // 10395 corner fix: ReassertGpuWritten rounds OUTWARD to host pages, so
    // it also flips the straddling page's FOREIGN fragments (the neighbor
    // resolve dest's bytes sharing the page — bloom pyramid dests are
    // contiguous non-page-multiple ranges) back to buffer authority. If a
    // later CPU-path writeback superseded the neighbor in RAM (its GPU
    // scatter was disqualified by this very pending record), the buffer
    // still holds the neighbor's PREVIOUS generation there, and consumers
    // read a stale 8 KiB tail fragment (SF4 10395: 167-px ±1-LSB corner,
    // the last macro-tiles of a 320x184 pyramid level). Refresh the foreign
    // head/tail fragments buffer<-RAM first — skipping spans owned by
    // another pending GPU producer, whose buffer bytes ARE current — so the
    // page-granular re-assert only ever asserts a truth.
    uint8_t* reassert_buffer_contents = nullptr;
    if (!shared_memory_->is_zero_copy()) {
      id<MTLBuffer> reassert_buffer =
          (__bridge id<MTLBuffer>)shared_memory_->GetCpuBuffer();
      reassert_buffer_contents = static_cast<uint8_t*>(reassert_buffer.contents);
    }
    const uint32_t page_size = 1u << shared_memory_->validity_page_size_log2();
    // The bytes of a pending GPU-current record the shared buffer is still
    // the authority for. For a lazily armed record that is only the pages the
    // lazy table still owns: a page it published on first touch (or dropped
    // on a host overwrite) holds the same or NEWER bytes in RAM, and the
    // guest's write there already invalidated the shared-memory page.
    // Re-asserting the whole record re-marked such pages valid+GPU-written,
    // so the buffer's old render-target bytes stayed authoritative over the
    // CPU's new data for good: the Madden NFL vertex explosions (geometry
    // loaded into memory that had been a resolve destination drew from the
    // old pixels for the rest of the boot). Eager publication
    // (XE_METAL_LAZY_PUBLISH=0) hid it by never leaving armed records behind.
    // XE_METAL_LAZY_REASSERT_OWNED=0 restores the whole-record re-assert.
    static const bool s_reassert_owned = metal::ParseMetalEnvironmentFlag(
        std::getenv("XE_METAL_LAZY_REASSERT_OWNED"), true);
    auto reassert_ranges = [&](const PendingWriteback& record) {
      std::vector<std::pair<uint32_t, uint32_t>> ranges;
      if (!s_reassert_owned || !record.lazy_armed ||
          !lazy_read_callback_handle_) {
        ranges.emplace_back(record.guest_addr, record.range_bytes());
        return ranges;
      }
      std::vector<std::pair<uint32_t, uint32_t>> owned_pages;
      lazy_publication_.OwnedRangesOf(record.authority_sequence, &owned_pages);
      const uint64_t record_end =
          uint64_t(record.guest_addr) + record.range_bytes();
      for (const auto& [r0, rlen] : owned_pages) {
        const uint32_t c0 = std::max(r0, record.guest_addr);
        const uint32_t c1 =
            uint32_t(std::min<uint64_t>(uint64_t(r0) + rlen, record_end));
        if (c0 < c1) {
          ranges.emplace_back(c0, c1 - c0);
        }
      }
      return ranges;
    };
    auto refresh_foreign_fragment = [&](uint32_t frag_start,
                                        uint32_t frag_end) {
      if (!reassert_buffer_contents || frag_end <= frag_start) {
        return;
      }
      // Collect spans of the fragment owned by OTHER pending GPU producers.
      // A lazily armed record owns only the pages the lazy table still holds
      // for it (reassert_ranges above): RAM is the authority elsewhere.
      std::vector<std::pair<uint32_t, uint32_t>> owned;
      for (const PendingWriteback& other : pending_writebacks_) {
        if (!other.gpu_current) {
          continue;
        }
        for (const auto& [r0, rlen] : reassert_ranges(other)) {
          uint32_t o0 = std::max(frag_start, r0);
          uint32_t o1 = std::min(frag_end, r0 + rlen);
          if (o0 < o1) {
            owned.emplace_back(o0, o1);
          }
        }
      }
      for (const PendingMemexport& other : pending_memexports_) {
        uint32_t o0 = std::max(frag_start, other.base_address);
        uint32_t o1 = std::min(frag_end, other.base_address +
                                             other.size_bytes);
        if (o0 < o1) {
          owned.emplace_back(o0, o1);
        }
      }
      std::sort(owned.begin(), owned.end());
      uint32_t cursor = frag_start;
      auto copy_gap = [&](uint32_t g0, uint32_t g1) {
        if (g1 <= g0) {
          return;
        }
        const uint8_t* ram =
            memory_->TranslatePhysical<const uint8_t*>(g0);
        if (ram) {
          shared_memory_->NoteCpuWrite(g0, g1 - g0);
          std::memcpy(reassert_buffer_contents + g0, ram, g1 - g0);
        }
      };
      for (const auto& span : owned) {
        copy_gap(cursor, span.first);
        cursor = std::max(cursor, span.second);
      }
      copy_gap(cursor, frag_end);
    };
    for (const PendingWriteback& pending : pending_writebacks_) {
      if (!pending.gpu_current) {
        continue;
      }
      for (const auto& published : published_ranges) {
        if (page_span_overlap(pending.guest_addr, pending.range_bytes(),
                              published.first, published.second)) {
          uint32_t span_start = pending.guest_addr & ~(page_size - 1);
          uint32_t span_end =
              (pending.guest_addr + pending.range_bytes() + page_size - 1) &
              ~(page_size - 1);
          refresh_foreign_fragment(span_start, pending.guest_addr);
          refresh_foreign_fragment(pending.guest_addr + pending.range_bytes(),
                                   span_end);
          // Lean re-assert: validity bits only, NO FireWatches — the watches
          // for this record already fired at its creation-time marking, and
          // re-firing per drain tore down resolved-target bridges every
          // frame (probe #4: 143,725 vs 13,219 slot registrations).
          const auto ranges = reassert_ranges(pending);
          if (GuestRamWatchOverlaps(pending.guest_addr, pending.range_bytes())) {
            std::string list;
            for (const auto& [r0, rlen] : ranges) {
              list += fmt::format(" {:08X}+{:X}", r0, rlen);
            }
            XELOGW("GuestRamWatch reassert seq={} {:08X}+{:X} armed={} "
                   "ranges:{}",
                   pending.authority_sequence, pending.guest_addr,
                   pending.range_bytes(), pending.lazy_armed, list);
          }
          for (const auto& [r0, rlen] : ranges) {
            shared_memory_->ReassertGpuWritten(r0, rlen);
          }
          break;
        }
      }
    }
  }
}

metal::ProducerDrainOutcome MetalCommandProcessor::DrainPendingWritebacks(
    metal::MemexportBoundaryEvidence boundary_evidence, uint32_t filter_base,
    uint32_t filter_size, uint64_t filter_authority_sequence) {
  metal::ProducerDrainOutcome outcome;
  struct PublishTimingScope {
    MetalCommandProcessor* self;
    std::chrono::steady_clock::time_point t0 = std::chrono::steady_clock::now();
    ~PublishTimingScope() {
      self->publish_ns_ += uint64_t(
          std::chrono::duration_cast<std::chrono::nanoseconds>(
              std::chrono::steady_clock::now() - t0)
              .count());
      self->publish_calls_ += 1;
    }
  } publish_timing_scope{this};
  // Ranges whose publication this drain executed (and whose page-granular
  // invalidation may have over-cleared a straddling neighbor). Used by the
  // scoped re-assert at the end of the function.
  std::vector<std::pair<uint32_t, uint32_t>> published_ranges;
  // Resolve guest-memory writebacks (the CPU-side exposure loop and any
  // fence-after-copy data). S7: a staging buffer is final only once its
  // submission completed — process those, keep the rest pending (with the
  // synchronous EndFrameEncoder wait every entry is completed by the time
  // any drain site runs, so this is behavior-neutral until S8).
  uint64_t completed = completed_submission_.load(std::memory_order_acquire);
  if (SkipConsumerWaitEnabled()) {
    // CEILING PROBE (see ResolvePendingProducerDependencies): every tagged
    // record is treated as complete so publication proceeds with whatever
    // bytes the staging/shared buffers hold RIGHT NOW -- possibly mid-write.
    // Memory-safe (shared-storage reads of live allocations) but data-stale by
    // design. This lie is scoped to the publication gates in this function;
    // completion actions, arena retirement, and PublishCompletedSubmission
    // still run on real completion facts.
    completed = UINT64_MAX;
  }
  DrainPendingMemexports(boundary_evidence, filter_base, filter_size,
                         filter_authority_sequence, completed,
                         published_ranges, outcome);
  DrainPendingResolveWritebacks(boundary_evidence, filter_base, filter_size,
                                filter_authority_sequence, completed,
                                published_ranges, outcome);
  ReassertPendingGpuCurrentRanges(published_ranges);
  return outcome;
}

metal::ProducerDrainOutcome
MetalCommandProcessor::DrainSelectedPendingProducers(
    const metal::ConsumerDecision& decision,
    metal::MemexportBoundaryEvidence boundary_evidence) {
  // DecideConsumer returns selected records in their cross-kind registration
  // order. Delegate the loop/merge/stop-on-failure policy to the shared
  // selective-drain executor and, per selected record, match it back to the
  // existing queues by its unique authority sequence and reuse the established
  // convergence implementation. This adds no queue or ownership state: the selection is a
  // transient value, successful convergence still retires the original pending
  // record, and a failed convergence keeps this record and the untouched suffix
  // pending so a later retry cannot invert authority order.
  // The boundary evidence is only forwarded, never produced or upgraded here:
  // this function performs no commit and no wait, so it has nothing to prove.
  return metal::DrainSelectedProducers(
      decision, [&](const metal::PendingProducer& producer) {
        return DrainPendingWritebacks(boundary_evidence, producer.range.start(),
                                      producer.range.length(),
                                      producer.sequence);
      });
}

MetalCommandProcessor::ProducerDependencyOutcome
MetalCommandProcessor::ResolvePendingProducerDependencies(
    const metal::ConsumerDecision& decision_in) {
  // An empty selection adds no commit, wait or drain (the early no-op below);
  // answer it before copying the decision (XE_METAL_HOSTREAD_FAST=0 copies).
  if (HostReadFastEnabled() && decision_in.selected.empty()) {
    if (SeamTimingEnabled()) {
      if (auto* seam_c = seam_timing_.ConsumerSlot(decision_in.consumer)) {
        ++seam_c->consultations;
        ++seam_c->empty_early_outs;
      }
    }
    return ProducerDependencyOutcome{};
  }
  // Stage 2: a swap / fence-packet full-domain publication arms its
  // GPU-current records for demand-driven publication instead of copying
  // them; only the rest (staging resolves, memexports, untagged records)
  // continue through the wait-and-drain path below.
  metal::ConsumerDecision decision = decision_in;
  if (lazy_full_domain_request_ && LazyPublishEnabled() &&
      lazy_read_callback_handle_ && !trace_writer_.is_open() &&
      !trace_playback_context() &&
      decision.consumer == metal::ConsumerKind::kHostCpuRead &&
      !decision.selected.empty()) {
    std::vector<metal::PendingProducer> eager;
    eager.reserve(decision.selected.size());
    const uint64_t completed_now =
        completed_submission_.load(std::memory_order_acquire);
    // Both queues are in authority-sequence (registration) order and the
    // selection is sorted by sequence, so one merge walk finds each record.
    // The former scan per producer was quadratic: Gears of War Judgment's
    // EVENT_WRITE_SHD full-domain publications against ~200 pending records
    // put 16% of the command-processor thread in this loop (2026-10-17). A
    // selection out of order restarts the walk; a record not at the walk
    // position (queue out of order) falls back to the scan.
    size_t wb_walk = 0, me_walk = 0;
    uint64_t last_sequence = 0;
    auto find_writeback = [&](uint64_t sequence) -> PendingWriteback* {
      while (wb_walk < pending_writebacks_.size() &&
             pending_writebacks_[wb_walk].authority_sequence < sequence) {
        ++wb_walk;
      }
      if (wb_walk < pending_writebacks_.size() &&
          pending_writebacks_[wb_walk].authority_sequence == sequence) {
        return &pending_writebacks_[wb_walk];
      }
      for (PendingWriteback& wb : pending_writebacks_) {
        if (wb.authority_sequence == sequence) {
          return &wb;
        }
      }
      return nullptr;
    };
    auto find_memexport = [&](uint64_t sequence) -> PendingMemexport* {
      while (me_walk < pending_memexports_.size() &&
             pending_memexports_[me_walk].authority_sequence < sequence) {
        ++me_walk;
      }
      if (me_walk < pending_memexports_.size() &&
          pending_memexports_[me_walk].authority_sequence == sequence) {
        return &pending_memexports_[me_walk];
      }
      for (PendingMemexport& me : pending_memexports_) {
        if (me.authority_sequence == sequence) {
          return &me;
        }
      }
      return nullptr;
    };
    for (const metal::PendingProducer& p : decision.selected) {
      if (p.sequence < last_sequence) {
        wb_walk = 0;
        me_walk = 0;
      }
      last_sequence = p.sequence;
      bool armed = false;
      if (p.state == metal::TransitState::kGpuCurrentShared && p.submission) {
        if (PendingWriteback* wb = find_writeback(p.sequence)) {
          if (!wb->lazy_armed) {
            ArmLazyPublication(*wb);
          }
          armed = wb->lazy_armed != 0;
        }
      }
      if (!armed && p.state == metal::TransitState::kPendingMemexport &&
          p.submission) {
        if (PendingMemexport* me = find_memexport(p.sequence)) {
          if (!me->lazy_armed) {
            ArmLazyMemexport(*me);
          }
          armed = me->lazy_armed != 0;
        }
      }
      if (armed) {
        continue;
      }
      // Opportunistic publication for what cannot be armed (untagged
      // records): publish now only if the GPU has already finished it,
      // otherwise leave it pending for the next fence packet or swap. No
      // CPU wait is spent at a full-domain publication; a consumer that
      // needs the bytes earlier still drains through its own request.
      if (p.submission && p.submission > completed_now) {
        continue;
      }
      eager.push_back(p);
    }
    decision.selected = std::move(eager);
    if (decision.selected.empty()) {
      ProducerDependencyOutcome outcome;
      outcome.complete = true;
      return outcome;
    }
  }
  // Consumer attribution layer (metal_seam_timing.h). `inclusive` covers the
  // whole request and CONTAINS the nested stages; they are recorded separately
  // and never summed together.
  const bool seam_on = SeamTimingEnabled();
  metal::SeamTimingAccumulator::PerConsumer* seam_c = nullptr;
  uint64_t seam_incl0 = 0;
  if (seam_on) {
    seam_c = seam_timing_.ConsumerSlot(decision.consumer);
    if (seam_c) {
      ++seam_c->consultations;
      seam_incl0 = SeamNowNs();
    }
  }
  ProducerDependencyOutcome outcome;
  if (decision.selected.empty()) {
    // Early no-op: a disjoint (or no-pending) consumer adds no commit, wait, or
    // drain.
    if (seam_c) {
      ++seam_c->empty_early_outs;
    }
    return outcome;
  }
  if (seam_c) {
    ++seam_c->non_empty;
    for (const auto& p : decision.selected) {
      if (p.state == metal::TransitState::kPendingResolve) {
        ++seam_c->selected_resolve;
      } else {
        ++seam_c->selected_memexport;
      }
    }
  }
  if (decision.action ==
      metal::AuthorityAction::kOrderAgainstGpuProducers) {
    // Stage B ordering path (reopen 4.1): every selected producer is
    // GPU-current and this consumer reads the shared buffer. The producing
    // dispatch encoded into the frame command buffer before the consuming
    // draw (or into an already-committed submission ahead in the queue),
    // and the shared MTLBuffer is hazard-tracked, so ordering is satisfied
    // by construction — no commit, no wait, no drain. The records stay
    // pending; only an ordinary boundary's RAM publication retires them,
    // preserving demand CPU visibility.
    static uint32_t s_gpu_ordering_serves = 0;
    if (s_gpu_ordering_serves++ < 8 || (s_gpu_ordering_serves & 1023) == 0) {
      XELOGI(
          "MetalCommandProcessor: GPU-ordered consumer serve #{} ({} "
          "producers, max_order_submission={})",
          s_gpu_ordering_serves, decision.selected.size(),
          decision.max_order_submission);
    }
    if (seam_c) {
      seam_c->inclusive.Record(SeamNowNs() - seam_incl0);
    }
    return outcome;
  }
  // Factual denominator, counted in BOTH flag states so an ON arm's shares are
  // read against a comparable OFF arm rather than against itself.
  need_wait_meter_.CountRequest();

  // TASK 2.1 boundary attribution (census only). This is the point every
  // consumer kind passes through with a non-empty selection, i.e. every
  // boundary actually taken. Bucketing by the producer states SELECTED (not
  // by the ranges requested) answers the question Stage B turns on: a
  // boundary held only by memexport records is untouched by a resolve-side
  // mechanism, and one held only by resolve records is untouched by a
  // memexport-side one.
  if (ServingCensusEnabled()) {
    bool has_resolve = false;
    bool has_memexport = false;
    for (const metal::PendingProducer& p : decision.selected) {
      if (p.state == metal::TransitState::kPendingMemexport) {
        has_memexport = true;
      } else {
        has_resolve = true;
      }
    }
    metal::ServingCensus::RecordBoundary(uint32_t(decision.consumer),
                                         has_resolve, has_memexport);
  }

  // The submission the OPEN frame command buffer will get, or 0 when no buffer
  // is open. ONE guarded read, shared by both paths below: the existing
  // `frame_command_buffer_` guard is what makes CurrentEncodingSubmission()
  // meaningful, and nothing between here and its uses can open or close a
  // buffer.
  //
  // For the boundary path this is `boundary_submission`, the real boundary
  // captured BEFORE the commit so the proof does not depend on the record. That
  // proof exists because an UNTAGGED record cannot describe its own finality;
  // since the async promotion untagged is the ROLLBACK shape rather than the
  // default (S7TagsOff() is false unless XE_METAL_ASYNC=0 or an S7 kill switch
  // is set), which is exactly what makes the need-based classification below
  // decidable for the ordinary record.
  const uint64_t boundary_submission =
      frame_command_buffer_ ? CurrentEncodingSubmission() : 0;

  // Route A classification (OpenSpec optimize-need-based-consumer-waits, D1),
  // behind XE_METAL_NEED_BASED_WAITS (exact-1, default OFF). The corridor has
  // no classification logic of its own: the whole rule is the device-free
  // helper, and everything it cannot decide falls through to the unchanged
  // boundary path below.
  metal::NeedBasedWaitClassification need_class;
  const bool need_based_enabled = NeedBasedWaitsEnabled();
  if (need_based_enabled) {
    need_class = metal::ClassifyNeedBasedWait(
        decision.selected, completed_submission_.load(std::memory_order_acquire),
        boundary_submission);
    need_wait_meter_.RecordClassification(need_class);
  }

  metal::MemexportBoundaryEvidence boundary_evidence =
      metal::MemexportBoundaryEvidence::kNone;
  if (need_based_enabled && need_class.takes_need_path()) {
    // NEED-BASED PATH. Publication stays licensed by the SAME shared authority
    // gate the boundary path uses; the only thing that changed is how little
    // the corridor waits before consulting it. Evidence is deliberately kNone
    // (design D1a): every selected record here is tagged, the gate decides a
    // tagged record by its tag alone, and minting boundary evidence we did not
    // earn is precisely the failure this vocabulary exists to prevent.
    if (need_class.decision == metal::NeedBasedWaitDecision::kNarrowWait) {
      if (need_class.must_commit_open_buffer) {
        // A selected producer is still being encoded in the open buffer, so it
        // must be committed or the wait could never be satisfied. This is the
        // ASYNC commit -- no full wait -- which is the whole difference from
        // EndFrameEncoderAndWait.
        if (seam_c) {
          ++seam_c->cb_present_commits;
        }
        EndFrameEncoder(metal::SeamBoundaryReason::kConsumerDependency);
      }
      if (seam_c) {
        ++seam_c->wait_requested;
      }
      const uint64_t wait_t0 = SeamNowNs();
      bool did_block = false;
      ScopedPacingWaitSite pacing_site(kPacingDrainNeed);
      const bool waited =
          WaitForSubmission(need_class.wait_submission, 4000, &did_block);
      const uint64_t wait_ns = SeamNowNs() - wait_t0;
      need_wait_meter_.RecordWait(wait_ns, did_block, /*timed_out=*/!waited);
      if (seam_c) {
        seam_c->required_wait.Record(wait_ns);
        if (did_block) {
          ++seam_c->wait_blocked;
        }
      }
      if (!waited) {
        // Fail closed exactly as the boundary path does: incomplete outcome, no
        // partial publication, no evidence minted. ONE side effect is NEW and
        // intended (design D1): when no selected tag lived in the open buffer
        // we did not commit it, so unrelated open-buffer work is still
        // uncommitted here, where the historical path had always committed
        // before waiting. The corridor no longer commits work it does not need,
        // and a later boundary commits that work normally.
        if (seam_c) {
          ++seam_c->wait_timeout;
          ++seam_c->failed;
          seam_c->inclusive.Record(SeamNowNs() - seam_incl0);
        }
        outcome.complete = false;
        return outcome;
      }
      PumpCompletedActions();
    }
    // kPublishImmediate falls straight through: no commit, no wait. The drain
    // re-acquires the completed high-water itself and re-runs the gate per
    // record, so a producer that somehow is not complete retires nothing and
    // the consumer fails closed rather than publishing.
  } else if (SkipConsumerWaitEnabled()) {
    // CEILING-PROBE PATH (XE_METAL_SKIP_CONSUMER_WAIT=1, diagnostic only).
    // Same async commit the need-based narrow-wait path takes, then NO wait of
    // any kind, and boundary evidence minted WITHOUT the proof the boundary
    // path earns. The drain below then publishes stale bytes instead of
    // failing closed, so callers see the identical complete=true control flow
    // with only the waiting removed -- which is the entire point: the fps
    // delta between this arm and default bounds what ANY coherence redesign of
    // this corridor could recover. Correctness is intentionally broken here;
    // this branch must never influence a shipping configuration.
    if (seam_c && boundary_submission) {
      ++seam_c->cb_present_commits;
    }
    if (frame_command_buffer_) {
      EndFrameEncoder(metal::SeamBoundaryReason::kConsumerDependency);
    }
    PumpCompletedActions();
    boundary_evidence =
        metal::MemexportBoundaryEvidence::kSynchronousBoundaryCompleted;
  } else {
    // BOUNDARY PATH -- unchanged. One completion boundary for the whole
    // consumer request; the boundary was captured above, before the commit.
    if (seam_c && boundary_submission) {
      // A live buffer at the boundary means exactly one commit below (the
      // AndWait closes at most one buffer): present == commit here.
      ++seam_c->cb_present_commits;
    }
    EndFrameEncoderAndWait(metal::SeamBoundaryReason::kConsumerDependency);
    uint64_t required_submission =
        std::max(boundary_submission, decision.max_wait_submission);
    if (seam_c) {
      // Which term of max() dominated -- current boundary, an older selected
      // producer, an equal-and-nonzero tie, or BOTH ZERO. The zero case is
      // representable (untagged producers with no open buffer -- the
      // XE_METAL_ASYNC=0 rollback shape, or a record registered before any
      // submission existed) and is not a meaningful "tie", so it gets its own
      // bucket.
      uint32_t term;
      if (!boundary_submission && !decision.max_wait_submission) {
        term = uint32_t(metal::SeamBindingTerm::kZero);
      } else if (boundary_submission > decision.max_wait_submission) {
        term = uint32_t(metal::SeamBindingTerm::kBoundary);
      } else if (decision.max_wait_submission > boundary_submission) {
        term = uint32_t(metal::SeamBindingTerm::kProducer);
      } else {
        term = uint32_t(metal::SeamBindingTerm::kTie);
      }
      ++seam_c->binding[term];
    }
    uint64_t completed_high_water =
        completed_submission_.load(std::memory_order_acquire);
    if (required_submission > completed_high_water) {
      // "Requested" from this pre-check; "blocked" ONLY from WaitForSubmission's
      // locked re-check (out_did_block) -- the pre-check races with completion
      // and must never claim a stall (the function's own counting rule).
      if (seam_c) {
        ++seam_c->wait_requested;
      }
      const uint64_t seam_rw0 = seam_on ? SeamNowNs() : 0;
      bool did_block = false;
      ScopedPacingWaitSite pacing_site(kPacingDrainRequired);
      bool waited = WaitForSubmission(required_submission, 4000,
                                      seam_c ? &did_block : nullptr);
      if (seam_c) {
        seam_c->required_wait.Record(SeamNowNs() - seam_rw0);
        if (did_block) {
          ++seam_c->wait_blocked;
        }
      }
      if (!waited) {
        // Failed-wait path: the commit already happened but the drain did not.
        if (seam_c) {
          ++seam_c->wait_timeout;
          ++seam_c->failed;
          seam_c->inclusive.Record(SeamNowNs() - seam_incl0);
        }
        outcome.complete = false;
        return outcome;
      }
      PumpCompletedActions();
      completed_high_water =
          completed_submission_.load(std::memory_order_acquire);
    }

    // This is the ONLY place in the backend that can mint synchronous-boundary
    // evidence, and it does so from a measurement rather than from the fact that
    // it reached this line: EndFrameEncoderAndWait ran above, and the boundary it
    // established is proven to be at or below the high-water mark acquired after
    // the wait. A record carrying no owning submission is publishable only under
    // this proof, which is why it is threaded down through
    // DrainSelectedPendingProducers into DrainPendingWritebacks instead of being
    // re-derived at the convergence site.
    boundary_evidence =
        required_submission <= completed_high_water
            ? metal::MemexportBoundaryEvidence::kSynchronousBoundaryCompleted
            : metal::MemexportBoundaryEvidence::kNone;
  }

  const uint64_t seam_d0 = seam_on ? SeamNowNs() : 0;
  outcome.drain = DrainSelectedPendingProducers(decision, boundary_evidence);
  outcome.complete =
      metal::ConsumerPublicationComplete(decision, outcome.drain);
  if (seam_c) {
    seam_c->drain.Record(SeamNowNs() - seam_d0);
    seam_c->drained_records += outcome.drain.drained_records;
    seam_c->copied_bytes += outcome.drain.memexport_bytes_copied;
    seam_c->invalidated_entries += outcome.drain.invalidated_entries;
    if (outcome.complete) {
      ++seam_c->completed;
    } else {
      ++seam_c->failed;
    }
    seam_c->inclusive.Record(SeamNowNs() - seam_incl0);
  }
  return outcome;
}

bool MetalCommandProcessor::ResolveRamConsumerDependencies(
    metal::ConsumerKind consumer,
    const metal::GuestRangeSet& requested_ranges) {
  if (requested_ranges.empty()) {
    return true;
  }
  if (!deferred_writebacks_.empty() && !lazy_full_domain_request_) {
    const bool from_cpu =
        consumer != metal::ConsumerKind::kTexture &&
        consumer != metal::ConsumerKind::kVertex;
    for (const metal::GuestRange& r : requested_ranges.ranges()) {
      MaterializeDeferredWritebacksForRange(r.start(), r.length(), from_cpu);
    }
  }

  metal::ConsumerDecision decision = QueryPendingProducerDependencies(
      consumer, metal::ConsumerRequest::Uniform(requested_ranges));
  ProducerDependencyOutcome outcome =
      ResolvePendingProducerDependencies(decision);

  if (!outcome.complete) {
    XELOGE(
        "MetalCommandProcessor: {} RAM dependency convergence retired {} of "
        "{} selected producers",
        metal::ConsumerKindName(consumer), outcome.drain.drained_records,
        decision.selected.size());
    return false;
  }
  return true;
}

// Lazy memexport backlog bound. A routed memexport is armed for demand-driven
// RAM publication (a CPU read of its pages publishes it) and otherwise stays
// pending until a newer export covers its whole range. Call of Duty MW2/MW3/
// BO2 copy streamed texture data into their image pool through rasterizing
// memexport draws, the CPU never reads the pool back, and the copies rarely
// cover each other: MW3 kept ~17,000 pending records, MW2 ~4,300, and every
// texture, vertex and fence-packet consumer decision walked them (M1 Max MW3
// 27 fps, CP thread 99% busy, half of it in DecideConsumerIndexedImpl).
// Above the limit, the swap publishes the completed armed records to RAM (a
// memcpy from the shared buffer, the same convergence a ranged CPU read
// performs) and retires them. Only the completed prefix of the selection in
// authority order is drained, so there is no commit and no wait, and older
// overlapping producers still land first. Titles below the limit (every other
// title seen: at most a few pending exports) are untouched.
// XE_METAL_LAZY_MEMEXPORT_LIMIT=<n> sets the limit (default 256); 0 is the
// exact rollback.
void MetalCommandProcessor::TrimLazyMemexportBacklog() {
  static const uint32_t s_limit = [] {
    constexpr uint32_t kDefault = 256;
    const char* v = std::getenv("XE_METAL_LAZY_MEMEXPORT_LIMIT");
    if (!v || !v[0]) {
      return kDefault;
    }
    char* end = nullptr;
    const unsigned long n = std::strtoul(v, &end, 10);
    if (end == v || *end) {
      XELOGW(
          "XE_METAL_LAZY_MEMEXPORT_LIMIT='{}' is malformed; using the default "
          "{}",
          v, kDefault);
      return kDefault;
    }
    return uint32_t(std::min<unsigned long>(n, UINT32_MAX));
  }();
  // A completed armed export whose stream range is larger than this is
  // published at the boundary instead of waiting for a CPU touch. Such a
  // range is the window the export may write, usually far more than it does:
  // Darksiders and Darksiders II export a few MB through a 60 MB window over
  // their streaming vertex pool, and while those records stayed armed the
  // game's CPU writes into the rest of the pool never reached the shared
  // buffer (57 records pending for good, the pool drawn from stale bytes:
  // stretched-polygon shards). The drain copies only the pages a record still
  // owns. XE_METAL_LAZY_MEMEXPORT_LARGE_MB=0 keeps large records armed (the
  // previous behavior).
  static const uint32_t s_large_bytes = [] {
    constexpr uint32_t kDefaultMb = 16;
    const char* v = std::getenv("XE_METAL_LAZY_MEMEXPORT_LARGE_MB");
    if (!v || !v[0]) {
      return kDefaultMb << 20;
    }
    char* end = nullptr;
    const unsigned long n = std::strtoul(v, &end, 10);
    if (end == v || *end) {
      return kDefaultMb << 20;
    }
    return uint32_t(std::min<unsigned long>(n, 4095)) << 20;
  }();
  const bool over_limit = s_limit && pending_memexports_.size() > s_limit;
  bool large_pending = false;
  if (!over_limit && s_large_bytes) {
    for (const PendingMemexport& me : pending_memexports_) {
      if (me.lazy_armed && me.size_bytes > s_large_bytes) {
        large_pending = true;
        break;
      }
    }
  }
  if (!over_limit && !large_pending) {
    return;
  }
  // Only armed records are the backlog; without lazy publication (rollback,
  // trace capture or playback) the boundaries publish exports eagerly.
  if (!lazy_read_callback_handle_ || trace_writer_.is_open() ||
      trace_playback_context()) {
    return;
  }
  const uint64_t completed =
      completed_submission_.load(std::memory_order_acquire);
  metal::GuestRangeSet ranges;
  uint32_t candidates = 0;
  for (const PendingMemexport& me : pending_memexports_) {
    if (me.lazy_armed && me.submission && me.submission <= completed &&
        (over_limit || me.size_bytes > s_large_bytes)) {
      if (ranges.Add(metal::GuestRange::FromBaseLength(me.base_address,
                                                       me.size_bytes))) {
        ++candidates;
      }
    }
  }
  if (ranges.empty()) {
    return;
  }
  ranges.Normalize();
  metal::ConsumerDecision decision = QueryPendingProducerDependencies(
      metal::ConsumerKind::kHostCpuRead,
      metal::ConsumerRequest::Uniform(ranges));
  // The selection is in authority (registration) order and closed over older
  // overlapping producers. It can also hold newer, still running producers
  // that overlap a candidate: stop at the first incomplete record so nothing
  // waits and nothing newer than it is published ahead of it.
  size_t prefix = 0;
  while (prefix < decision.selected.size() &&
         metal::ProducerComplete(decision.selected[prefix], completed)) {
    ++prefix;
  }
  decision.selected.erase(decision.selected.begin() + ptrdiff_t(prefix),
                          decision.selected.end());
  if (decision.selected.empty()) {
    return;
  }
  decision.await = false;
  decision.max_wait_submission = 0;
  decision.requires_gpu_ordering = false;
  decision.max_order_submission = 0;
  decision.drain = true;
  decision.action = metal::AuthorityAction::kDrainMatchingRecords;
  const size_t pending_before = pending_memexports_.size();
  const metal::ProducerDrainOutcome drained = DrainSelectedPendingProducers(
      decision, metal::MemexportBoundaryEvidence::kNone);
  static uint32_t s_trims = 0;
  ++s_trims;
  if (s_trims <= 8 || (s_trims & 255) == 0) {
    XELOGI(
        "MetalLazyMemexportTrim #{} swap#{}: pending exports {} -> {} (limit "
        "{}, {} completed armed), drained {} records ({} exports, {} bytes "
        "copied, {} texture entries invalidated)",
        s_trims, swap_count_, pending_before, pending_memexports_.size(),
        s_limit, candidates, drained.drained_records,
        drained.memexport_records, drained.memexport_bytes_copied,
        drained.invalidated_entries);
  }
}

bool MetalCommandProcessor::PrepareGuestMemoryForHostRead(
    uint32_t guest_address, uint32_t length) {
  if (!length) {
    return true;
  }
  if (!deferred_writebacks_.empty() && !lazy_full_domain_request_) {
    MaterializeDeferredWritebacksForRange(guest_address, length,
                                          /*from_cpu=*/true);
  }
  std::optional<metal::GuestRange> exact_range =
      metal::GuestRange::FromExactBaseLength(guest_address, length);
  if (!exact_range) {
    XELOGE(
        "MetalCommandProcessor: rejected out-of-domain host read {:08X}+{}",
        guest_address, length);
    return false;
  }
  // Fast path (XE_METAL_HOSTREAD_FAST, default on): a range on which no
  // pending producer has a page has no dependency -- the indexed query's own
  // fast-empty answer -- so skip building the request (Red Dead issues
  // thousands of INDIRECT_BUFFER packets per frame, each preparing its
  // command list for a host read). Not with the diagnostic log below.
  const bool s_hostread_log_fast = metal::GetMetalEnvFlags().hostread_log;
  const bool s_producer_index = metal::GetMetalEnvFlags().producer_index;
  if (HostReadFastEnabled() && s_producer_index && !s_hostread_log_fast &&
      !lazy_full_domain_request_) {
    EnsureProducerIndex();
    const ProducerIndex& index = producer_index_;
    bool any = false;
    const uint32_t first = exact_range->start() >> 16;
    const uint32_t last = (exact_range->end() - 1u) >> 16;
    for (uint32_t page = first; page <= last && page < 8192u && !any; ++page) {
      any = (index.pages[page >> 6] >> (page & 63u)) & 1u;
    }
    if (!any) {
      return true;
    }
  }
  metal::GuestRangeSet requested;
  requested.Add(exact_range);
  // XE_METAL_HOSTREAD_LOG=1: name the producers a ranged host read converges
  // (attribution for the per-frame host_cpu_read wait in the seam report).
  if (metal::GetMetalEnvFlags().hostread_log) {
    static uint32_t s_logs = 0;
    metal::ConsumerDecision d = metal::DecideConsumer(
        metal::ConsumerKind::kHostCpuRead, requested,
        SnapshotPendingProducers(),
        completed_submission_.load(std::memory_order_acquire));
    if (!d.selected.empty() && s_logs++ < 32) {
      std::string sel;
      for (const auto& p : d.selected) {
        sel += fmt::format(
            " {:08X}(+{}){}sub{}", p.range.start(), p.range.length(),
            p.state == metal::TransitState::kPendingMemexport
                ? "M"
                : (p.state == metal::TransitState::kGpuCurrentShared ? "G"
                                                                      : "R"),
            p.submission);
      }
      XELOGW("MetalHostRead {:08X}+{} await={} encoding={} producers={}:{}",
             guest_address, length, d.await ? 1 : 0,
             CurrentEncodingSubmission(), d.selected.size(), sel);
    }
  }
  return ResolveRamConsumerDependencies(metal::ConsumerKind::kHostCpuRead,
                                        requested);
}

// XE_METAL_GPU_BUSY=1: GPU busy time of the frame submissions (union of the
// command buffers' GPUStartTime..GPUEndTime; one queue, so the intervals are
// ordered and only overlap at the edges), reported per frame with
// MetalFrameStats. Lets an on/off arm read GPU ms/frame without a trace.
namespace {
struct GpuBusyAccumulator {
  std::mutex mutex;
  double last_end = 0.0;
  double busy_s = 0.0;
};
GpuBusyAccumulator& GpuBusy() {
  static GpuBusyAccumulator accumulator;
  return accumulator;
}
}  // namespace

bool MetalCommandProcessor::GpuBusyTimingEnabled() {
  static const bool enabled = [] {
    const char* v = std::getenv("XE_METAL_GPU_BUSY");
    return v && v[0] == '1' && !v[1];
  }();
  return enabled;
}

void MetalCommandProcessor::NoteGpuBusyInterval(double start, double end) {
  if (!(end > start) || start <= 0.0) {
    return;
  }
  // A command buffer that never ran on the GPU (faulted, or dropped by the
  // driver) can report a garbage end stamp; one such interval would push
  // last_end years ahead and clamp every later interval to zero for the rest
  // of the run (Banjo/Judgment attribution 2026-10-15 read 0.00 ms after one
  // 48037563206 ms interval). Reject anything over 5 s or in the future.
  const double now = [NSProcessInfo processInfo].systemUptime;
  if (end - start > 5.0 || end > now + 1.0) {
    return;
  }
  GpuBusyAccumulator& accumulator = GpuBusy();
  std::lock_guard<std::mutex> lock(accumulator.mutex);
  double begin = std::max(start, accumulator.last_end);
  if (end > begin) {
    accumulator.busy_s += end - begin;
  }
  accumulator.last_end = std::max(accumulator.last_end, end);
}

double MetalCommandProcessor::ConsumeGpuBusySeconds() {
  GpuBusyAccumulator& accumulator = GpuBusy();
  std::lock_guard<std::mutex> lock(accumulator.mutex);
  double busy = accumulator.busy_s;
  accumulator.busy_s = 0.0;
  return busy;
}

void MetalCommandProcessor::InitializeResidencySet(void* device_ptr,
                                                   void* queue_ptr) {
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL_RESIDENCY_SET");
    return !(v && v[0] == '0' && !v[1]);
  }();
  if (!s_enabled || !device_ptr || !queue_ptr || !texture_cache_) {
    return;
  }
  if (@available(macOS 15.0, *)) {
    id<MTLDevice> device = (__bridge id<MTLDevice>)device_ptr;
    id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)queue_ptr;
    MTLResidencySetDescriptor* desc = [[MTLResidencySetDescriptor alloc] init];
    desc.label = @"xenia bindless textures";
    desc.initialCapacity = 4096;
    NSError* error = nil;
    id<MTLResidencySet> set = [device newResidencySetWithDescriptor:desc
                                                               error:&error];
    if (!set) {
      XELOGW("MetalResidencySet: unavailable ({}); per-encoder sweep stays",
             error ? [[error localizedDescription] UTF8String] : "nil");
      return;
    }
    [queue addResidencySet:set];
    residency_set_ = (__bridge_retained void*)set;
    // Heap coalescing (XE_METAL_RESIDENCY_HEAP_COALESCE=0 rolls back): any
    // texture suballocated from an MTLHeap (all texture-cache, shared-cache,
    // snapshot, and fitted textures, plus their texture views) becomes
    // permanently resident when its owning MTLHeap is added once to the
    // residency set. This eliminates per-frame add/remove/commit thrashing
    // and IOGPUResourceGroupUpdateResources kernel traps (~12-28 ms/f on SR4).
    const bool s_residency_heap_coalesce =
        metal::GetMetalEnvFlags().residency_heap_coalesce;
    auto residency_key = [s_residency_heap_coalesce](void* texture_bridge) -> void* {
      if (!texture_bridge) {
        return nullptr;
      }
      if (s_residency_heap_coalesce) {
        __unsafe_unretained id<MTLTexture> tex =
            (__bridge id<MTLTexture>)texture_bridge;
        for (uint32_t depth = 0; tex && depth < 4; ++depth) {
          id<MTLHeap> heap = tex.heap;
          if (heap) {
            return (__bridge void*)heap;
          }
          tex = tex.parentTexture;
        }
      }
      return texture_bridge;
    };
    texture_cache_->SetResidencyHooks(
        [this, residency_key](void* texture_bridge) {
          void* key = residency_key(texture_bridge);
          if (!key || !residency_members_.insert(key).second) {
            return;
          }
          if (@available(macOS 15.0, *)) {
            [(__bridge id<MTLResidencySet>)residency_set_
                addAllocation:(__bridge id<MTLAllocation>)key];
          }
          residency_set_dirty_ = true;
          ++residency_adds_;
        },
        [this, residency_key, s_residency_heap_coalesce](void* texture_bridge) {
          if (s_residency_heap_coalesce && texture_bridge) {
            if (residency_key(texture_bridge) != texture_bridge) {
              return;  // Owning MTLHeap stays resident until Shutdown.
            }
          }
          if (!residency_members_.erase(texture_bridge)) {
            return;
          }
          if (@available(macOS 15.0, *)) {
            [(__bridge id<MTLResidencySet>)residency_set_
                removeAllocation:(__bridge id<MTLAllocation>)texture_bridge];
          }
          residency_set_dirty_ = true;
          ++residency_removes_;
        });
    // Textures that already hold slots (none at construction; defensive).
    resident_sweep_scratch_.clear();
    texture_cache_->AppendAllTextures(resident_sweep_scratch_);
    for (void* t : resident_sweep_scratch_) {
      void* key = residency_key(t);
      if (key && residency_members_.insert(key).second) {
        [set addAllocation:(__bridge id<MTLAllocation>)key];
        residency_set_dirty_ = true;
      }
    }
    XELOGI("MetalResidencySet: attached to the command queue (per-encoder "
           "texture sweep off, heap_coalesce={})",
           s_residency_heap_coalesce ? 1 : 0);
  }
}

void MetalCommandProcessor::FlushResidencySet() {
  if (!residency_set_ || !residency_set_dirty_) {
    return;
  }
  if (@available(macOS 15.0, *)) {
    [(__bridge id<MTLResidencySet>)residency_set_ commit];
  }
  residency_set_dirty_ = false;
  ++residency_commits_;
}

void MetalCommandProcessor::ReconcileResidencySet() {
  if (!residency_set_ || !texture_cache_) {
    return;
  }
  const bool s_residency_heap_coalesce =
      metal::GetMetalEnvFlags().residency_heap_coalesce;
  resident_sweep_scratch_.clear();
  texture_cache_->AppendAllTextures(resident_sweep_scratch_);
  texture_cache_->AppendRetiredTextures(resident_sweep_scratch_);
  if (shared_texture_cache_) {
    shared_texture_cache_->AppendAllTextures(resident_sweep_scratch_);
  }
  std::unordered_set<void*> reachable;
  reachable.reserve(resident_sweep_scratch_.size() + 16);
  if (s_residency_heap_coalesce && texture_cache_->texture_heaps_enabled()) {
    const uint32_t heap_count = texture_cache_->texture_heap_count();
    for (uint32_t h = 0; h < heap_count; ++h) {
      if (void* hp = texture_cache_->texture_heap(h)) {
        reachable.insert(hp);
      }
    }
  }
  if (@available(macOS 15.0, *)) {
    id<MTLResidencySet> set = (__bridge id<MTLResidencySet>)residency_set_;
    for (void* t : resident_sweep_scratch_) {
      void* key = t;
      if (s_residency_heap_coalesce && t) {
        __unsafe_unretained id<MTLTexture> mt = (__bridge id<MTLTexture>)t;
        for (uint32_t depth = 0; mt && depth < 4; ++depth) {
          id<MTLHeap> heap = mt.heap;
          if (heap) {
            key = (__bridge void*)heap;
            break;
          }
          mt = mt.parentTexture;
        }
      }
      if (!key) {
        continue;
      }
      reachable.insert(key);
      if (residency_members_.insert(key).second) {
        [set addAllocation:(__bridge id<MTLAllocation>)key];
        residency_set_dirty_ = true;
        ++residency_adds_;
      }
    }
    for (auto it = residency_members_.begin();
         it != residency_members_.end();) {
      if (reachable.count(*it)) {
        ++it;
        continue;
      }
      [set removeAllocation:(__bridge id<MTLAllocation>)*it];
      it = residency_members_.erase(it);
      residency_set_dirty_ = true;
      ++residency_reconcile_removes_;
    }
    FlushResidencySet();
  }
}

void MetalCommandProcessor::ShutdownResidencySet(void* queue_ptr) {
  if (!residency_set_) {
    return;
  }
  if (texture_cache_) {
    texture_cache_->SetResidencyHooks(nullptr, nullptr);
  }
  if (@available(macOS 15.0, *)) {
    id<MTLResidencySet> set =
        (__bridge_transfer id<MTLResidencySet>)residency_set_;
    if (queue_ptr) {
      [(__bridge id<MTLCommandQueue>)queue_ptr removeResidencySet:set];
    }
    [set endResidency];
    (void)set;
  }
  residency_set_ = nullptr;
  residency_members_.clear();
  XELOGI("MetalResidencySet: adds={} removes={} commits={}", residency_adds_,
         residency_removes_, residency_commits_);
}

bool MetalCommandProcessor::PrepareGuestMemoryForCompletionExposure() {
  // Completion notifications do not identify the range the guest CPU will
  // inspect next. Publish every existing deferred producer before exposing the
  // signal; the query is still a strict no-op when the pending set is empty.
  static const bool s_memo = [] {
    const char* v = std::getenv("XE_METAL_COMPLETION_EXPOSURE_MEMO");
    return !(v && v[0] == '0' && !v[1]);
  }();
  auto fingerprint = [&]() {
    CompletionExposureFingerprint f;
    f.writebacks = pending_writebacks_.size();
    f.memexports = pending_memexports_.size();
    f.sequence = memory_authority_sequence_;
    f.completed = completed_submission_.load(std::memory_order_acquire);
    f.encoding = CurrentEncodingSubmission();
    return f;
  };
  if (s_memo && completion_exposure_valid_ &&
      fingerprint() == completion_exposure_last_) {
    ++completion_exposure_skips_;
    return true;
  }
  ++completion_exposure_runs_;
  if (SeamTimingEnabled() && (completion_exposure_runs_ & 1023) == 0) {
    XELOGI("MetalCompletionExposure: runs={} skips={} pending={}+{}",
           completion_exposure_runs_, completion_exposure_skips_,
           pending_writebacks_.size(), pending_memexports_.size());
  }
  metal::GuestRangeSet requested;
  requested.Add(metal::GuestRange::FromBaseLength(
      0, static_cast<uint32_t>(SharedMemory::kBufferSize)));
  signal_since_commit_.store(5, std::memory_order_release);
  // The guest treats a completion signal (INTERRUPT, EVENT_WRITE_SHD/EXT) as
  // "the GPU has finished", so GPU-current work in the open buffer must finish
  // before the signal is exposed, not only be committed. With a commit alone
  // the command processor ran on and encoded more resolves to the same pages,
  // and the guest's reads behind the signal faulted on records still in the
  // new open buffer (stale reads, which see whatever RAM last held). Mass
  // Effect's Earth shot then wrapped its colours for a frame: 10-14 frames
  // per run -> 0 and stale reads 2.6k -> 0, still at 30 fps (2026-10-14).
  // Waiting at MEM_WRITE / COND_WRITE fences or at swap did not help.
  // The wait is per title (metal_completion_wait): the CPU then idles while
  // the GPU finishes, every frame, and the GPU idles while the CPU encodes.
  // Library-wide it cut Red Dead Redemption 26.8 -> 11.8 fps, Skate 2 30 ->
  // 18.3 and LEGO Star Wars II 60 -> 24.8 on the M1 Max (2026-10-15).
  CommitOpenFaultableWork(CompletionWaitEnabled(),
                          cvars::metal_completion_wait_exports);
  lazy_full_domain_request_ = true;
  const bool ok = ResolveRamConsumerDependencies(
      metal::ConsumerKind::kHostCpuRead, requested);
  lazy_full_domain_request_ = false;
  // Fingerprint the state AFTER the effects (drains retire records, waits
  // advance the completed submission): a repeat against this state is a no-op.
  completion_exposure_last_ = fingerprint();
  completion_exposure_valid_ = ok;
  return ok;
}

void MetalCommandProcessor::CommitOpenFaultableWork(bool wait,
                                                    bool wait_for_exports) {
  if (!LazyPublishEnabled() || !lazy_read_callback_handle_ ||
      trace_writer_.is_open() || trace_playback_context() ||
      !frame_command_buffer_) {
    return;
  }
  // A fault can only wait on committed work: close the open command buffer
  // (no wait) when it holds a GPU-current record, so the completion the guest
  // is about to observe is also one its reads can converge on. Memexport
  // records are armed for faults the same way as resolve writebacks.
  const uint64_t encoding = CurrentEncodingSubmission();
  bool open_record = false;
  for (const PendingWriteback& wb : pending_writebacks_) {
    if (wb.gpu_current && wb.submission == encoding) {
      open_record = true;
      break;
    }
  }
  bool open_export = false;
  if (FenceCommitEnabled()) {
    for (const PendingMemexport& me : pending_memexports_) {
      if (me.lazy_armed && me.submission == encoding) {
        open_export = true;
        break;
      }
    }
  }
  open_record = open_record || open_export;
  // metal_completion_wait_exports: Rise of the Tomb Raider flashes unless the
  // GPU has finished the open exports when the guest sees the signal
  // (2026-10-28, waiting for open resolves alone also removes it, but costs
  // the M4 mini about 1 fps more).
  wait = wait || (wait_for_exports && open_export);
  if (open_record) {
    if (wait) {
      EndFrameEncoderAndWait(metal::SeamBoundaryReason::kConsumerDependency);
    } else {
      EndFrameEncoder(metal::SeamBoundaryReason::kConsumerDependency);
    }
  }
}

void MetalCommandProcessor::PrepareGuestMemoryForFenceWrite(
    GuestSignalKind kind) {
  signal_since_commit_.store(uint32_t(kind) + 1, std::memory_order_release);
  // MEM_WRITE / memory COND_WRITE fences: Halo 3 polls such a fence and then
  // reads the GPU-written pages behind it; with the producing work still in
  // the open command buffer every fault read prior contents (~46k stale reads
  // in 3 minutes of its intro, white exposure frames on the pod descent).
  // XE_METAL_FENCE_COMMIT=0 restores the previous behavior. Scratch and
  // read-pointer writebacks are attributed only (stale_by_signal_): committing
  // at scratch writebacks did not reduce Dead to Rights' stale reads.
  if (FenceCommitEnabled() && (kind == GuestSignalKind::kMemWrite ||
                               kind == GuestSignalKind::kCondWrite)) {
    CommitOpenFaultableWork(false);
  }
}

// A CPU read of a page whose memexport or resolve is still in the open
// command buffer sees the prior contents and asks for nothing (only writes
// request a commit), so a guest thread that polls such a page while the CP
// waits on that thread deadlocks. Battlefield 3 gates each frame's command
// recording on a job that a memexport draw makes runnable by writing its
// queue slot, then waits with WAIT_REG_MEM for the recording to end; when
// nothing committed the export in between, the slot never changed and the
// game froze. On the console the export has run by the time the CP reaches
// the wait. A wait that has slept XE_METAL_WAIT_COMMIT_US (default 1000;
// 0 = the first missed poll) commits the open buffer (no wait) when it
// holds such a record; the readers' faults then wait for its completion
// and publish it. Committing at the first missed poll instead raised Gears
// of War: Judgment from 19 to 30 commits per frame, where the waits end on
// their own. XE_METAL_WAIT_COMMIT=0 restores the previous behavior.
uint64_t MetalCommandProcessor::WaitRegMemStallUs() const {
  static const uint64_t s_us = [] {
    const char* off = std::getenv("XE_METAL_WAIT_COMMIT");
    if (off && off[0] == '0' && !off[1]) {
      return UINT64_MAX;
    }
    const char* v = std::getenv("XE_METAL_WAIT_COMMIT_US");
    return v && v[0] ? uint64_t(std::strtoull(v, nullptr, 10)) : 1000ull;
  }();
  return s_us;
}

void MetalCommandProcessor::OnWaitRegMemStalled() {
  ServiceLazyCommitRequest();
  CommitOpenFaultableWork(false);
}

bool MetalCommandProcessor::FlushPendingWritebacksForWait(
    uint32_t guest_address) {
  if (!deferred_writebacks_.empty()) {
    MaterializeDeferredWritebacksForRange(guest_address, 4, /*from_cpu=*/true);
  }
  // A wait blocks the command stream before swap, so an intersecting deferred
  // producer must converge now. The common executor retires only the selected
  // records; disjoint resolve/memexport traffic keeps its normal swap cadence.
  metal::GuestRangeSet requested;
  requested.Add(metal::GuestRange::FromBaseLength(guest_address, 4));
  return ResolveRamConsumerDependencies(metal::ConsumerKind::kWait,
                                        requested);
}

struct MetalCommandProcessor::SwapPresentSelection {
  id<MTLTexture> source_rt = nil;
  uint32_t present_width = 1280;
  uint32_t present_height = 720;
  const char* present_source_path = "test-pattern";
  uint32_t present_guest_swizzle = 0x688u;  // X,Y,Z,W
  id<MTLTexture> scene_depth_rt = nil;
  bool scene_depth_reversed = true;
};

void MetalCommandProcessor::RunSwapStaleScanAndGpuTrace() {
  // Diagnostic (XE_METAL_STALE_SCAN=<swaps>): every N swaps, with the GPU
  // idle, compare the shared buffer's uploaded pages against guest RAM and
  // log the ranges that differ (a guest write the invalidation missed).
  // XE_METAL_STALE_SCAN_FIX=1 also invalidates them, as a CPU write would.
  {
    static const uint32_t s_stale_scan = [] {
      const char* v = std::getenv("XE_METAL_STALE_SCAN");
      return v ? uint32_t(strtoul(v, nullptr, 10)) : 0u;
    }();
    static const bool s_stale_fix =
        std::getenv("XE_METAL_STALE_SCAN_FIX") != nullptr;
    static uint32_t s_stale_swaps = 0;
    if (s_stale_scan && shared_memory_ && !shared_memory_->is_zero_copy() &&
        ++s_stale_swaps % s_stale_scan == 0) {
      EndFrameEncoderAndWait(metal::SeamBoundaryReason::kDebugProbe);
      std::vector<std::pair<uint32_t, uint32_t>> ranges;
      id<MTLBuffer> buffer =
          (__bridge id<MTLBuffer>)shared_memory_->GetBuffer();
      const uint32_t compared = shared_memory_->FindStaleMirrorRanges(
          static_cast<const uint8_t*>(buffer.contents), &ranges);
      uint64_t stale_bytes = 0;
      std::string list;
      for (const auto& [start, end] : ranges) {
        stale_bytes += end - start;
        if (list.size() < 1200) {
          list += fmt::format(" {:08X}+{:X}", start, end - start);
        }
      }
      XELOGW("MetalStaleScan swap={} pages={} stale_ranges={} stale_KB={}{}",
             s_stale_swaps, compared, ranges.size(), stale_bytes >> 10, list);
      for (size_t i = 0; i < ranges.size() && i < 4; ++i) {
        XELOGW("MetalStaleScan   {:08X}: {}", ranges[i].first,
               memory_->DescribePhysicalWatch(ranges[i].first));
      }
      // XE_METAL_STALE_SCAN_GPU=1: also compare the valid + GPU-written pages
      // the base scan skips, classified by whether a pending producer or the
      // lazy table still accounts for the difference. A differing page that
      // neither owns is RAM and the buffer disagreeing with nobody to
      // reconcile them.
      static const bool s_stale_gpu =
          std::getenv("XE_METAL_STALE_SCAN_GPU") != nullptr;
      if (s_stale_gpu) {
        const uint32_t shift = shared_memory_->validity_page_size_log2();
        const uint32_t page_size = 1u << shift;
        const uint8_t* mirror = static_cast<const uint8_t*>(buffer.contents);
        uint32_t gpu_pages = 0, differ_owned = 0, differ_pending = 0,
                 differ_orphan = 0;
        std::string orphans;
        for (uint32_t page = 0; page < (SharedMemory::kBufferSize >> shift);
             ++page) {
          if (!shared_memory_->IsPageValid(page) ||
              !shared_memory_->IsPageGpuWritten(page)) {
            continue;
          }
          ++gpu_pages;
          const uint32_t address = page << shift;
          const uint8_t* ram =
              memory_->TranslatePhysical<const uint8_t*>(address);
          if (!ram || !std::memcmp(ram, mirror + address, page_size)) {
            continue;
          }
          if (lazy_publication_.OwnsAny(address, page_size)) {
            ++differ_owned;
          } else if (shared_memory_->AnyPendingGpuProducerSpan(address,
                                                               page_size)) {
            ++differ_pending;
          } else {
            ++differ_orphan;
            if (orphans.size() < 600) {
              uint32_t first = 0;
              while (first < page_size && ram[first] == mirror[address + first]) {
                ++first;
              }
              uint32_t ram_word = 0, buf_word = 0;
              std::memcpy(&ram_word, ram + (first & ~3u), 4);
              std::memcpy(&buf_word, mirror + address + (first & ~3u), 4);
              orphans += fmt::format(" {:08X}(+{:X} ram={:08X} buf={:08X})",
                                     address, first, xe::byte_swap(ram_word),
                                     xe::byte_swap(buf_word));
            }
          }
        }
        XELOGW(
            "MetalStaleScanGpu swap={} gpu_pages={} differ_owned={} "
            "differ_pending={} differ_orphan={}{}",
            s_stale_swaps, gpu_pages, differ_owned, differ_pending,
            differ_orphan, orphans);
      }
      if (s_stale_fix) {
        for (const auto& [start, end] : ranges) {
          shared_memory_->MemoryInvalidationCallback(start, end - start, true,
                                                     true);
        }
      }
    }
  }
  // XE_METAL_GPUTRACE=<path.gputrace> [XE_METAL_GPUTRACE_FRAME=N, default
  // 600]: a programmatic Xcode GPU capture of one frame at swap N, written
  // for the Xcode GPU debugger / shader profiler (the only reader of
  // per-pipeline registers and occupancy). Needs MTL_CAPTURE_ENABLED=1 in
  // the environment before the device is created.
  // XE_METAL_GPUTRACE_TRIGGER=<file> replaces the swap-number trigger with
  // existence of a caller-owned marker file. One attempt per process; the
  // marker is never changed or removed by the emulator.
  {
    static const char* const s_trace_path = std::getenv("XE_METAL_GPUTRACE");
    static const char* const s_trace_trigger =
        std::getenv("XE_METAL_GPUTRACE_TRIGGER");
    static const uint32_t s_trace_frame = [] {
      const char* v = std::getenv("XE_METAL_GPUTRACE_FRAME");
      return v ? uint32_t(strtoul(v, nullptr, 10)) : 600u;
    }();
    static uint32_t s_trace_swaps = 0;
    static bool s_trace_active = false;
    static bool s_trace_attempted = false;
    if (s_trace_path && s_trace_path[0]) {
      ++s_trace_swaps;
      MTLCaptureManager* manager = [MTLCaptureManager sharedCaptureManager];
      if (s_trace_active) {
        [manager stopCapture];
        s_trace_active = false;
        XELOGI("MetalCommandProcessor: GPU trace written to {}", s_trace_path);
      } else if (!s_trace_attempted && [&] {
                   if (s_trace_trigger && s_trace_trigger[0]) {
                     struct stat marker;
                     return stat(s_trace_trigger, &marker) == 0;
                   }
                   return s_trace_swaps == s_trace_frame;
                 }()) {
        s_trace_attempted = true;
        auto* provider = static_cast<xe::ui::metal::MetalProvider*>(
            graphics_system_->provider());
        if (![manager supportsDestination:MTLCaptureDestinationGPUTraceDocument]) {
          XELOGW(
              "MetalCommandProcessor: GPU trace documents unsupported "
              "(MTL_CAPTURE_ENABLED=1 not set before launch?)");
        } else if (provider && provider->command_queue()) {
          MTLCaptureDescriptor* desc = [[MTLCaptureDescriptor alloc] init];
          desc.captureObject =
              (__bridge id<MTLCommandQueue>)provider->command_queue();
          desc.destination = MTLCaptureDestinationGPUTraceDocument;
          desc.outputURL = [NSURL
              fileURLWithPath:[NSString stringWithUTF8String:s_trace_path]];
          NSError* error = nil;
          if ([manager startCaptureWithDescriptor:desc error:&error]) {
            s_trace_active = true;
            XELOGI("MetalCommandProcessor: GPU trace capture started at swap {}",
                   s_trace_swaps);
          } else {
            XELOGW("MetalCommandProcessor: GPU trace capture failed: {}",
                   error ? [[error localizedDescription] UTF8String] : "?");
          }
        }
      }
    }
  }
}

void MetalCommandProcessor::LogSwapTelemetryAndCensuses(uint32_t count) {
  if (FramePacingCensusEnabled()) {
    // Vblanks between swaps (1, 2, 3, 4, 5+), command-processor active time
    // per frame (wall minus WAIT_REG_MEM sleep; 4 ms buckets, last >= 48 ms)
    // and the swap's lateness after the latest vblank (2 ms buckets).
    struct PacingWindow {
      uint64_t last_vblank_index = 0;
      int64_t last_swap_ns = 0;
      uint32_t vblanks[5] = {};
      uint32_t active[13] = {};
      uint32_t phase[9] = {};
      double active_ms_sum = 0.0, wall_ms_sum = 0.0, gpu_wait_ms_sum = 0.0;
      uint32_t frames = 0;
      uint64_t last_gpu_waited_ns = 0;
      uint32_t last_draws = 0, last_commits = 0, last_uploads = 0;
      uint64_t last_site_ns[kPacingWaitSiteCount] = {};
      uint64_t last_ring_idle_ns = 0;
      double ring_idle_ms_sum = 0.0;
      double site_ms_sum[kPacingWaitSiteCount] = {};
    };
    static PacingWindow s_pacing;
    FramePacingClock& clock = GetFramePacingClock();
    const int64_t now_ns = FramePacingNowNs();
    const uint64_t vblank_index =
        clock.vblank_index.load(std::memory_order_acquire);
    const uint64_t waited_ns =
        clock.cp_waited_ns.exchange(0, std::memory_order_relaxed);
    if (s_pacing.last_swap_ns) {
      const double wall_ms = double(now_ns - s_pacing.last_swap_ns) * 1e-6;
      const double active_ms =
          std::max(0.0, wall_ms - double(waited_ns) * 1e-6);
      const uint64_t vblanks = vblank_index - s_pacing.last_vblank_index;
      ++s_pacing.vblanks[std::min<uint64_t>(vblanks ? vblanks - 1 : 0, 4)];
      ++s_pacing.active[std::min<uint32_t>(uint32_t(active_ms / 4.0), 12)];
      const double phase_ms =
          double(now_ns - clock.last_vblank_ns.load(std::memory_order_relaxed)) *
          1e-6;
      ++s_pacing.phase[std::min<uint32_t>(
          uint32_t(std::max(0.0, phase_ms) / 2.0), 8)];
      s_pacing.active_ms_sum += active_ms;
      s_pacing.wall_ms_sum += wall_ms;
      ++s_pacing.frames;
      // Slow frames: what a frame whose command-processor work passes 32 ms
      // did that a normal one did not.
      const double gpu_wait_ms =
          double(clock.gpu_waited_ns.load(std::memory_order_relaxed) -
                 s_pacing.last_gpu_waited_ns) *
          1e-6;
      double site_ms[kPacingWaitSiteCount];
      for (int k = 0; k < kPacingWaitSiteCount; ++k) {
        const uint64_t v =
            g_pacing_wait_site_ns[k].load(std::memory_order_relaxed);
        site_ms[k] = double(v - s_pacing.last_site_ns[k]) * 1e-6;
        s_pacing.site_ms_sum[k] += site_ms[k];
      }
      const uint32_t frame_draws = draw_count_ - s_pacing.last_draws;
      const uint32_t frame_commits = frame_commit_count_ - s_pacing.last_commits;
      const uint32_t uploads =
          texture_cache_ ? texture_cache_->upload_count() : 0u;
      const uint32_t frame_uploads =
          uploads >= s_pacing.last_uploads ? uploads - s_pacing.last_uploads
                                           : uploads;
      s_pacing.gpu_wait_ms_sum += gpu_wait_ms;
      const double ring_idle_ms =
          double(clock.ring_idle_ns.load(std::memory_order_relaxed) -
                 s_pacing.last_ring_idle_ns) *
          1e-6;
      s_pacing.ring_idle_ms_sum += ring_idle_ms;
      static uint32_t s_slow_logs = 0;
      // XE_FRAME_PACING_SLOW_AFTER=<swap>: first swap that may log (default
      // 12000, past boot); a frame also logs when its wall time passes
      // XE_FRAME_PACING_SLOW_WALL_MS (default 0 = off), to catch hitches
      // whose time is not command-processor work.
      static const uint32_t s_slow_after = [] {
        const char* v = std::getenv("XE_FRAME_PACING_SLOW_AFTER");
        return v ? uint32_t(std::strtoul(v, nullptr, 10)) : 12000u;
      }();
      static const double s_slow_wall_ms = [] {
        const char* v = std::getenv("XE_FRAME_PACING_SLOW_WALL_MS");
        return v ? std::strtod(v, nullptr) : 0.0;
      }();
      if ((active_ms > 32.0 || (s_slow_wall_ms > 0.0 && wall_ms > s_slow_wall_ms)) &&
          count >= s_slow_after && s_slow_logs < 400) {
        ++s_slow_logs;
        XELOGI("FramePacingSlow swap#{}: cp active {:.2f} ms (ring idle {:.2f}, gpu wait {:.2f}: "
               "cap {:.2f} sync {:.2f} drain {:.2f}/{:.2f} ring {:.2f} seam "
               "{:.2f}) wall {:.2f} vblanks {} draws {} commits {} "
               "tex-uploads {}",
               count, active_ms, ring_idle_ms, gpu_wait_ms, site_ms[0], site_ms[1],
               site_ms[2], site_ms[3], site_ms[4], site_ms[5], wall_ms,
               vblanks, frame_draws, frame_commits, frame_uploads);
      }
    }
    s_pacing.last_swap_ns = now_ns;
    s_pacing.last_vblank_index = vblank_index;
    s_pacing.last_gpu_waited_ns =
        clock.gpu_waited_ns.load(std::memory_order_relaxed);
    s_pacing.last_ring_idle_ns =
        clock.ring_idle_ns.load(std::memory_order_relaxed);
    for (int k = 0; k < kPacingWaitSiteCount; ++k) {
      s_pacing.last_site_ns[k] =
          g_pacing_wait_site_ns[k].load(std::memory_order_relaxed);
    }
    s_pacing.last_draws = draw_count_;
    s_pacing.last_commits = frame_commit_count_;
    s_pacing.last_uploads =
        texture_cache_ ? texture_cache_->upload_count() : 0u;
    if (s_pacing.frames >= 128) {
      auto join = [](const uint32_t* v, size_t n) {
        std::string out;
        for (size_t i = 0; i < n; ++i) {
          out += fmt::format("{}{}", i ? " " : "", v[i]);
        }
        return out;
      };
      XELOGI(
          "FramePacing swap#{}: wall {:.2f} ms/frame, cp active {:.2f} "
          "ms/frame (ring idle {:.2f}, gpu wait {:.2f}: cap {:.2f} sync {:.2f} drain "
          "{:.2f}/{:.2f} ring {:.2f} seam {:.2f}) | vblanks/frame [1,2,3,4,5+] {} | cp active [4 ms "
          "buckets] {} | swap after vblank [2 ms buckets] {}",
          count, s_pacing.wall_ms_sum / s_pacing.frames,
          s_pacing.active_ms_sum / s_pacing.frames,
          s_pacing.ring_idle_ms_sum / s_pacing.frames,
          s_pacing.gpu_wait_ms_sum / s_pacing.frames,
          s_pacing.site_ms_sum[0] / s_pacing.frames,
          s_pacing.site_ms_sum[1] / s_pacing.frames,
          s_pacing.site_ms_sum[2] / s_pacing.frames,
          s_pacing.site_ms_sum[3] / s_pacing.frames,
          s_pacing.site_ms_sum[4] / s_pacing.frames,
          s_pacing.site_ms_sum[5] / s_pacing.frames, join(s_pacing.vblanks, 5),
          join(s_pacing.active, 13), join(s_pacing.phase, 9));
      PacingWindow fresh;
      fresh.last_swap_ns = s_pacing.last_swap_ns;
      fresh.last_vblank_index = s_pacing.last_vblank_index;
      fresh.last_gpu_waited_ns = s_pacing.last_gpu_waited_ns;
      fresh.last_draws = s_pacing.last_draws;
      fresh.last_commits = s_pacing.last_commits;
      fresh.last_uploads = s_pacing.last_uploads;
      fresh.last_ring_idle_ns = s_pacing.last_ring_idle_ns;
      for (int k = 0; k < kPacingWaitSiteCount; ++k) {
        fresh.last_site_ns[k] = s_pacing.last_site_ns[k];
      }
      s_pacing = fresh;
    }
  }
  if (ZPDCensusEnabled()) {
    // Occlusion-culling pops seen from the draw side (XE_GPU_ZPD_CENSUS): a
    // frame whose draw count falls at least K below both neighbours (dip1),
    // or two frames below the frames around them (dip2). dip1_all_neighbours
    // needs the frame below all four of t-2..t+2, so a title that alternates
    // work between frames (Mafia II: ~15 draws) does not count. Logged every
    // 128 swaps, cumulative.
    static uint32_t s_last_total = draw_count_;
    static uint32_t s_hist[5] = {};
    static uint64_t s_frames = 0;
    static uint64_t s_dip1[3] = {};
    static uint64_t s_dip2[3] = {};
    static uint64_t s_dip1_parity[3] = {};
    static const uint32_t kDipK[3] = {5, 20, 50};
    uint32_t frame_draws = draw_count_ - s_last_total;
    s_last_total = draw_count_;
    for (int i = 0; i < 4; ++i) {
      s_hist[i] = s_hist[i + 1];
    }
    s_hist[4] = frame_draws;
    if (++s_frames >= 5) {
      // s_hist[3] is the candidate frame (one frame of look-ahead), s_hist[2]
      // and s_hist[3] the candidate pair.
      for (int k = 0; k < 3; ++k) {
        uint32_t lo1 = std::min(s_hist[2], s_hist[4]);
        if (s_hist[3] + kDipK[k] <= lo1) {
          ++s_dip1[k];
        }
        uint32_t lo2 = std::min(s_hist[1], s_hist[4]);
        if (std::max(s_hist[2], s_hist[3]) + kDipK[k] <= lo2) {
          ++s_dip2[k];
        }
        uint32_t lop = std::min(s_hist[0], s_hist[4]);
        if (s_hist[2] + kDipK[k] <= lop && s_hist[2] + kDipK[k] <= s_hist[1] &&
            s_hist[2] + kDipK[k] <= s_hist[3]) {
          ++s_dip1_parity[k];
        }
      }
    }
    // XE_GPU_ZPD_CENSUS=3 also logs 64 consecutive per-frame draw counts
    // every 1024 swaps, to tell a one-off dip from an alternating pattern.
    static const bool s_series = [] {
      const char* v = std::getenv("XE_GPU_ZPD_CENSUS");
      return v && v[0] == '3';
    }();
    static std::string s_series_text;
    if (s_series && (count & 1023) < 64) {
      s_series_text += fmt::format(" {}", frame_draws);
      if ((count & 1023) == 63) {
        XELOGI("ZPDDrawSeries swap#{}:{}", count, s_series_text);
        s_series_text.clear();
      }
    }
    if ((count & 127) == 0 && count) {
      XELOGI(
          "ZPDDrawDips swap#{} frames={} last={} dip1[5={} 20={} 50={}] "
          "dip2[5={} 20={} 50={}] dip1_all_neighbours[5={} 20={} 50={}]",
          count, s_frames, frame_draws, s_dip1[0], s_dip1[1], s_dip1[2],
          s_dip2[0], s_dip2[1], s_dip2[2], s_dip1_parity[0],
          s_dip1_parity[1], s_dip1_parity[2]);
    }
  }
  if (PassCensusEnabled()) {
    pass_census_.NoteFrame();
    if (render_target_cache_) {
      render_target_cache_->NotePackCensusSwap();
    }
  }
  // Task 1.1 shader/pipeline build census. NoteSwap closes this frame's build
  // accumulator, which is what separates startup cost from an in-frame stall —
  // neither is recoverable from a single total.
  {
    MetalShaderBuildCensus& build_census = GetMetalShaderBuildCensus();
    build_census.NoteSwap();
    if ((count & 127) == 0 && count) {
      XELOGI("{}", build_census.Report("periodic"));
    }
  }
  if (pipeline_cache_) {
    pipeline_cache_->MaybeSaveBinaryArchiveOnSwap();
    pipeline_cache_->FlushShaderStorage();
  }
  HandlePendingMemoryPressure();
  // Frame-cost telemetry: commits per frame is the frame-split count (each is
  // a full commit + waitUntilCompleted stall — hazard flushes, captures,
  // writeback waits). Logged every 128 swaps with the wall-clock frame rate.
  {
    static uint32_t s_last_commits = 0;
    static uint32_t s_last_draws = 0;
    static std::chrono::steady_clock::time_point s_last_time =
        std::chrono::steady_clock::now();
    if ((count & 127) == 0 && count) {
      auto now = std::chrono::steady_clock::now();
      float secs =
          std::chrono::duration<float>(now - s_last_time).count();
      // Memory-leak telemetry: physical footprint every stats tick — a
      // steadily climbing number is a leak long before the system pauses.
      double footprint_mb = ProcessFootprintMiB();
      // The device's GPU-resident allocation alongside the process footprint:
      // the two diverge when driver-side allocations (not in phys_footprint)
      // grow, which is what an "Insufficient Memory" command-buffer completion
      // is about.
      uint64_t gpu_alloc_mb = 0;
      if (auto* provider = static_cast<xe::ui::metal::MetalProvider*>(
              graphics_system_->provider())) {
        if (id<MTLDevice> device =
                (__bridge id<MTLDevice>)provider->device()) {
          gpu_alloc_mb = uint64_t(device.currentAllocatedSize) >> 20;
        }
      }
      XELOGI(
          "MetalFrameStats swap#{}: {:.1f} fps, {:.2f} commits/frame, "
          "{:.0f} draws/frame, {:.0f} MB footprint, {:.1f} tex-uploads/frame, "
          "slots {}/{} (free {}, stale {}), gpu-alloc {} MB, faults {}",
          count, 128.0f / std::max(secs, 0.001f),
          float(frame_commit_count_ - s_last_commits) / 128.0f,
          float(draw_count_ - s_last_draws) / 128.0f, footprint_mb,
          texture_cache_ ? float(texture_cache_->ConsumeUploadCount()) / 128.0f
                         : 0.0f,
          texture_cache_ ? texture_cache_->slots_used() : 0,
          texture_cache_ ? texture_cache_->slots_capacity() : 0,
          texture_cache_ ? texture_cache_->slots_free() : 0,
          texture_cache_ ? texture_cache_->slots_stale() : 0, gpu_alloc_mb,
          cb_error_count_);
      if (discrete_mirror_) {
        XELOGI(
            "MetalDiscreteMirror swap#{}: uploads {:.1f}/frame {:.1f} KB/frame, "
            "readbacks {:.1f}/frame {:.1f} KB/frame",
            count, double(discrete_upload_blits_) / 128.0,
            double(discrete_upload_bytes_) / 128.0 / 1024.0,
            double(discrete_readback_blits_) / 128.0,
            double(discrete_readback_bytes_) / 128.0 / 1024.0);
        discrete_upload_blits_ = discrete_upload_bytes_ = 0;
        discrete_readback_blits_ = discrete_readback_bytes_ = 0;
        if (MetalSharedMemory::OnDemandReadbackEnabled()) {
          MetalSharedMemory::VramFetchStats fs =
              shared_memory_->ConsumeVramFetchStats();
          XELOGI("MetalDiscreteFetch swap#{}: deferred {:.1f}/frame, fetches "
                 "{} ({:.1f} KB, {:.2f} ms), vram-newer {} ranges, hot {}",
                 count, double(discrete_deferred_ranges_) / 128.0, fs.fetches,
                 double(fs.bytes) / 1024.0, double(fs.ns) / 1e6, fs.entries,
                 fs.hot);
          discrete_deferred_ranges_ = 0;
          // A fetched origin is read back eagerly with every later write
          // ("hot"), and used to stay hot forever: an origin the CPU read
          // once, typically while loading, kept its frame readback for the
          // session. Hot origins now return to on-demand readback after a
          // number of these 128-swap windows that doubles with each re-fetch
          // (1 to 64; DecayVramHot). Radeon Pro 580X, 2026-11-07: AC3
          // 54.8 -> 56.6/57.0 fps (16 MB of readback a frame -> 0, no
          // re-fetch), Mafia II 78.9 -> 80.7/81.2 (13.5 MB), Bully 7 MB -> 0
          // at its 40 fps vsync step. Clearing every window instead re-fetched
          // origins the CPU keeps reading (Crysis 2 18 ms of fetch stalls per
          // 128 swaps vs 0.25). Discrete GPUs only (Apple has no mirror).
          // XE_METAL_VRAM_HOT_DECAY=0 keeps origins hot.
          static const bool s_hot_decay = [] {
            const char* v = std::getenv("XE_METAL_VRAM_HOT_DECAY");
            return !(v && v[0] == '0');
          }();
          if (s_hot_decay) {
            shared_memory_->DecayVramHot();
          }
        }
        if (texture_cache_ && texture_cache_->texture_heaps_enabled()) {
          XELOGI("MetalTextureHeaps swap#{}: {} heaps {} MiB, {} textures; "
                 "per frame: useHeaps {:.1f}, skipped {:.1f}, declared {:.1f}",
                 count, texture_cache_->texture_heap_count(),
                 texture_cache_->heap_bytes() >> 20,
                 texture_cache_->heap_texture_count(),
                 double(heap_declarations_) / 128.0,
                 double(heap_skipped_declarations_) / 128.0,
                 double(texture_declarations_) / 128.0);
          heap_declarations_ = heap_skipped_declarations_ = 0;
          texture_declarations_ = 0;
        }
      }
      if (encode_stream_ && encode_stream_->deferred()) {
        MetalEncodeStream::Stats es = encode_stream_->TakeStats();
        XELOGI(
            "MetalEncodeStream swap#{}: {:.0f} commits/frame, {:.1f} KB/frame, "
            "{:.1f} drains/frame ({:.1f} waited, {:.3f} ms/frame), "
            "{} ring-full waits, {} encoder sleeps, {:.1f} passes/frame on "
            "the encoder thread",
            count, double(es.commits) / 128.0,
            double(es.bytes) / 1024.0 / 128.0, double(es.drains) / 128.0,
            double(es.drain_waits) / 128.0,
            double(es.drain_wait_ns) / 1.0e6 / 128.0, es.full_waits,
            es.consumer_sleeps, double(es.passes) / 128.0);
      }
      if (bind_memo_.hits + bind_memo_.misses + bind_memo_.verified) {
        auto& m = bind_memo_;
        XELOGI("MetalBindMemo swap#{}: {:.1f} hits/frame, {:.1f} misses/frame, "
               "{} verified, {} mismatches",
               count, double(m.hits) / 128.0, double(m.misses) / 128.0,
               m.verified, m.mismatches);
        m.hits = m.misses = m.verified = 0;
      }
      if (GpuBusyTimingEnabled()) {
        double busy_ms = ConsumeGpuBusySeconds() * 1000.0;
        XELOGI("MetalGpuBusy swap#{}: {:.2f} ms/frame busy, {:.1f}% of wall",
               count, busy_ms / 128.0,
               100.0 * busy_ms / std::max(double(secs) * 1000.0, 0.001));
      }
      if (texture_cache_) {
        XELOGI("{}", texture_cache_->FormatDimensionCensus());
        MetalTextureCache::ByteCensus bc = texture_cache_->CensusBytes();
        if (direct_index_draws_) {
          XELOGI("MetalDirectIndex swap#{}: gpu-swapped {:.1f}/frame", count,
                 double(direct_index_draws_) / 128.0);
          direct_index_draws_ = 0;
        }
        if (shared_memory_ && MetalSharedMemory::VfetchRenameEnabled()) {
          XELOGI("MetalVfetchRename swap#{}: renames={} bytes={} refusals={}",
                 count, shared_memory_->vfetch_renames(),
                 shared_memory_->vfetch_rename_bytes(),
                 shared_memory_->vfetch_rename_refusals());
        }
        XELOGI("MetalTexBytes swap#{}: cache {} MB/{} parked {} MB/{} "
               "resolved {} MB/{} retired {} MB/{} residency-members {} "
               "(adds {} removes {} reconciled {} commits {})",
               count, bc.cache_bytes >> 20, bc.cache_count,
               bc.parked_bytes >> 20, bc.parked_count,
               bc.resolved_bytes >> 20, bc.resolved_count,
               bc.retired_bytes >> 20, bc.retired_count,
               residency_members_.size(), residency_adds_, residency_removes_,
               residency_reconcile_removes_, residency_commits_);
      }
      if (PassCensusEnabled()) {
        XELOGI("{}", pass_census_.Format("periodic", /*window=*/true));
        if (render_target_cache_) {
          XELOGI("{}", render_target_cache_->FormatRasterPairCensus(/*reset=*/true));
          XELOGI("{}", render_target_cache_->FormatPackCensus(/*reset=*/true));
        }
      }
      if (lazy_read_callback_handle_) {
        static metal::MetalLazyPublication::Stats s_last_lazy;
        auto st = lazy_publication_.stats();
        uint32_t armed_pending = 0, staging_depth = 0, staging_color = 0,
                 untagged = 0;
        for (const PendingWriteback& wb : pending_writebacks_) {
          armed_pending += wb.lazy_armed ? 1u : 0u;
          if (!wb.gpu_current) {
            if (wb.depth_encode) {
              ++staging_depth;
            } else {
              ++staging_color;
            }
          }
          untagged += wb.submission ? 0u : 1u;
        }
        XELOGI(
            "MetalLazyStats swap#{}: +{} armed records, +{} faults, +{} pages "
            "copied ({} KiB), +{} stale, +{} retired; pending {} (armed {}, "
            "staging depth {} color {}, untagged {}), owned pages {}, "
            "memexports pending {}",
            count, st.armed_records - s_last_lazy.armed_records,
            st.faults - s_last_lazy.faults,
            st.fault_pages_copied - s_last_lazy.fault_pages_copied,
            (st.fault_bytes_copied - s_last_lazy.fault_bytes_copied) / 1024,
            st.stale_reads - s_last_lazy.stale_reads,
            st.retired_records - s_last_lazy.retired_records,
            pending_writebacks_.size(), armed_pending, staging_depth,
            staging_color, untagged, lazy_publication_.armed_page_count(),
            pending_memexports_.size());
        XELOGI(
            "MetalStaleBySignal (cumulative): none={} memwrite={} condwrite={} "
            "scratch={} rptr={} exposure={} | partial pages {}",
            stale_by_signal_[0].load(), stale_by_signal_[1].load(),
            stale_by_signal_[2].load(), stale_by_signal_[3].load(),
            stale_by_signal_[4].load(), stale_by_signal_[5].load(),
            st.stale_partial_pages);
        s_last_lazy = st;
      }
      if (metal::GetMetalEnvFlags().untile_timing) {
        XELOGI("MetalUntileTiming swap#{}: {}; publish {:.2f} ms/frame "
               "({:.1f} drains/frame)",
               count,
               texture_cache_ ? texture_cache_->ConsumeUntileTimingReport(128)
                              : std::string("no legacy cache"),
               double(publish_ns_) / 1e6 / 128.0, float(publish_calls_) / 128.0f);
        publish_ns_ = 0;
        publish_calls_ = 0;
      }
      if (ScaleCoverageCensusEnabled()) {
        metal::ScaleCoverageCensus::Get().Dump(count);
      }
      if (ServingCensusEnabled()) {
        // Periodic by necessity: the emulator is killed, never shut down
        // cleanly, so an atexit dump would never run. Cumulative totals, so
        // any single tick is a complete reading of the run so far.
        using metal::ServingCensus;
        XELOGI(
            "MetalServingCensus swap#{}: gpu_served_declared_dependency={} "
            "(exact_cover={} bridge={}) | agreed_gpu_served={} "
            "agreed_ram={} not_resolve_backed={} unsafe_skips={}",
            count, ServingCensus::SpuriousDependencies(),
            ServingCensus::Get(ResolvedFetchService::kExactCoverSnapshot,
                               false),
            ServingCensus::Get(ResolvedFetchService::kBridgeSnapshot, false),
            ServingCensus::Get(ResolvedFetchService::kBridgeSnapshot, true) +
                ServingCensus::Get(ResolvedFetchService::kExactCoverSnapshot,
                                   true),
            ServingCensus::Get(ResolvedFetchService::kRamContent, false),
            ServingCensus::Get(ResolvedFetchService::kNotResolveBacked, false),
            ServingCensus::UnsafeSkips());
        XELOGI(
            "MetalServingCensus swap#{} requests: total={} boundary_avoided={} "
            "boundary_retained={} corrected_stricter={}",
            count, ServingCensus::Requests::Total().load(
                       std::memory_order_relaxed),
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
      s_last_commits = frame_commit_count_;
      s_last_draws = draw_count_;
      s_last_time = now;
    }
  }
}

void MetalCommandProcessor::SelectSwapPresentSource(
    void* queue_ptr, uint32_t frontbuffer_ptr, uint32_t frontbuffer_width,
    uint32_t frontbuffer_height, SwapPresentSelection* out) {
  id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)queue_ptr;
  id<MTLTexture> source_rt = nil;
  uint32_t present_width = 1280;
  uint32_t present_height = 720;
  // Prefer the snapshot the composite pass resolved into the frontbuffer base:
  // it's the guaranteed final image (the live shared RT may have been re-cleared
  // by a HUD pass drawn after the composite resolve).
  void* fb_snapshot = render_target_cache_
                          ? render_target_cache_->GetResolveSnapshot(frontbuffer_ptr)
                          : nullptr;
  // Some games assemble the frontbuffer with adjacent column resolves. The
  // per-base snapshot only contains the first column (F.E.A.R.: 768x720),
  // while stage-3 writebacks place every column at its exact address in guest
  // RAM. Presenting that partial snapshot crops / magnifies the frame. When
  // RAM is authoritative and the snapshot doesn't cover the requested guest
  // extent, prefer a full-size RAM frontbuffer upload.
  uint32_t requested_present_width =
      frontbuffer_width ? frontbuffer_width : 1280;
  uint32_t requested_present_height =
      frontbuffer_height ? frontbuffer_height : 720;
  bool partial_ram_backed_snapshot = false;
  bool canonical_ram_backed_snapshot = false;
  if (fb_snapshot && texture_cache_) {
    id<MTLTexture> snapshot_texture = (__bridge id<MTLTexture>)fb_snapshot;
    // Snapshot textures are at the draw resolution scale; compare guest pixels.
    bool snapshot_covers_frontbuffer =
        snapshot_texture.width / draw_resolution_scale_x_ >=
            requested_present_width &&
        snapshot_texture.height / draw_resolution_scale_y_ >=
            requested_present_height;
    partial_ram_backed_snapshot =
        !snapshot_covers_frontbuffer &&
        !texture_cache_->BridgeServes(frontbuffer_ptr,
                                      requested_present_width,
                                      requested_present_height);
    // A canonical color snapshot is the resolve destination representation:
    // copy_dest_swap is already packed into its channels. That representation
    // is correct for texture fetches (their guest swizzle decodes it), but it
    // is not directly displayable. Once its writeback has drained, the RAM
    // frontbuffer path is the shared decode oracle: it reverses the recorded
    // endian and copy_dest_swap before presenting. Legacy snapshots do not
    // bake copy_dest_swap into the texture, so they retain the direct path.
    // Only trust the canonical RAM layout when it was recorded for the base's
    // CURRENT snapshot generation. ram_color_layouts_ entries are never erased,
    // so a base once resolved as canonical color but re-registered this frame
    // by a different (legacy/depth) path would otherwise select the canonical
    // RAM decode over the correct snapshot, presenting stale/mis-decoded bytes.
    auto layout_gen_it = ram_color_layouts_.find(frontbuffer_ptr);
    if (render_target_cache_->sample_edram_raster_enabled() &&
        layout_gen_it != ram_color_layouts_.end()) {
      auto gen_it = resolve_snapshot_generation_.find(frontbuffer_ptr);
      canonical_ram_backed_snapshot =
          gen_it != resolve_snapshot_generation_.end() &&
          layout_gen_it->second.generation == gen_it->second;
    }
  }
  // Canonical snapshots with a recorded RAM layout used to be presented via
  // the CPU RAM decode (which reverses endian and copy_dest_swap). That path
  // reads guest RAM whose writeback may not have drained for this swap:
  // Gears of War 3 (4D5308AB, 2026-09-19) alternated luma 21 <-> 61 on
  // consecutive swaps (MetalFlicker, source ram-frontbuffer-canonical-
  // snapshot) — the menu background and the whole lit world pulsing. The
  // snapshot itself is complete at swap time and, presented through the swap
  // texture's fetch swizzle (the RequestSwapTexture contract, applied in the
  // refresher), needs no decode. That pulsing turned out to be the title's
  // occlusion queries (invalid-typed fetch constants), not the present, so
  // the snapshot present for the canonical 8-bit class is DEFAULT ON since
  // the 2026-09-27 counted gate (the RAM decode waited on the frame's own
  // resolve every swap; Gears 3 / DOA5 / VP checked live, headless
  // byte-identical on Gears 3 and DOA5). XE_METAL_PRESENT_SNAPSHOT=0
  // restores the RAM-decoded present.
  static const bool s_present_snapshot = [] {
    const char* v = std::getenv("XE_METAL_PRESENT_SNAPSHOT");
    return !(v && std::strcmp(v, "0") == 0);
  }();
  if (canonical_ram_backed_snapshot && s_present_snapshot &&
      !partial_ram_backed_snapshot) {
    canonical_ram_backed_snapshot = false;
  }
  bool prefer_ram_frontbuffer =
      partial_ram_backed_snapshot || canonical_ram_backed_snapshot;
  // Diagnostic: XE_METAL_PRESENT_BASE=<hex guest base> presents that resolved
  // snapshot instead of the frontbuffer, to inspect an intermediate scene RT
  // (G-buffer / pre-tonemap / bloom) via the dumped image.
  static const uint32_t s_present_base = [] {
    const char* dbg_base = std::getenv("XE_METAL_PRESENT_BASE");
    return dbg_base && dbg_base[0]
               ? uint32_t(std::strtoul(dbg_base, nullptr, 16))
               : 0u;
  }();
  if (s_present_base) {
    const uint32_t base = s_present_base;
    void* snap = render_target_cache_
                     ? render_target_cache_->GetResolveSnapshot(base)
                     : nullptr;
    if (snap) {
      source_rt = (__bridge id<MTLTexture>)snap;
      present_width = uint32_t(source_rt.width);
      present_height = uint32_t(source_rt.height);
      XELOGI("MetalCommandProcessor: DEBUG presenting snapshot base {:08X} ({}x{})",
             base, present_width, present_height);
      // Read back a few texels so values are exact, not eyeballed.
      id<MTLDevice> dev = source_rt.device;
      uint32_t rb_w = uint32_t(source_rt.width);
      id<MTLBuffer> rb =
          [dev newBufferWithLength:rb_w * 4 options:MTLResourceStorageModeShared];
      if (rb) {
        id<MTLCommandBuffer> rcb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> rbl = [rcb blitCommandEncoder];
        [rbl copyFromTexture:source_rt
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, source_rt.height / 2, 0)
                   sourceSize:MTLSizeMake(rb_w, 1, 1)
                     toBuffer:rb
            destinationOffset:0
       destinationBytesPerRow:rb_w * 4
     destinationBytesPerImage:rb_w * 4];
        [rbl endEncoding];
        [rcb commit];
        [rcb waitUntilCompleted];
        const uint32_t* words = static_cast<const uint32_t*>(rb.contents);
        const float* floats = reinterpret_cast<const float*>(rb.contents);
        XELOGI(
            "MetalCommandProcessor: DEBUG row[h/2] raw x0={:08X} x64={:08X} "
            "x320={:08X} x640={:08X} x1000={:08X} asf x320={} x640={}",
            words[0], words[64 % rb_w], words[320 % rb_w], words[640 % rb_w],
            words[1000 % rb_w], floats[320 % rb_w], floats[640 % rb_w]);
      }
    } else {
      XELOGW("MetalCommandProcessor: DEBUG present base {:08X} has no snapshot",
             base);
    }
  }
  // Which branch chose the present source — a transient black BLIP (distinct
  // from the exposure spiral) is a swap presenting a different/stale source
  // than its neighbors (fb snapshot missing for one frame -> fallback target,
  // or the fb snapshot pointer flipping to a freshly-cleared generation). The
  // MetalFlicker probe logs this at collapse events to fingerprint the blip.
  const char* present_source_path = "none";
  if (source_rt) {
    // already selected by the debug override
    present_source_path = "debug-base";
  } else if (fb_snapshot && !prefer_ram_frontbuffer) {
    source_rt = (__bridge id<MTLTexture>)fb_snapshot;
    // Use the snapshot's real extent so the present blit can't overrun it.
    present_width = uint32_t(source_rt.width);
    present_height = uint32_t(source_rt.height);
    present_source_path = "fb-snapshot";
  } else if (prefer_ram_frontbuffer) {
    if (lazy_read_callback_handle_) {
      // Host read of the frontbuffer (RAM decode): converge any
      // demand-published resolve under it first (ranged, eager).
      PrepareGuestMemoryForHostRead(
          frontbuffer_ptr,
          ((requested_present_width + 31u) & ~31u) * requested_present_height *
              4u);
    }
    void* ram_fb = GetRamFrontbufferTexture(
        frontbuffer_ptr, requested_present_width, requested_present_height);
    if (ram_fb) {
      source_rt = (__bridge id<MTLTexture>)ram_fb;
      present_width = uint32_t(source_rt.width);
      present_height = uint32_t(source_rt.height);
      present_source_path = canonical_ram_backed_snapshot
                                ? "ram-frontbuffer-canonical-snapshot"
                                : "ram-frontbuffer-partial-snapshot";
    } else {
      // Keep the old partial presentation as a last-resort fallback rather
      // than dropping the frame entirely if the RAM upload can't be made.
      source_rt = (__bridge id<MTLTexture>)fb_snapshot;
      present_width = uint32_t(source_rt.width);
      present_height = uint32_t(source_rt.height);
      present_source_path = "fb-snapshot-ram-fallback-failed";
    }
  } else if (frame_has_render_ && render_target_cache_ &&
             render_target_cache_->presentable_color_target()) {
    // Pre-resolve fallback (splash/menus before any frontbuffer snapshot): the
    // most recent BGRA8 color target drawn into. Present the guest frontbuffer
    // extent, not the (taller, shadow-map-capable) texture extent.
    if (!MsaaResolveOnStoreEnabled()) {
      render_target_cache_->ResolvePresentableMsaaCopy(
          PrepareTransferCommandBuffer(
              uint32_t(metal::MetalTransferSite::kPresentResolve)));
    }
    source_rt = (__bridge id<MTLTexture>)
                    render_target_cache_->presentable_color_target();
    present_width = frontbuffer_width ? frontbuffer_width : 1280;
    present_height = frontbuffer_height ? frontbuffer_height : 720;
    present_source_path = "presentable-fallback";
  } else {
    // No snapshot AND nothing rendered this frame: the frontbuffer content
    // lives only in guest RAM (CPU-decoded FMV) — the RequestSwapTexture
    // pattern. Upload and present it instead of the test pattern.
    if (lazy_read_callback_handle_) {
      // The RAM-decoded present is a host read of the frontbuffer: converge
      // any demand-published resolve under it first (ranged, eager).
      const uint32_t fb_w = frontbuffer_width ? frontbuffer_width : 1280;
      const uint32_t fb_h = frontbuffer_height ? frontbuffer_height : 720;
      PrepareGuestMemoryForHostRead(frontbuffer_ptr,
                                    ((fb_w + 31u) & ~31u) * fb_h * 4u);
    }
    void* ram_fb = GetRamFrontbufferTexture(
        frontbuffer_ptr, frontbuffer_width ? frontbuffer_width : 1280,
        frontbuffer_height ? frontbuffer_height : 720);
    if (ram_fb) {
      source_rt = (__bridge id<MTLTexture>)ram_fb;
      present_width = uint32_t(source_rt.width);
      present_height = uint32_t(source_rt.height);
      present_source_path = "ram-frontbuffer";
    }
  }
  // Guest swap-texture swizzle to apply to the presented snapshot (fetch
  // constant 0, the RequestSwapTexture contract); identity unless the census
  // block below selects it.
  constexpr uint32_t kIdentityGuestSwizzle = 0x688;  // X,Y,Z,W
  uint32_t present_guest_swizzle = kIdentityGuestSwizzle;
  {
    // Present-decode census (2026-09-18): the reference backends present the
    // frontbuffer through fetch constant 0 (RequestSwapTexture: format,
    // endian, guest swizzle) while this path presents the resolve snapshot's
    // render-target content directly. Log both sides whenever they change so
    // the composition can be checked per title (Forza Horizon 2 / Halo 3 /
    // ODST show R/B swapped).
    const auto& regs = *register_file_;
    const auto fetch0 = regs.GetTextureFetch(0);
    auto layout_it = ram_color_layouts_.find(frontbuffer_ptr);
    const bool has_layout = layout_it != ram_color_layouts_.end();
    const uint64_t key =
        (uint64_t(fetch0.format) << 48) | (uint64_t(fetch0.endianness) << 44) |
        (uint64_t(fetch0.swizzle) << 32) | (uint64_t(frontbuffer_ptr >> 12) << 8) |
        (has_layout ? (uint64_t(layout_it->second.swap_rb) << 4) |
                          (uint64_t(layout_it->second.endian) << 1) | 1u
                    : 0u);
    // Titles alternate front buffers, so "changed since last swap" logged
    // every swap (GTA IV: 23k lines in 7 minutes); remember the last few keys.
    static uint64_t s_swap_fetch_keys[8] = {~0ull, ~0ull, ~0ull, ~0ull,
                                           ~0ull, ~0ull, ~0ull, ~0ull};
    static uint32_t s_swap_fetch_next = 0;
    bool swap_fetch_seen = false;
    for (uint64_t seen : s_swap_fetch_keys) {
      if (seen == key) {
        swap_fetch_seen = true;
        break;
      }
    }
    if (!swap_fetch_seen) {
      s_swap_fetch_keys[s_swap_fetch_next++ & 7u] = key;
      XELOGI(
          "MetalSwapFetch: fb {:08X} {}x{} fetch0 base={:08X} fmt={} endian={} "
          "swizzle={:03X} size={}x{} | resolve layout {} swap_rb={} endian={}",
          frontbuffer_ptr, frontbuffer_width, frontbuffer_height,
          uint32_t(fetch0.base_address) << 12, uint32_t(fetch0.format),
          uint32_t(fetch0.endianness), uint32_t(fetch0.swizzle),
          uint32_t(fetch0.size_2d.width) + 1,
          uint32_t(fetch0.size_2d.height) + 1, has_layout ? "recorded" : "none",
          has_layout ? layout_it->second.swap_rb : 0u,
          has_layout ? layout_it->second.endian : 0u);
    }
    // Apply the fetch swizzle only where the source is the canonical resolve
    // snapshot (swap baked in, exactly what a texture fetch through this
    // constant would decode). The RAM-decoded and pre-resolve fallbacks hold
    // render-target content and keep their direct presentation.
    // XE_METAL_PRESENT_SWIZZLE=0 is the exact rollback.
    static const bool s_present_swizzle_off = [] {
      const char* v = std::getenv("XE_METAL_PRESENT_SWIZZLE");
      return v && std::strcmp(v, "0") == 0;
    }();
    if (!s_present_swizzle_off && render_target_cache_ &&
        render_target_cache_->sample_edram_raster_enabled() &&
        IsTextureFetchConstantServable(
            fetch0.type, cvars::gpu_allow_invalid_fetch_constants) &&
        fetch0.dimension == xenos::DataDimension::k2DOrStacked &&
        (uint32_t(fetch0.base_address) << 12) == frontbuffer_ptr) {
      present_guest_swizzle = uint32_t(fetch0.swizzle) & 0xFFFu;
    }
  }
  out->source_rt = source_rt;
  out->present_width = present_width;
  out->present_height = present_height;
  out->present_source_path = present_source_path;
  out->present_guest_swizzle = present_guest_swizzle;
  out->scene_depth_rt = nil;
  out->scene_depth_reversed = true;
  if (render_target_cache_ && !frame_depth_candidates_.empty() &&
      present_width >= 64 && present_height >= 64) {
    // Select the best full-frame R32Float scene depth snapshot resolved this
    // frame (rejecting shadow maps and low-res depth passes by size & aspect).
    const double target_aspect = double(present_width) / double(present_height);
    id<MTLTexture> best_depth = nil;
    uint32_t best_dir = 0;
    bool best_exact = false;
    for (auto it = frame_depth_candidates_.rbegin();
         it != frame_depth_candidates_.rend(); ++it) {
      void* snap_ptr =
          render_target_cache_->GetResolveSnapshot(it->copy_dest_base);
      if (!snap_ptr) continue;
      id<MTLTexture> snap = (__bridge id<MTLTexture>)snap_ptr;
      if (snap.textureType != MTLTextureType2D ||
          snap.pixelFormat != MTLPixelFormatR32Float) {
        continue;
      }
      const uint32_t sw = uint32_t(snap.width);
      const uint32_t sh = uint32_t(snap.height);
      if (sw < (present_width * 3u) / 4u || sh < (present_height * 3u) / 4u ||
          sw > present_width * 2u || sh > present_height * 2u) {
        continue;
      }
      const double aspect = double(sw) / double(sh);
      if (std::fabs(aspect - target_aspect) > target_aspect * 0.15) {
        continue;
      }
      const bool exact = (sw == present_width && sh == present_height);
      if (!best_depth || (exact && !best_exact)) {
        best_depth = snap;
        best_dir = it->direction;
        best_exact = exact;
        if (best_exact) break;
      }
    }
    if (best_depth && best_dir != 0) {
      out->scene_depth_rt = best_depth;
      out->scene_depth_reversed = (best_dir == 1u);
    }
  }
}

void MetalCommandProcessor::RunSwapPresentRefresher(
    void* queue_ptr, uint32_t count, uint32_t frontbuffer_ptr,
    const SwapPresentSelection& sel) {
  ui::Presenter* presenter = graphics_system_->presenter();
  id<MTLCommandQueue> queue = (__bridge id<MTLCommandQueue>)queue_ptr;
  id<MTLTexture> source_rt = sel.source_rt;
  const uint32_t present_width = sel.present_width;
  const uint32_t present_height = sel.present_height;
  const char* const present_source_path = sel.present_source_path;
  const uint32_t present_guest_swizzle = sel.present_guest_swizzle;
  constexpr uint32_t kIdentityGuestSwizzle = 0x688u;  // X,Y,Z,W
  double t = double(count % 120) / 120.0;
  double pattern_r = t, pattern_g = 1.0 - t, pattern_b = 0.5;

  auto refresher =
      [&](ui::Presenter::GuestOutputRefreshContext& context) -> bool {
    auto& metal_context =
        static_cast<xe::ui::metal::MetalGuestOutputRefreshContext&>(context);
    id<MTLTexture> mailbox =
        (__bridge id<MTLTexture>)metal_context.target_texture();
    if (!mailbox) {
      return false;
    }
    id<MTLCommandBuffer> command_buffer = [queue commandBuffer];
    const bool source_has_hw_swizzle =
        source_rt &&
        (source_rt.swizzle.red != MTLTextureSwizzleRed ||
         source_rt.swizzle.green != MTLTextureSwizzleGreen ||
         source_rt.swizzle.blue != MTLTextureSwizzleBlue ||
         source_rt.swizzle.alpha != MTLTextureSwizzleAlpha);
    const bool swizzle_source =
        source_rt &&
        (present_guest_swizzle != kIdentityGuestSwizzle ||
         source_has_hw_swizzle) &&
        (present_source_path == std::string_view("fb-snapshot") ||
         present_source_path ==
             std::string_view("fb-snapshot-ram-fallback-failed"));
    // Fused single-pass presentation (swizzle + 256-entry guest gamma ramp)
    // directly from source_rt into mailbox. Eliminates the intermediate swizzle
    // render pass, the full-frame pre-ramp blit, and up to two 4K private
    // scratch textures (63.3 MiB at 3x). Exact rollback: XE_METAL_FUSED_PRESENT=0.
    bool fused_present_done = false;
    const bool source_is_2d_or_array =
        source_rt && (source_rt.textureType == MTLTextureType2D ||
                      source_rt.textureType == MTLTextureType2DArray);
    if (metal::GetMetalEnvFlags().fused_present && source_is_2d_or_array &&
        source_rt != mailbox && source_rt.pixelFormat == mailbox.pixelFormat &&
        (source_rt.usage & MTLTextureUsageShaderRead) != 0 &&
        source_rt.width >= present_width &&
        source_rt.height >= present_height &&
        mailbox.width == present_width && mailbox.height == present_height &&
        cvars::metal_guest_gamma_ramp && !PwlGammaSelected()) {
      id<MTLDevice> dev = mailbox.device;
      const bool source_is_array =
          source_rt.textureType == MTLTextureType2DArray;
      static std::unordered_map<uint64_t, void*> s_fused_pipelines;
      void*& fused_slot =
          s_fused_pipelines[(uint64_t(mailbox.pixelFormat) << 1) |
                            (source_is_array ? 1u : 0u)];
      if (!fused_slot) {
        NSString* fused_src = [[kMetalPresentSwizzleShader
            stringByAppendingString:kMetalGammaRampShader]
            stringByAppendingString:@R"METAL(
  fragment float4 xe_fused_present_2d(XeGammaVOut in [[stage_in]],
                                      texture2d<float> src [[texture(0)]],
                                      const device uint* ramp [[buffer(0)]],
                                      constant uint& swz [[buffer(1)]]) {
    float4 c = src.read(uint2(in.pos.xy));
    return xe_gamma_apply(xe_swz_apply(c, swz), ramp);
  }
  fragment float4 xe_fused_present_array(XeGammaVOut in [[stage_in]],
                                         texture2d_array<float> src [[texture(0)]],
                                         const device uint* ramp [[buffer(0)]],
                                         constant uint& swz [[buffer(1)]]) {
    float4 c = src.read(uint2(in.pos.xy), 0, 0);
    return xe_gamma_apply(xe_swz_apply(c, swz), ramp);
  }
)METAL"];
        NSError* err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:fused_src
                                               options:nil
                                                 error:&err];
        if (lib) {
          MTLRenderPipelineDescriptor* d =
              [[MTLRenderPipelineDescriptor alloc] init];
          d.vertexFunction = [lib newFunctionWithName:@"xe_gamma_vs"];
          d.fragmentFunction =
              [lib newFunctionWithName:(source_is_array
                                            ? @"xe_fused_present_array"
                                            : @"xe_fused_present_2d")];
          d.colorAttachments[0].pixelFormat = mailbox.pixelFormat;
          id<MTLRenderPipelineState> ps =
              [dev newRenderPipelineStateWithDescriptor:d error:&err];
          if (ps) {
            fused_slot = (__bridge_retained void*)ps;
          }
        }
        if (!fused_slot) {
          XELOGE(
              "MetalFusedPresent: pipeline creation failed for format {}: {}",
              uint64_t(mailbox.pixelFormat),
              err ? err.localizedDescription.UTF8String : "unknown");
        }
      }
      if (!gamma_ramp_buffer_) {
        id<MTLBuffer> buf =
            [dev newBufferWithLength:kGammaRampTableBytes
                             options:MTLResourceStorageModeShared];
        if (buf) {
          buf.label = @"cp:gamma-ramp-256";
          gamma_ramp_buffer_ = (__bridge_retained void*)buf;
        }
      }
      id<MTLBuffer> ramp_buffer = (__bridge id<MTLBuffer>)gamma_ramp_buffer_;
      const bool ramp_ring = SwapLifetimeEnabled();
      if (ramp_ring) {
        void*& slot = gamma_ramp_ring_[swap_count_ % kGammaRampRing];
        if (!slot) {
          id<MTLBuffer> buf =
              [dev newBufferWithLength:kGammaRampTableBytes
                               options:MTLResourceStorageModeShared];
          if (buf) {
            buf.label = @"cp:gamma-ramp-256-ring";
            slot = (__bridge_retained void*)buf;
          }
        }
        if (slot) {
          ramp_buffer = (__bridge id<MTLBuffer>)slot;
        }
      }
      if (fused_slot && ramp_buffer) {
        if (ramp_ring) {
          std::memcpy(ramp_buffer.contents, gamma_ramp_256_entry_table(),
                      kGammaRampTableBytes);
          gamma_ramp_dirty_ = false;
          ++gamma_ramp_uploads_;
        } else {
          assert_false(gamma_ramp_upload_in_flight_);
          if (gamma_ramp_dirty_) {
            std::memcpy(ramp_buffer.contents, gamma_ramp_256_entry_table(),
                        kGammaRampTableBytes);
            gamma_ramp_dirty_ = false;
            ++gamma_ramp_uploads_;
          }
        }
        MTLRenderPassDescriptor* pass =
            [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = mailbox;
        pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [command_buffer
            renderCommandEncoderWithDescriptor:metal::
                                                   MetalApplyXenosSamplePositions(
                                                       pass)];
        [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                        fused_slot];
        [enc setFragmentTexture:source_rt atIndex:0];
        [enc setFragmentBuffer:ramp_buffer offset:0 atIndex:0];
        uint32_t swz =
            swizzle_source ? present_guest_swizzle : kIdentityGuestSwizzle;
        [enc setFragmentBytes:&swz length:sizeof(swz) atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle
                vertexStart:0
                vertexCount:3];
        [enc endEncoding];
        gamma_ramp_upload_in_flight_ = !ramp_ring;
        ++gamma_ramp_applications_;
        fused_present_done = true;
        if (swizzle_source) {
          static uint32_t s_fused_swz_logged = 0;
          if (s_fused_swz_logged < 4) {
            ++s_fused_swz_logged;
            XELOGI(
                "MetalPresentSwizzle: fb {:08X} presented through fused "
                "swizzle+gamma {:03X} ({}x{}, format {})",
                frontbuffer_ptr, present_guest_swizzle, present_width,
                present_height, uint64_t(mailbox.pixelFormat));
          }
        }
      }
    }
    if (!fused_present_done && swizzle_source) {
      // Render the snapshot through the guest swap swizzle into a private
      // copy of the same format; every path below (format conversion, gamma
      // ramp, plain blit) then consumes the copy unchanged.
      static std::unordered_map<uint64_t, void*> s_swz_pipelines;  // by format
      static void* s_swz_texture = nullptr;  // id<MTLTexture>
      id<MTLDevice> dev = mailbox.device;
      const bool source_is_array =
          source_rt.textureType == MTLTextureType2DArray;
      void*& pipeline_slot =
          s_swz_pipelines[(uint64_t(source_rt.pixelFormat) << 1) |
                          (source_is_array ? 1u : 0u)];
      if (!pipeline_slot) {
        NSError* err = nil;
        id<MTLLibrary> lib =
            [dev newLibraryWithSource:kMetalPresentSwizzleShader
                              options:nil
                                error:&err];
        if (lib) {
          MTLRenderPipelineDescriptor* d =
              [[MTLRenderPipelineDescriptor alloc] init];
          d.vertexFunction = [lib newFunctionWithName:@"xe_swz_vs"];
          d.fragmentFunction =
              [lib newFunctionWithName:(source_is_array ? @"xe_swz_fs_array"
                                                        : @"xe_swz_fs_2d")];
          d.colorAttachments[0].pixelFormat = source_rt.pixelFormat;
          id<MTLRenderPipelineState> ps =
              [dev newRenderPipelineStateWithDescriptor:d error:&err];
          if (ps) {
            pipeline_slot = (__bridge_retained void*)ps;
          }
        }
        if (!pipeline_slot) {
          XELOGE("MetalPresentSwizzle: pipeline creation failed for format {}: {}",
                 uint64_t(source_rt.pixelFormat),
                 err ? err.localizedDescription.UTF8String : "unknown");
        }
      }
      id<MTLTexture> swz_tex = (__bridge id<MTLTexture>)s_swz_texture;
      if (swz_tex && (swz_tex.pixelFormat != source_rt.pixelFormat ||
                      swz_tex.textureType != source_rt.textureType ||
                      swz_tex.width != source_rt.width ||
                      swz_tex.height != source_rt.height)) {
        id<MTLTexture> old_tex = (__bridge_transfer id<MTLTexture>)s_swz_texture;
        (void)old_tex;
        s_swz_texture = nullptr;
        swz_tex = nil;
      }
      if (!swz_tex && pipeline_slot) {
        MTLTextureDescriptor* td = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:source_rt.pixelFormat
                                         width:source_rt.width
                                        height:source_rt.height
                                     mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        if (source_is_array) {
          // Keep the array shape so the downstream present shaders (which
          // read snapshots as texture2d_array) see the same type.
          td.textureType = MTLTextureType2DArray;
          td.arrayLength = 1;
        }
        swz_tex = [dev newTextureWithDescriptor:td];
        if (swz_tex) {
          swz_tex.label = @"cp:present-swizzle";
          s_swz_texture = (__bridge_retained void*)swz_tex;
        }
      }
      if (swz_tex && pipeline_slot) {
        MTLRenderPassDescriptor* pass =
            [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = swz_tex;
        pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc =
            [command_buffer renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
        [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                        pipeline_slot];
        [enc setFragmentTexture:source_rt atIndex:0];
        uint32_t swz = present_guest_swizzle;
        [enc setFragmentBytes:&swz length:sizeof(swz) atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle
                vertexStart:0
                vertexCount:3];
        [enc endEncoding];
        source_rt = swz_tex;
        static uint32_t s_swz_logged = 0;
        if (s_swz_logged < 4) {
          ++s_swz_logged;
          XELOGI(
              "MetalPresentSwizzle: fb {:08X} presented through guest swizzle "
              "{:03X} ({}x{}, format {})",
              frontbuffer_ptr, present_guest_swizzle, uint32_t(swz_tex.width),
              uint32_t(swz_tex.height), uint64_t(swz_tex.pixelFormat));
        }
      }
    }
    if (fused_present_done) {
      // Swizzle (if any) and 256-entry guest gamma ramp already written to
      // mailbox in one pass above.
    } else if (source_rt && source_rt.pixelFormat != mailbox.pixelFormat) {
      // Debug visualization (XE_METAL_PRESENT_BASE of a non-BGRA8 snapshot,
      // e.g. an R32Float depth snapshot): a blit between different formats is
      // invalid, render grayscale (.r) into the mailbox instead.
      static void* s_gray_pipeline = nullptr;   // id<MTLRenderPipelineState>.
      static void* s_convert_pipeline = nullptr;
      if (!s_gray_pipeline) {
        id<MTLDevice> dev = mailbox.device;
        NSString* src = kMetalPresentConvertShader;
        NSError* err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil
                                                 error:&err];
        if (lib) {
          MTLRenderPipelineDescriptor* d =
              [[MTLRenderPipelineDescriptor alloc] init];
          d.vertexFunction = [lib newFunctionWithName:@"xe_gray_vs"];
          d.fragmentFunction = [lib newFunctionWithName:@"xe_gray_fs"];
          d.colorAttachments[0].pixelFormat = mailbox.pixelFormat;
          id<MTLRenderPipelineState> ps =
              [dev newRenderPipelineStateWithDescriptor:d error:&err];
          if (ps) {
            s_gray_pipeline = (__bridge_retained void*)ps;
          }
          d.fragmentFunction = [lib newFunctionWithName:@"xe_convert_fs"];
          id<MTLRenderPipelineState> cps =
              [dev newRenderPipelineStateWithDescriptor:d error:&err];
          if (cps) {
            s_convert_pipeline = (__bridge_retained void*)cps;
          }
        }
      }
      const bool use_convert =
          cvars::metal_present_format_convert && s_convert_pipeline;
      // The guest's PWL ramp, applied in the same pass so the 10-bit index
      // comes from the full-precision source (metal_pwl_gamma.h).
      void* pwl_pipeline = nullptr;
      void* pwl_buffer = nullptr;
      if (use_convert && cvars::metal_guest_gamma_ramp && PwlGammaSelected() &&
          source_rt.textureType == MTLTextureType2DArray) {
        pwl_pipeline =
            PwlGammaPipeline((__bridge void*)mailbox.device,
                             uint64_t(mailbox.pixelFormat), /*array=*/true);
        pwl_buffer = pwl_pipeline
                         ? PwlRampBufferForSwap((__bridge void*)mailbox.device)
                         : nullptr;
      }
      if (s_gray_pipeline || use_convert) {
        MTLRenderPassDescriptor* pass =
            [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = mailbox;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(1, 0, 0, 1);
        id<MTLRenderCommandEncoder> enc =
            [command_buffer renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
        if (pwl_pipeline && pwl_buffer) {
          [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                          pwl_pipeline];
          [enc setFragmentBuffer:(__bridge id<MTLBuffer>)pwl_buffer
                          offset:0
                         atIndex:0];
          ++pwl_gamma_applications_;
        } else {
          [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)(
                                          use_convert ? s_convert_pipeline
                                                      : s_gray_pipeline)];
        }
        [enc setFragmentTexture:source_rt atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle
                vertexStart:0
                vertexCount:3];
        [enc endEncoding];
      }
    } else if (source_rt) {
      // Standard 256-entry guest gamma ramp, applied AFTER the swap source has
      // been selected (source_rt is already chosen above, by either the
      // resolved-snapshot or the RAM/CPU-decoded FMV path) and BEFORE the
      // presenter's scaling and UI composition, which happen later against the
      // mailbox. Both sources therefore reach the identical ramp stage, and no
      // UI pixel can be touched by it.
      //
      // Shape: blit the selected source into a private pre-ramp copy exactly as
      // before, then render that copy into the mailbox through the ramp. The
      // mailbox has no ShaderWrite usage, so it cannot be read-modify-written
      // in place, and rewriting the blit itself would have coupled the ramp to
      // swap-source selection.
      bool gamma_applied = false;
      if (cvars::metal_guest_gamma_ramp) {
        id<MTLDevice> gamma_device = mailbox.device;
        // Ramp buffer: 256 dwords, exactly the guest register layout.
        if (!gamma_ramp_buffer_) {
          id<MTLBuffer> buf =
              [gamma_device newBufferWithLength:kGammaRampTableBytes
                                        options:MTLResourceStorageModeShared];
          if (buf) {
            buf.label = @"cp:gamma-ramp-256";
            gamma_ramp_buffer_ = (__bridge_retained void*)buf;
          }
        }
        if (!gamma_ramp_pipeline_) {
          NSError* err = nil;
          id<MTLLibrary> lib =
              [gamma_device newLibraryWithSource:kMetalGammaRampShader
                                         options:nil
                                           error:&err];
          if (lib) {
            MTLRenderPipelineDescriptor* d =
                [[MTLRenderPipelineDescriptor alloc] init];
            d.vertexFunction = [lib newFunctionWithName:@"xe_gamma_vs"];
            d.fragmentFunction = [lib newFunctionWithName:@"xe_gamma_fs"];
            d.colorAttachments[0].pixelFormat = mailbox.pixelFormat;
            id<MTLRenderPipelineState> ps =
                [gamma_device newRenderPipelineStateWithDescriptor:d
                                                             error:&err];
            if (ps) {
              gamma_ramp_pipeline_ = (__bridge_retained void*)ps;
            } else {
              XELOGE("MetalGamma: ramp pipeline creation failed: {}",
                     err ? err.localizedDescription.UTF8String : "unknown");
            }
          }
        }
        // Pre-ramp copy, resized with the guest output.
        if (gamma_ramp_source_texture_ &&
            (gamma_ramp_source_width_ != present_width ||
             gamma_ramp_source_height_ != present_height)) {
          id<MTLTexture> old_tex =
              (__bridge_transfer id<MTLTexture>)gamma_ramp_source_texture_;
          (void)old_tex;
          gamma_ramp_source_texture_ = nullptr;
        }
        if (!gamma_ramp_source_texture_) {
          MTLTextureDescriptor* td = [MTLTextureDescriptor
              texture2DDescriptorWithPixelFormat:mailbox.pixelFormat
                                           width:present_width
                                          height:present_height
                                       mipmapped:NO];
          td.usage = MTLTextureUsageShaderRead;
          td.storageMode = MTLStorageModePrivate;
          id<MTLTexture> tex = [gamma_device newTextureWithDescriptor:td];
          if (tex) {
            tex.label = @"cp:gamma-pre-ramp-source";
            gamma_ramp_source_texture_ = (__bridge_retained void*)tex;
            gamma_ramp_source_width_ = present_width;
            gamma_ramp_source_height_ = present_height;
          }
        }
        id<MTLBuffer> ramp_buffer = (__bridge id<MTLBuffer>)gamma_ramp_buffer_;
        const bool ramp_ring = SwapLifetimeEnabled();
        if (ramp_ring) {
          void*& slot = gamma_ramp_ring_[swap_count_ % kGammaRampRing];
          if (!slot) {
            id<MTLBuffer> buf =
                [gamma_device newBufferWithLength:kGammaRampTableBytes
                                          options:MTLResourceStorageModeShared];
            if (buf) {
              buf.label = @"cp:gamma-ramp-256-ring";
              slot = (__bridge_retained void*)buf;
            }
          }
          if (slot) {
            ramp_buffer = (__bridge id<MTLBuffer>)slot;
          }
        }
        id<MTLTexture> pre_ramp =
            (__bridge id<MTLTexture>)gamma_ramp_source_texture_;
        id<MTLRenderPipelineState> ramp_pipeline =
            (__bridge id<MTLRenderPipelineState>)gamma_ramp_pipeline_;
        if (ramp_buffer && pre_ramp && ramp_pipeline &&
            source_rt.pixelFormat == mailbox.pixelFormat) {
          // BUFFER LIFETIME INVARIANT: this refresher commits and then
          // waitUntilCompleted's before returning (see the end of this lambda),
          // and nothing else writes the ramp buffer. So no command buffer that
          // reads the ramp can still be in flight when the next swap mutates
          // it, and a single immutable-per-frame buffer is sufficient -- no
          // ring, no per-frame versioning. The assertion below fails loudly if
          // a future change removes that wait.
          if (ramp_ring) {
            // A ring slot is reused only after every in-flight submission
            // that could read it has retired (ring > max in flight), so the
            // table is simply rewritten each frame (1 KiB).
            std::memcpy(ramp_buffer.contents, gamma_ramp_256_entry_table(),
                        kGammaRampTableBytes);
            gamma_ramp_dirty_ = false;
            ++gamma_ramp_uploads_;
          } else {
            assert_false(gamma_ramp_upload_in_flight_);
            if (gamma_ramp_dirty_) {
              std::memcpy(ramp_buffer.contents, gamma_ramp_256_entry_table(),
                          kGammaRampTableBytes);
              gamma_ramp_dirty_ = false;
              ++gamma_ramp_uploads_;
            }
          }
          id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
          [blit copyFromTexture:source_rt
                    sourceSlice:0
                    sourceLevel:0
                   sourceOrigin:MTLOriginMake(0, 0, 0)
                     sourceSize:MTLSizeMake(present_width, present_height, 1)
                      toTexture:pre_ramp
               destinationSlice:0
               destinationLevel:0
              destinationOrigin:MTLOriginMake(0, 0, 0)];
          [blit endEncoding];
          MTLRenderPassDescriptor* pass =
              [MTLRenderPassDescriptor renderPassDescriptor];
          pass.colorAttachments[0].texture = mailbox;
          pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
          pass.colorAttachments[0].storeAction = MTLStoreActionStore;
          id<MTLRenderCommandEncoder> enc =
              [command_buffer renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
          void* pwl_pipeline =
              PwlGammaSelected()
                  ? PwlGammaPipeline((__bridge void*)gamma_device,
                                     uint64_t(mailbox.pixelFormat),
                                     /*array=*/false)
                  : nullptr;
          void* pwl_buffer =
              pwl_pipeline ? PwlRampBufferForSwap((__bridge void*)gamma_device)
                           : nullptr;
          if (pwl_pipeline && pwl_buffer) {
            [enc setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)
                                            pwl_pipeline];
            [enc setFragmentBuffer:(__bridge id<MTLBuffer>)pwl_buffer
                            offset:0
                           atIndex:0];
            ++pwl_gamma_applications_;
          } else {
            [enc setRenderPipelineState:ramp_pipeline];
            [enc setFragmentBuffer:ramp_buffer offset:0 atIndex:0];
          }
          [enc setFragmentTexture:pre_ramp atIndex:0];
          [enc drawPrimitives:MTLPrimitiveTypeTriangle
                  vertexStart:0
                  vertexCount:3];
          [enc endEncoding];
          gamma_ramp_upload_in_flight_ = !ramp_ring;
          ++gamma_ramp_applications_;
          gamma_applied = true;
        }
      }
      if (!gamma_applied) {
        // Exact rollback path: byte-for-byte the pre-change behavior.
        id<MTLBlitCommandEncoder> blit = [command_buffer blitCommandEncoder];
        [blit copyFromTexture:source_rt
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(present_width, present_height, 1)
                    toTexture:mailbox
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
      }
    } else {
      MTLRenderPassDescriptor* pass =
          [MTLRenderPassDescriptor renderPassDescriptor];
      pass.colorAttachments[0].texture = mailbox;
      pass.colorAttachments[0].loadAction = MTLLoadActionClear;
      pass.colorAttachments[0].storeAction = MTLStoreActionStore;
      pass.colorAttachments[0].clearColor =
          MTLClearColorMake(pattern_r, pattern_g, pattern_b, 1.0);
      id<MTLRenderCommandEncoder> encoder =
          [command_buffer renderCommandEncoderWithDescriptor:metal::MetalApplyXenosSamplePositions(pass)];
      [encoder endEncoding];
    }
    // Post-process anti-aliasing (postprocess_antialiasing), on the finished
    // guest image at its internal resolution: after the gamma ramp, before
    // the presenter's scaling, sharpening and UI.
    const SwapPostEffect swap_post_effect = GetActualSwapPostEffect();
    if (source_rt && swap_post_effect != SwapPostEffect::kNone) {
      EncodeSwapFxaa((__bridge void*)command_buffer, (__bridge void*)mailbox,
                     swap_post_effect == SwapPostEffect::kFxaaExtreme);
    }
    // Optional full-frame R32Float scene depth blit into the presenter's lazy
    // depth mailbox (only encoded when a temporal consumer requests depth and a
    // full-frame 3D scene depth resolve was captured this frame).
    if (sel.scene_depth_rt && metal_context.want_scene_depth()) {
      const uint32_t dw = uint32_t(sel.scene_depth_rt.width);
      const uint32_t dh = uint32_t(sel.scene_depth_rt.height);
      id<MTLTexture> depth_mailbox =
          (__bridge id<MTLTexture>)metal_context.AcquireDepthTexture(dw, dh);
      if (depth_mailbox && depth_mailbox.width == dw &&
          depth_mailbox.height == dh &&
          depth_mailbox.pixelFormat == sel.scene_depth_rt.pixelFormat) {
        id<MTLBlitCommandEncoder> dblit = [command_buffer blitCommandEncoder];
        dblit.label = @"cp:swap-scene-depth";
        [dblit copyFromTexture:sel.scene_depth_rt
                   sourceSlice:0
                   sourceLevel:0
                  sourceOrigin:MTLOriginMake(0, 0, 0)
                    sourceSize:MTLSizeMake(dw, dh, 1)
                     toTexture:depth_mailbox
              destinationSlice:0
              destinationLevel:0
             destinationOrigin:MTLOriginMake(0, 0, 0)];
        [dblit endEncoding];
        metal_context.MarkSceneDepthWritten(sel.scene_depth_reversed);
      }
    }
    if (frame_temporal_jitter_applied_) {
      // Geometry shifted by (+jx, +jy) pixels in render-target space; Apple
      // MTLFXTemporalScaler expects the negated pixel offset (-jx, -jy) to
      // align back to the unjittered reference grid (verified in
      // metal_fx_temporal_test.mm).
      metal_context.SetTemporalJitter(-frame_temporal_jitter_x_,
                                      -frame_temporal_jitter_y_);
    }
    if (GpuBusyTimingEnabled()) {
      [command_buffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        NoteGpuBusyInterval(cb.GPUStartTime, cb.GPUEndTime);
      }];
    }
    [command_buffer commit];
    if (SwapLifetimeEnabled() && !trace_writer_.is_open() &&
        !trace_playback_context() && AsyncSubmissionEnabled()) {
      // Queue order carries the mailbox to the presenter (same command
      // queue); the ramp buffer is ringed, so nothing here needs completion.
    } else {
      [command_buffer waitUntilCompleted];
      // The wait above is what makes a single ramp buffer safe; clearing
      // here ties the invariant to the wait rather than to a comment.
      gamma_ramp_upload_in_flight_ = false;
    }
    return true;
  };
  auto aspect = graphics_system_->GetScaledAspectRatio();
  presenter->RefreshGuestOutput(present_width, present_height,
                                aspect.first ? aspect.first : 16,
                                aspect.second ? aspect.second : 9, refresher);
}

void MetalCommandProcessor::IssueSwap(uint32_t frontbuffer_ptr,
                                      uint32_t frontbuffer_width,
                                      uint32_t frontbuffer_height) {
  ServiceLazyCommitRequest();
  RunSwapStaleScanAndGpuTrace();
  // Frame boundary for the shared primitive processor's conversion cache and
  // this backend's converted index pool: every routed draw of the frame has
  // already copied its slice into the upload arena, so nothing references the
  // pool past this point.
  if (primitive_processor_) {
    primitive_processor_->EndFrame();
  }
  last_frontbuffer_base_ = frontbuffer_ptr;
  last_frontbuffer_bytes_ =
      ((frontbuffer_width ? frontbuffer_width : 1280) + 31u & ~31u) *
      (frontbuffer_height ? frontbuffer_height : 720) * 4u;
  if (frontbuffer_ptr &&
      std::none_of(recent_frontbuffers_.begin(), recent_frontbuffers_.end(),
                   [&](const auto& fb) {
                     return fb.first == frontbuffer_ptr &&
                            fb.second == last_frontbuffer_bytes_;
                   })) {
    std::rotate(recent_frontbuffers_.rbegin(), recent_frontbuffers_.rbegin() + 1,
                recent_frontbuffers_.rend());
    recent_frontbuffers_[0] = {frontbuffer_ptr, last_frontbuffer_bytes_};
  }
  // Cycle the GPU-thread autorelease pool once per frame: drain everything
  // autoreleased while encoding the frame just ended (command buffers,
  // encoders, pass descriptors, label strings — the thread has no run-loop
  // pool, so without this they accumulate for the whole session; a multi-hour
  // session leaked to system-wide memory pressure). Pop-then-push so this
  // swap's own allocations land in the fresh pool.
  if (frame_autorelease_pool_) {
    objc_autoreleasePoolPop(frame_autorelease_pool_);
  }
  frame_autorelease_pool_ = objc_autoreleasePoolPush();
  ReconcileResidencySet();
  {
    static_assert(uint32_t(metal::MsaaClearFoldRefusal::kCount) <=
                      sizeof(msaa_fold_census_) / sizeof(msaa_fold_census_[0]),
                  "MSAA fold census too small");
    if (metal::GetMetalEnvFlags().msaa_clear_fold_log && swap_count_ &&
        (swap_count_ % 60) == 0) {
      std::string line;
      for (uint32_t i = 0; i < uint32_t(metal::MsaaClearFoldRefusal::kCount);
           ++i) {
        if (msaa_fold_census_[i]) {
          line += fmt::format(
              " {}={}",
              metal::MsaaClearFoldRefusalName(metal::MsaaClearFoldRefusal(i)),
              msaa_fold_census_[i]);
        }
      }
      if (msaa_fold_colour_alias_census_) {
        line += fmt::format(" (into-colour={})",
                            msaa_fold_colour_alias_census_);
      }
      XELOGI("MetalMsaaClearFold swap#{} (60 swaps):{}", swap_count_,
             line.empty() ? std::string(" none") : line);
      std::memset(msaa_fold_census_, 0, sizeof(msaa_fold_census_));
      msaa_fold_colour_alias_census_ = 0;
    }
  }

  // TEMPORARY census probe (task 1.5). At swap, because that is where a
  // production decoder would read DC_LUTA_CONTROL under design D3.
  CensusGammaState();
  if (shared_texture_cache_) {
    // Base-class per-frame reset so a failed creation is retried rather than
    // sticking as a permanently invalid binding.
    shared_texture_cache_->BeginFrame();
  }
  // Flush the frame's draws + resolve blits before presenting. Unconditional:
  // when the frame's LAST GPU work is a resolve (or a skipped draw), the render
  // encoder is already closed (frame_open_ false) but the frame command buffer
  // still holds every draw and snapshot blit — gating the commit on frame_open_
  // silently discarded the whole frame (uniform magenta present).
  // The swap is the frame's ONE synchronous point (S8): the writeback drain
  // below reads staging buffers, and the wait doubles as frame pacing.
  if (SwapLifetimeEnabled() && !trace_writer_.is_open() &&
      !trace_playback_context() && AsyncSubmissionEnabled()) {
    // Stage 3: commit without waiting; bounded run-ahead of two frames.
    EndFrameEncoder(metal::SeamBoundaryReason::kSwapPacing);
    const uint32_t slot = swap_count_ % kFrameLifetimeRing;
    frame_lifetime_submissions_[slot] = submission_counter_;
    const uint64_t oldest =
        frame_lifetime_submissions_[(swap_count_ + 1) % kFrameLifetimeRing];
    ScopedPacingWaitSite pacing_site(kPacingSwapRing);
    if (oldest && WaitForSubmission(oldest, 4000, nullptr)) {
      PumpCompletedActions();
    }
  } else {
    EndFrameEncoderAndWait(metal::SeamBoundaryReason::kSwapPacing);
  }

  // Black-flicker forensics: a swap with no draws since the previous one
  // presents stale/black content — log which swaps do that (throttled).
  if (!frame_has_render_) {
    static uint32_t s_empty_swaps = 0;
    ++s_empty_swaps;
    if (s_empty_swaps <= 16 || (s_empty_swaps % 256) == 0) {
      XELOGW("MetalCommandProcessor: swap #{} with NO rendered draws (#{})",
             swap_count_, s_empty_swaps);
    }
  }

  // Publish every deferred producer to guest RAM before present. Route the
  // swap's full-domain publication through the same chronological authority
  // decision/selected-record executor every other consumer uses, rather than
  // the cross-kind grouped unfiltered DrainPendingWritebacks() (which converged
  // ALL memexports before ALL resolves regardless of registration order). For
  // overlapping records that inversion could publish a newer memexport and then
  // let an older resolve overwrite it; the selective drain walks the records in
  // authority-sequence order so the newest overlapping writer always lands
  // last. Its stop-on-first-failed-retirement policy retains a failed record
  // and the untouched later suffix instead of retiring a newer record over an
  // older still-pending predecessor. The request spans the whole 512 MiB guest
  // physical domain (buffer offset == guest physical address), so full
  // publication intent is preserved: every pending record intersects and is
  // selected. The frame's single synchronous EndFrameEncoderAndWait above
  // already completed every submission, so this adds no wait for a disjoint or
  // empty pending set. kHostCpuRead expresses a RAM-publication boundary, so it
  // adds no shared-buffer revalidation and no second queue.
  metal::GuestRangeSet swap_publication_domain;
  swap_publication_domain.Add(metal::GuestRange::FromBaseLength(
      0, static_cast<uint32_t>(metal::GuestRange::kGuestPhysicalSize)));
  lazy_full_domain_request_ = true;
  const bool swap_publication_ok = ResolveRamConsumerDependencies(
      metal::ConsumerKind::kHostCpuRead, swap_publication_domain);
  lazy_full_domain_request_ = false;
  XE_UNLIKELY_IF(!swap_publication_ok) {
    // Fail closed: full-domain publication did not converge every selected
    // producer (the shared executor's stop-on-first-failed-retirement policy
    // halted, or a wait failed). Presenting now would expose stale RAM for the
    // failed record and its untouched suffix while both stay pending. Suppress
    // this frame's present and leave the pending set intact so the next swap
    // republishes the whole overlap together -- the same retry the shared
    // fail-closed contract gives every other RAM consumer. Reset per-frame
    // render state exactly like the no-presenter/no-queue early exits below so
    // the empty-swap forensics and next frame stay consistent.
    XELOGE(
        "MetalCommandProcessor: swap #{} suppressed present -- full-domain RAM "
        "publication did not fully converge; retrying next frame",
        swap_count_);
    frame_has_render_ = false;
    // A latched cache clear must NOT run on a frame whose guest data failed to
    // land: releasing now would discard the records the retry depends on. The
    // request stays latched for the next swap.
    ExecuteDeferredCacheClear(/*publication_failed=*/true);
    // Failed publication also invalidates d2c lineage: lends recorded this
    // frame may describe content that never landed.
    if (render_target_cache_) {
      render_target_cache_->InvalidateD2cLineage();
    }
    FinalizeSwapFrame();
    return;
  }
  TrimLazyMemexportBacklog();

  ui::Presenter* presenter = graphics_system_->presenter();
  if (!presenter) {
    frame_has_render_ = false;
    // Publication converged and the device is quiesced, so a latched clear is
    // eligible even though this frame never presents (headless boundaries).
    ExecuteDeferredCacheClear(/*publication_failed=*/false);
    FinalizeSwapFrame();
    return;
  }
  auto* provider =
      static_cast<xe::ui::metal::MetalProvider*>(graphics_system_->provider());
  if (!provider || !provider->command_queue()) {
    frame_has_render_ = false;
    ExecuteDeferredCacheClear(/*publication_failed=*/false);
    FinalizeSwapFrame();
    return;
  }
  id<MTLCommandQueue> queue =
      (__bridge id<MTLCommandQueue>)provider->command_queue();

  uint32_t count = swap_count_++;
  LogSwapTelemetryAndCensuses(count);
  SwapPresentSelection sel;
  SelectSwapPresentSource((__bridge void*)queue, frontbuffer_ptr,
                          frontbuffer_width, frontbuffer_height, &sel);
  id<MTLTexture> source_rt = sel.source_rt;
  const uint32_t present_width = sel.present_width;
  const uint32_t present_height = sel.present_height;
  const char* const present_source_path = sel.present_source_path;
  if (count == 0 || (count % 60) == 0) {
    XELOGI(
        "MetalCommandProcessor: IssueSwap #{} (RT {}x{}, guest fb {}x{}, ptr "
        "{:08X}, {}; draws {} skipped {}; geo-draws {} geo-pipeline-fails {})",
        count, present_width, present_height, frontbuffer_width,
        frontbuffer_height, frontbuffer_ptr,
        source_rt ? present_source_path : "test-pattern", draw_count_,
        draw_skip_count_, geo_draw_count_, geo_pipeline_fail_count_);
    {
      // "conv" counts routed draws that bound a host-converted index stream
      // (DMA fans/loops/quads, custom/32-bit reset, 16-bit widening); it is
      // an additional column, the draw is also counted in its path column.
      static const char* const kPath[] = {"native", "quad", "dmaquad", "loop",
                                          "geo",    "tess", "skip",    "conv"};
      std::string prims;
      for (uint32_t p = 0; p < 32; ++p) {
        for (uint32_t k = 0; k < 8; ++k) {
          if (prim_census_[p][k]) {
            prims += fmt::format(" p{}:{}={}", p, kPath[k], prim_census_[p][k]);
          }
        }
      }
      XELOGI("MetalPrimCensus swap#{}:{}", count, prims);
    }
    // Session-scope reason breakdown, actionable sites only: harmless pruning
    // (kInfo) never earns a periodic line — that separation is what lets a
    // trace trigger arm on "actionable skips this frame" without firing on
    // no-effect draws.
    std::string skip_report =
        draw_skip_accounting_.FormatReport(/*frame_scope=*/false,
                                           /*actionable_only=*/true);
    if (!skip_report.empty()) {
      XELOGW("MetalDrawSkip session report: {}", skip_report);
    }
  }
  static const bool s_skip_report_every_swap =
      std::getenv("XE_METAL_SKIP_REPORT") != nullptr;
  if (s_skip_report_every_swap && draw_skip_accounting_.frame_total_count()) {
    XELOGI("MetalDrawSkip frame report ({} total, {} actionable): {}",
           draw_skip_accounting_.frame_total_count(),
           draw_skip_accounting_.frame_actionable_count(),
           draw_skip_accounting_.FormatReport(/*frame_scope=*/true,
                                              /*actionable_only=*/false));
  }
  FinalizeSwapFrame();

  // MetalFlicker probe (testing framework): async center-strip readback of
  // the presented texture; each swap reads the PREVIOUS swap's strip (a full
  // frame of latency guarantees completion without a wait) and logs sudden
  // luminance collapses/recoveries — timestamps the black frames so they can
  // be correlated with hazard flushes / resolves / writebacks in the log.
  if (source_rt && source_rt.pixelFormat == MTLPixelFormatRGBA8Unorm) {
    static id<MTLBuffer> s_luma_rb = nil;
    static uint32_t s_luma_w = 0;
    static bool s_luma_pending = false;
    static float s_last_luma = -1.0f;
    static uint32_t s_flicker_logs = 0;
    // Identity of the frame whose strip is currently pending readback (set when
    // its strip was blitted a swap ago) — so a collapse names the BLIP's source.
    static const void* s_measured_src = nullptr;
    static const char* s_measured_path = "none";
    static uint32_t s_measured_fb = 0;
    static uint32_t s_measured_swap = 0;
    if (s_luma_pending && s_luma_rb) {
      const uint8_t* px = static_cast<const uint8_t*>(s_luma_rb.contents);
      uint64_t sum = 0;
      uint32_t n = s_luma_w * 4;
      for (uint32_t i = 0; i < n; ++i) {
        sum += px[i * 4] + px[i * 4 + 1] + px[i * 4 + 2];
      }
      float luma = float(sum) / (3.0f * n);
      // Exposure-loop telemetry: one line per swap with all three loop stages
      // — luminance we wrote back, exposure constant the game fed back into
      // the tonemap, luma that came out. NOTE: luma lags one swap (async strip
      // readback); align by shifting the luma column when analyzing.
      if (metal::GetMetalEnvFlags().expo_trace) {
        XELOGI(
            "MetalExpo swap#{}: wb={:.6f} ({}w) expc=({:.5f},{:.5f},{:.5f},"
            "{:.5f}){} luma={:.1f}",
            count, expo_last_wb_value_, expo_last_wb_words_,
            expo_tonemap_c0_[0], expo_tonemap_c0_[1], expo_tonemap_c0_[2],
            expo_tonemap_c0_[3], expo_tonemap_seen_ ? "" : "[stale]", luma);
        expo_last_wb_words_ = 0;
        expo_tonemap_seen_ = false;
      }
      if (s_last_luma >= 0.0f && s_flicker_logs < 64 &&
          ((s_last_luma > 8.0f && luma < 0.35f * s_last_luma) ||
           (luma > 8.0f && s_last_luma < 0.35f * luma))) {
        ++s_flicker_logs;
        // Report the present source of the collapsed frame: a transient blip
        // shows up as a source pointer/path that differs from the good frames
        // (missing fb snapshot -> fallback, or a freshly-cleared snapshot).
        XELOGW(
            "MetalFlicker swap#{}: luma {:.1f} -> {:.1f} | blip source "
            "path={} tex={} fb={:08X} (measured swap#{})",
            count, s_last_luma, luma, s_measured_path, s_measured_src,
            s_measured_fb, s_measured_swap);
      }
      s_last_luma = luma;
    }
    uint32_t w = uint32_t(source_rt.width);
    uint32_t h = uint32_t(source_rt.height);
    if (w >= 64 && h >= 8) {
      if (!s_luma_rb || s_luma_w != w) {
        s_luma_rb = [source_rt.device
            newBufferWithLength:size_t(w) * 4 * 4
                        options:MTLResourceStorageModeShared];
        s_luma_w = w;
      }
      if (s_luma_rb) {
        // This swap's source becomes the identity measured next iteration.
        s_measured_src = (__bridge const void*)source_rt;
        s_measured_path = present_source_path;
        s_measured_fb = frontbuffer_ptr;
        s_measured_swap = count;
        id<MTLCommandBuffer> lcb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> lbl = [lcb blitCommandEncoder];
        [lbl copyFromTexture:source_rt
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, h / 2 - 2, 0)
                   sourceSize:MTLSizeMake(w, 4, 1)
                     toBuffer:s_luma_rb
            destinationOffset:0
       destinationBytesPerRow:w * 4
     destinationBytesPerImage:size_t(w) * 4 * 4];
        [lbl endEncoding];
        [lcb commit];
        s_luma_pending = true;
      }
    }
  }

  RunSwapPresentRefresher((__bridge void*)queue, count, frontbuffer_ptr, sel);
  frame_has_render_ = false;

  // Replay-determinism oracle (fix-metal-trace-replay-state-reset task 1.2):
  // XE_METAL_SNAPHASH=1 logs every registered resolve snapshot's content hash
  // at this quiesced boundary (encoder ended, submissions waited, publication
  // complete, presenter committed+waited), one comparable sweep per swap /
  // replay loop. Default off: one static branch per swap.
  // XE_METAL_CLEAR_CACHES_EVERY=N (diagnostic): request the deferred cache
  // clear every N swaps live, to test whether a defect is carried by warm
  // host state (render-target cache, snapshots, texture caches) that a cold
  // single-frame replay recomputes.
  static const uint32_t s_clear_caches_every = [] {
    const char* v = std::getenv("XE_METAL_CLEAR_CACHES_EVERY");
    return v ? uint32_t(strtoul(v, nullptr, 10)) : 0u;
  }();
  if (s_clear_caches_every && swap_count_ &&
      (swap_count_ % s_clear_caches_every) == 0) {
    XELOGW("MetalCommandProcessor: periodic cache clear requested at swap#{}",
           swap_count_);
    ClearCaches();
  }
  static const bool s_snaphash_enabled = [] {
    const char* value = std::getenv("XE_METAL_SNAPHASH");
    return value && value[0] && value[0] != '0';
  }();
  if (s_snaphash_enabled && render_target_cache_) {
    render_target_cache_->LogResolveSnapshotHashes((__bridge void*)queue,
                                                   count);
  }

  // The frame boundary, and the Metal analogue of D3D12 executing its deferred
  // clear inside EndSubmission when the frame closes. Everything the ordering
  // contract requires has already happened for this frame: the encoder ended,
  // every submission completed and its completion actions ran
  // (EndFrameEncoderAndWait above), all pending memexports and render-target
  // writebacks were published to guest RAM, and the presenter's own command
  // buffer committed and was waited on inside the refresher. A frame that
  // never requests a clear reaches only the leading branch of this call.
  ExecuteDeferredCacheClear(/*publication_failed=*/false);
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe
