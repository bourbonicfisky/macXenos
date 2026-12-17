/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal_upload_arena.h"

#import <Metal/Metal.h>

#include <cstdlib>

#include "xenia/base/logging.h"
#include "xenia/base/math.h"

namespace xe {
namespace gpu {
namespace metal {

MetalUploadArena::MetalUploadArena(void* device, uint32_t size)
    : device_(device), size_(size) {}

MetalUploadArena::~MetalUploadArena() {
  if (buffer_) {
    id<MTLBuffer> released = (__bridge_transfer id<MTLBuffer>)buffer_;
    (void)released;
    buffer_ = nullptr;
  }
}

bool MetalUploadArena::Initialize() {
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_;
  // On discrete GPUs (AMD Mac Pro / eGPU), use MTLResourceStorageModeManaged
  // so CPU writes hit L1/L2 cached host memory and the GPU fetches per-draw
  // constants and argument buffers from GDDR6 VRAM / Infinity Cache instead of
  // crossing PCIe 3.0 on every shader wave. Apple Silicon (hasUnifiedMemory)
  // stays on StorageModeShared | WriteCombined unchanged.
  // XE_METAL_DISCRETE_VRAM_BUFFERS=0 rolls back to StorageModeShared.
  static const bool s_discrete_vram_buffers = [] {
    const char* v = std::getenv("XE_METAL_DISCRETE_VRAM_BUFFERS");
    return !(v && v[0] == '0' && !v[1]);
  }();
  managed_ = device && !device.hasUnifiedMemory && s_discrete_vram_buffers;
  const MTLResourceOptions options =
      managed_ ? MTLResourceStorageModeManaged
               : (MTLResourceStorageModeShared |
                  MTLResourceCPUCacheModeWriteCombined);
  id<MTLBuffer> buffer = [device newBufferWithLength:size_ options:options];
  if (!buffer) {
    XELOGE("MetalUploadArena: failed to allocate {} byte arena", size_);
    return false;
  }
  buffer_ = (__bridge_retained void*)buffer;
  contents_ = static_cast<uint8_t*>([buffer contents]);
  gpu_base_ = [buffer gpuAddress];
  dirty_start_ = 0;
  wrapped_since_mark_ = false;
  return true;
}

void MetalUploadArena::FlushManagedRanges() {
  if (!managed_ || !buffer_) {
    return;
  }
  id<MTLBuffer> buffer = (__bridge id<MTLBuffer>)buffer_;
  if (wrapped_since_mark_) {
    if (dirty_start_ < size_) {
      [buffer didModifyRange:NSMakeRange(dirty_start_, size_ - dirty_start_)];
    }
    if (head_ > 0) {
      [buffer didModifyRange:NSMakeRange(0, head_)];
    }
  } else if (head_ > dirty_start_) {
    [buffer didModifyRange:NSMakeRange(dirty_start_, head_ - dirty_start_)];
  }
  dirty_start_ = head_;
  wrapped_since_mark_ = false;
}

void MetalUploadArena::Reset() {
  head_ = 0;
  dirty_start_ = 0;
  wrapped_since_mark_ = false;
  total_allocated_ = 0;
  total_reclaimed_ = 0;
  marks_.clear();
}

void MetalUploadArena::MarkSubmission(uint64_t submission) {
  FlushManagedRanges();
  // Nothing allocated since the previous mark: no region to stamp.
  if (!marks_.empty() && marks_.back().second == total_allocated_) {
    // Still record so Reclaim(submission) advances (zero-size region).
    marks_.emplace_back(submission, total_allocated_);
    return;
  }
  marks_.emplace_back(submission, total_allocated_);
}

void MetalUploadArena::Reclaim(uint64_t completed) {
  while (!marks_.empty() && marks_.front().first <= completed) {
    total_reclaimed_ = marks_.front().second;
    marks_.pop_front();
  }
}

bool MetalUploadArena::Allocate(uint32_t size, uint32_t alignment,
                                MetalUploadAllocation* out) {
  if (!contents_ || !size || size > size_) {
    return false;
  }
  uint32_t aligned = alignment ? xe::align(head_, alignment) : head_;
  uint64_t waste = aligned - head_;
  bool wrapped = false;
  if (uint64_t(aligned) + size > size_) {
    // Wrap: the rest of the buffer is waste; restart at 0 (already aligned
    // for any power-of-two alignment).
    waste = size_ - head_;
    aligned = 0;
    wrapped = true;
  }
  uint64_t live = total_allocated_ - total_reclaimed_;
  if (live + waste + size > size_) {
    // Ring full: the space is owned by in-flight submissions. The caller may
    // wait for a completion, Reclaim, and retry. (Log throttled: this is an
    // expected transient under async submission, not a leak.)
    static uint32_t s_full_logs = 0;
    if (s_full_logs++ < 8) {
      XELOGW("MetalUploadArena: ring full (live {} + {} > {})",
             live, waste + size, size_);
    }
    return false;
  }
  if (wrapped) {
    wrapped_since_mark_ = true;
  }
  out->buffer = buffer_;
  out->offset = aligned;
  out->gpu_address = gpu_base_ + aligned;
  out->cpu_ptr = contents_ + aligned;
  head_ = aligned + size;
  total_allocated_ += waste + size;
  return true;
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe
