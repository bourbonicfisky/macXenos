/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/ui/metal/metal4_queue.h"

#include <algorithm>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <set>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>

#include "xenia/base/logging.h"
#include "xenia/ui/metal/metal4_hazards.h"

// The classes below implement the part of the Metal 3 protocols in use.
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wincomplete-implementation"
#pragma clang diagnostic ignored "-Wobjc-protocol-property-synthesis"

@class XeMetal4Queue;
@class XeMetal4CommandBuffer;

namespace xe {
namespace ui {
namespace metal {
namespace {

constexpr NSUInteger kBufferSlots = kMetal4BufferSlots;
constexpr NSUInteger kTextureSlots = 128;
constexpr NSUInteger kSamplerSlots = 16;
constexpr NSUInteger kChunkSize = 1 << 18;
// Command buffers a resource stays resident for after its last use: some ten
// frames, so that what every frame uses is added once.
constexpr uint64_t kResidentCommandBuffers = 256;
API_AVAILABLE(macos(26.0))
constexpr MTLStages kGeometryStages =
    MTLStageVertex | MTLStageObject | MTLStageMesh;
API_AVAILABLE(macos(26.0))
constexpr MTLStages kPixelStages = MTLStageFragment | MTLStageTile;
API_AVAILABLE(macos(26.0))
constexpr MTLStages kComputeStages = MTLStageDispatch | MTLStageBlit;

constexpr uint32_t kUseGeometry = 1u << kMetal4Geometry;
constexpr uint32_t kUsePixels = 1u << kMetal4Pixels;
constexpr uint32_t kUseCompute = 1u << kMetal4Compute;

// XE_METAL4_HAZARDS=0: every encoder waits for all earlier work, to compare.
bool TrackHazards() {
  static const bool enabled = [] {
    const char* v = std::getenv("XE_METAL4_HAZARDS");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return enabled;
}

// XE_METAL4_FENCES=0: only barriers, to compare.
bool UseFences() {
  static const bool enabled = [] {
    const char* v = std::getenv("XE_METAL4_FENCES");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return enabled;
}

// XE_METAL4_JOIN=0: an encoder for each that the renderer asks for, to compare.
bool JoinCompute() {
  static const bool enabled = [] {
    const char* v = std::getenv("XE_METAL4_JOIN");
    return !(v && v[0] == '0' && !v[1]);
  }();
  return enabled;
}

API_AVAILABLE(macos(26.0))
void EncodeWaits(id<MTL4CommandEncoder> encoder, uint32_t waits) {
  if (waits & kMetal4InnerWait) {
    [encoder barrierAfterEncoderStages:kComputeStages
                   beforeEncoderStages:kComputeStages
                     visibilityOptions:MTL4VisibilityOptionDevice];
  }
  const MTLStages stages[kMetal4Stages] = {kGeometryStages, kPixelStages,
                                           kComputeStages};
  for (uint32_t before = 0; before < kMetal4Stages; ++before) {
    const uint32_t bits = Metal4WaitsOf(waits, before);
    if (!bits) {
      continue;
    }
    MTLStages after = 0;
    if (bits & kUseGeometry) {
      after |= kGeometryStages;
    }
    if (bits & kUsePixels) {
      after |= kPixelStages;
    }
    if (bits & kUseCompute) {
      after |= MTLStageAll & ~(kGeometryStages | kPixelStages);
    }
    [encoder barrierAfterQueueStages:after
                        beforeStages:stages[before]
                   visibilityOptions:MTL4VisibilityOptionDevice];
  }
}
API_AVAILABLE(macos(26.0))
void EncodeWaitForAll(id<MTL4CommandEncoder> encoder, MTLStages before) {
  [encoder barrierAfterQueueStages:MTLStageAll
                      beforeStages:before
                 visibilityOptions:MTL4VisibilityOptionDevice];
}

enum Table : uint32_t { kVertex, kFragment, kObject, kMesh, kCompute, kTables };

// The memory of one command buffer, reused once the GPU is done with it.
struct API_AVAILABLE(macos(26.0)) Recorder {
  id<MTL4CommandAllocator> allocator = nil;
  id<MTL4ArgumentTable> tables[kTables] = {};
  std::vector<id<MTLBuffer>> chunks;
  size_t chunk = 0;
  NSUInteger chunk_used = 0;
  // What is already noted for this command buffer. Null without memory.
  std::unordered_map<const void*, Metal4Hazards::Resource*> seen;
  Metal4Hazards hazards;

  void Reset() {
    [allocator reset];
    chunk = 0;
    chunk_used = 0;
    seen.clear();
  }
};

// Keeps what command buffers use alive and resident.
class API_AVAILABLE(macos(26.0)) Residency {
 public:
  bool Initialize(id<MTLDevice> device, id<MTL4CommandQueue> queue) {
    MTLResidencySetDescriptor* desc = [MTLResidencySetDescriptor new];
    desc.label = @"xenia Metal 4 resources";
    desc.initialCapacity = 4096;
    NSError* error = nil;
    set_ = [device newResidencySetWithDescriptor:desc error:&error];
    if (!set_) {
      XELOGE("Metal 4: no residency set: {}",
             error ? error.localizedDescription.UTF8String : "nil");
      return false;
    }
    [queue addResidencySet:set_];
    return true;
  }

  uint64_t Begin() {
    std::lock_guard<std::mutex> lock(mutex_);
    live_.insert(++serial_);
    return serial_;
  }

  void End(uint64_t serial) {
    std::lock_guard<std::mutex> lock(mutex_);
    live_.erase(serial);
  }

  // `allocation` is an id<MTLResource> or id<MTLHeap>. Returns the resource
  // that owns its contents, null for what has no memory, and
  // Metal4Hazards::Resource::start for it.
  const void* Use(id allocation, uint64_t serial, uint64_t* start_out) {
    std::lock_guard<std::mutex> lock(mutex_);
    const void* key = (__bridge const void*)allocation;
    auto it = entries_.find(key);
    if (it != entries_.end()) {
      it->second.last_used = std::max(it->second.last_used, serial);
      *start_out = it->second.start;
      return it->second.contents;
    }
    *start_out = 0;
    if (!HasMemory(allocation)) {
      entries_.emplace(key, Entry{allocation, nil, nullptr, serial});
      return nullptr;
    }
    id contents = Contents(allocation);
    id root = Root(contents);
    if ([contents conformsToProtocol:@protocol(MTLBuffer)] &&
        ((id<MTLBuffer>)contents).length >= kMetal4RangedBufferBytes) {
      *start_out = ((id<MTLBuffer>)contents).gpuAddress;
    }
    entries_.emplace(key,
                     Entry{allocation, root, (__bridge const void*)contents,
                           serial, *start_out});
    if (!roots_[(__bridge const void*)root]++) {
      [set_ addAllocation:(id<MTLAllocation>)root];
      changed_ = true;
    }
    return (__bridge const void*)contents;
  }

  // Before every submission.
  void Commit() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (++commits_ % 64 == 0) {
      const uint64_t oldest = live_.empty() ? serial_ + 1 : *live_.begin();
      for (auto it = entries_.begin(); it != entries_.end();) {
        const Entry& entry = it->second;
        if (entry.last_used < oldest &&
            entry.last_used + kResidentCommandBuffers < serial_) {
          auto root = roots_.find((__bridge const void*)entry.root);
          if (root != roots_.end() && !--root->second) {
            [set_ removeAllocation:(id<MTLAllocation>)entry.root];
            roots_.erase(root);
            changed_ = true;
          }
          it = entries_.erase(it);
        } else {
          ++it;
        }
      }
    }
    if (changed_) {
      [set_ commit];
      changed_ = false;
    }
  }

  // Pipelines, samplers and depth states only have to live on.
  static bool HasMemory(id object) {
    return [object conformsToProtocol:@protocol(MTLResource)] ||
           [object conformsToProtocol:@protocol(MTLHeap)];
  }

  // A view's texture, a buffer texture's buffer.
  static id Contents(id allocation) {
    if (![allocation conformsToProtocol:@protocol(MTLResource)]) {
      return allocation;
    }
    id<MTLResource> resource = allocation;
    if ([resource conformsToProtocol:@protocol(MTLTexture)]) {
      id<MTLTexture> texture = (id<MTLTexture>)resource;
      while (texture.parentTexture) {
        texture = texture.parentTexture;
      }
      resource = texture.buffer ? (id<MTLResource>)texture.buffer
                                : (id<MTLResource>)texture;
    }
    return resource;
  }
  // What owns the memory: the heap of the above, if any.
  static id Root(id contents) {
    if (![contents conformsToProtocol:@protocol(MTLResource)]) {
      return contents;
    }
    id<MTLHeap> heap = ((id<MTLResource>)contents).heap;
    return heap ? (id)heap : contents;
  }

 private:
  struct Entry {
    id allocation;
    id root;
    const void* contents;
    uint64_t last_used;
    // Metal4Hazards::Resource::start.
    uint64_t start = 0;
  };
  std::mutex mutex_;
  id<MTLResidencySet> set_ = nil;
  bool changed_ = false;
  uint64_t serial_ = 0;
  uint64_t commits_ = 0;
  std::set<uint64_t> live_;
  std::unordered_map<const void*, Entry> entries_;
  std::unordered_map<const void*, uint32_t> roots_;
};

// What a compute pipeline does with a binding (NewComputePipeline).
struct ComputeBinding {
  uint16_t index;
  bool texture;
  bool writes;
};

}  // namespace
}  // namespace metal
}  // namespace ui
}  // namespace xe

using namespace xe::ui::metal;

API_AVAILABLE(macos(26.0))
@interface XeMetal4Queue : NSObject <MTLCommandQueue> {
 @public
  id<MTLDevice> device_;
  id<MTL4CommandQueue> queue_;
  // Where EncodeWithMetal3's command buffers go.
  id<MTLCommandQueue> queue3_;
  dispatch_queue_t feedback_queue_;
  // For MetalFX, made at first use.
  std::once_flag fx_compiler_once_;
  id<MTL4Compiler> fx_compiler_;
  Residency residency_;
  std::mutex submit_mutex_;
  // Committed, waiting for passes of theirs or of an earlier one
  // (NewMetal4Passes).
  std::deque<XeMetal4CommandBuffer*> pending_;
  // On the GPU, in order. They can finish in another one, but like those of
  // Metal 3 are reported in order.
  std::deque<XeMetal4CommandBuffer*> running_;
  Metal4QueueHazards hazards_;
  // Updated by render encoders after their pixels.
  id<MTLFence> fences_[kMetal4FenceCount];
  std::mutex pool_mutex_;
  std::vector<std::unique_ptr<Recorder>> pool_;
}
@property(copy, atomic) NSString* label;
- (instancetype)initWithDevice:(id<MTLDevice>)device;
- (std::unique_ptr<Recorder>)takeRecorder;
- (void)recycle:(std::unique_ptr<Recorder>)recorder;
// submit_mutex_ held.
- (void)submitReady;
@end

API_AVAILABLE(macos(26.0))
@interface XeMetal4CommandBuffer : NSObject <MTLCommandBuffer> {
 @public
  XeMetal4Queue* owner_;
  // Two, as two threads can encode at once: the command buffer's own and its
  // passes' (NewMetal4Passes). Of the latter, all share the second.
  std::unique_ptr<Recorder> own_recorder_, passes_recorder_;
  Recorder* recorder_;
  uint64_t serial_;
  // In order: id<MTL4CommandBuffer>, a Metal3Section, or the command buffer of
  // NewMetal4Passes.
  NSMutableArray* parts_;
  // Of the latter, those not finished. Under the queue's submit_mutex_.
  uint32_t unfinished_passes_;
  // In one of those: whose they are, until they are finished.
  XeMetal4CommandBuffer* passes_of_;
  // Every encoder waits for all earlier work and later ones for them: with
  // passes encoded on another thread, the order of uses is not known here.
  bool untracked_;
  // Of Metal4QueueHazards::Commit.
  uint64_t first_encoder_;
  // Under the queue's submit_mutex_.
  bool finished_;
  id<MTL4CommandBuffer> open_;
  // Compute and copy encoders in a row share one, still open, as the GPU takes
  // time to go from one to the next. (Metal 3 joins them too.)
  id<MTL4ComputeCommandEncoder> compute_;
  // The pipeline of that, which `use:` keeps alive.
  const void* compute_pipeline_;
  id<MTLDrawable> drawable_;
  CFTimeInterval drawable_duration_;
  NSMutableArray* completed_handlers_;
  std::mutex mutex_;
  std::condition_variable done_;
  MTLCommandBufferStatus status_;
  bool handled_;
  NSError* error_;
  CFTimeInterval gpu_start_, gpu_end_;
}
@property(copy, atomic) NSString* label;
- (instancetype)initWithQueue:(XeMetal4Queue*)queue;
- (instancetype)initPassesOf:(XeMetal4CommandBuffer*)command_buffer;
// With no encoder open.
- (id<MTL4CommandBuffer>)open;
- (void)closeCompute;
// Ends the part of `encoder` that a compute or copy encoder is.
- (void)endCompute:(id<MTL4ComputeCommandEncoder>)encoder labeled:(bool)labeled;
// Whether that is a debug group, which has to end.
- (bool)labelCompute:(id<MTL4ComputeCommandEncoder>)encoder
               label:(NSString*)label
             labeled:(bool)labeled;
- (void)closePart;
- (Metal4Hazards::Resource*)use:(id)allocation;
// `encoder` is the open one; a write can also read.
- (void)use:(id)allocation
      stages:(uint32_t)stages
       write:(bool)write
          on:(id<MTL4CommandEncoder>)encoder;
- (void)use:(Metal4Hazards::Resource*)resource
    inStages:(uint32_t)stages
       write:(bool)write
          on:(id<MTL4CommandEncoder>)encoder;
// Only `length` bytes from `offset`, or all if 0.
- (void)use:(Metal4Hazards::Resource*)resource
      offset:(NSUInteger)offset
      length:(NSUInteger)length
    inStages:(uint32_t)stages
       write:(bool)write
          on:(id<MTL4CommandEncoder>)encoder;
// Returns the fence to update after the pixels, if any.
- (id<MTLFence>)begin:(id<MTL4CommandEncoder>)encoder stages:(MTLStages)stages;
- (void)finish;
- (MTLGPUAddress)push:(const void*)bytes length:(NSUInteger)length;
- (void)submit;
@end

API_AVAILABLE(macos(26.0))
@interface XeMetal3Section : NSObject {
 @public
  id<MTLCommandBuffer> command_buffer_;
  id<MTLEvent> event_;
}
@end
@implementation XeMetal3Section
@end

namespace {

// The table of a render stage.
uint32_t StageOf(uint32_t table) {
  return table == kFragment ? kUsePixels : kUseGeometry;
}
uint32_t StagesOf(MTLRenderStages stages) {
  return (stages & (MTLRenderStageVertex | MTLRenderStageObject |
                    MTLRenderStageMesh)
              ? kUseGeometry
              : 0) |
         (stages & (MTLRenderStageFragment | MTLRenderStageTile) ? kUsePixels
                                                                 : 0);
}

void BindBuffer(Metal4Bindings& bindings, id<MTLBuffer> buffer,
                NSUInteger offset, NSUInteger index)
    API_AVAILABLE(macos(26.0)) {
  bindings.base[index] = buffer ? buffer.gpuAddress : 0;
  [bindings.table setAddress:buffer ? bindings.base[index] + offset : 0
                     atIndex:index];
}
void BindBytes(XeMetal4CommandBuffer* cb, Metal4Bindings& bindings,
               const void* bytes, NSUInteger length, NSUInteger index)
    API_AVAILABLE(macos(26.0)) {
  bindings.base[index] = [cb push:bytes length:length];
  [bindings.table setAddress:bindings.base[index] atIndex:index];
}
void BindTexture(Metal4Bindings& bindings, id<MTLTexture> texture,
                 NSUInteger index) API_AVAILABLE(macos(26.0)) {
  [bindings.table setTexture:texture ? texture.gpuResourceID : MTLResourceID{}
                     atIndex:index];
}
void BindSampler(XeMetal4CommandBuffer* cb, Metal4Bindings& bindings,
                 id<MTLSamplerState> sampler, NSUInteger index)
    API_AVAILABLE(macos(26.0)) {
  if (sampler) {
    [cb use:sampler];
  }
  [bindings.table
      setSamplerState:sampler ? sampler.gpuResourceID : MTLResourceID{}
              atIndex:index];
}

}  // namespace

API_AVAILABLE(macos(26.0))
@interface XeMetal4ComputeBindings : NSObject {
 @public
  std::vector<ComputeBinding> bindings_;
}
@end
@implementation XeMetal4ComputeBindings
@end
static char kComputeBindingsKey;

API_AVAILABLE(macos(26.0))
@interface XeMetal4RenderEncoder : NSObject <MTLRenderCommandEncoder> {
 @public
  XeMetal4CommandBuffer* cb_;
  id<MTL4RenderCommandEncoder> enc_;
  // To update after the pixels, if any.
  id<MTLFence> fence_;
  Metal4Draws draws_;
}
@end

API_AVAILABLE(macos(26.0))
@interface XeMetal4ComputeEncoder : NSObject <MTLComputeCommandEncoder> {
 @public
  XeMetal4CommandBuffer* cb_;
  id<MTL4ComputeCommandEncoder> enc_;
  Metal4Bindings bindings_;
  // Null where unknown.
  const std::vector<ComputeBinding>* pipeline_;
  Metal4Hazards::Resource* buffers_[kBufferSlots];
  Metal4Hazards::Resource* textures_[kTextureSlots];
  // Of the latter, those that can be written.
  bool writable_[kTextureSlots];
  // LimitMetal4Buffer.
  Metal4Hazards::Resource* limited_;
  NSUInteger limited_offset_;
  NSUInteger limited_length_;
  bool concurrent_;
  bool dispatched_;
  bool labeled_;
}
- (void)useBuffer:(Metal4Hazards::Resource*)buffer write:(bool)write;
@end

API_AVAILABLE(macos(26.0))
@interface XeMetal4BlitEncoder : NSObject <MTLBlitCommandEncoder> {
 @public
  XeMetal4CommandBuffer* cb_;
  id<MTL4ComputeCommandEncoder> enc_;
  // Since the last barrier.
  std::unordered_set<const void*> read_, written_;
  bool labeled_;
}
@end

@implementation XeMetal4Queue
- (instancetype)initWithDevice:(id<MTLDevice>)device {
  if (!(self = [super init])) {
    return nil;
  }
  device_ = device;
  feedback_queue_ = dispatch_queue_create(
      "xenia Metal 4 feedback",
      dispatch_queue_attr_make_with_qos_class(
          DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
  MTL4CommandQueueDescriptor* desc = [MTL4CommandQueueDescriptor new];
  desc.label = @"xenia Metal 4";
  // The property does not retain it, yet the queue releases it (macOS 27.3).
  CFBridgingRetain(feedback_queue_);
  desc.feedbackQueue = feedback_queue_;
  NSError* error = nil;
  queue_ = [device newMTL4CommandQueueWithDescriptor:desc error:&error];
  queue3_ = [device newCommandQueue];
  for (uint32_t i = 0; i < kMetal4FenceCount; ++i) {
    fences_[i] = [device newFence];
  }
  if (!queue_ || !queue3_) {
    XELOGE("Metal 4: no command queue: {}",
           error ? error.localizedDescription.UTF8String : "nil");
    return nil;
  }
  return residency_.Initialize(device, queue_) ? self : nil;
}
- (id<MTLDevice>)device {
  return device_;
}
- (id<MTLCommandBuffer>)commandBuffer {
  return [[XeMetal4CommandBuffer alloc] initWithQueue:self];
}
- (id<MTLCommandBuffer>)commandBufferWithDescriptor:
    (MTLCommandBufferDescriptor*)descriptor {
  return [self commandBuffer];
}
- (void)addResidencySet:(id<MTLResidencySet>)set {
  [queue_ addResidencySet:set];
}
- (void)removeResidencySet:(id<MTLResidencySet>)set {
  [queue_ removeResidencySet:set];
}
- (std::unique_ptr<Recorder>)takeRecorder {
  {
    std::lock_guard<std::mutex> lock(pool_mutex_);
    if (!pool_.empty()) {
      std::unique_ptr<Recorder> recorder = std::move(pool_.back());
      pool_.pop_back();
      return recorder;
    }
  }
  auto recorder = std::make_unique<Recorder>();
  recorder->allocator = [device_ newCommandAllocator];
  MTL4ArgumentTableDescriptor* desc = [MTL4ArgumentTableDescriptor new];
  desc.maxBufferBindCount = kBufferSlots;
  desc.maxTextureBindCount = kTextureSlots;
  desc.maxSamplerStateBindCount = kSamplerSlots;
  desc.initializeBindings = YES;
  bool made = recorder->allocator != nil;
  NSError* error = nil;
  for (id<MTL4ArgumentTable> __strong& table : recorder->tables) {
    table = [device_ newArgumentTableWithDescriptor:desc error:&error];
    made &= table != nil;
  }
  if (!made) {
    XELOGE("Metal 4: no command memory: {}",
           error ? error.localizedDescription.UTF8String : "nil");
    return nullptr;
  }
  return recorder;
}
- (void)recycle:(std::unique_ptr<Recorder>)recorder {
  if (!recorder) {
    return;
  }
  recorder->Reset();
  std::lock_guard<std::mutex> lock(pool_mutex_);
  pool_.push_back(std::move(recorder));
}
- (void)submitReady {
  while (!pending_.empty() && !pending_.front()->unfinished_passes_) {
    XeMetal4CommandBuffer* command_buffer = pending_.front();
    pending_.pop_front();
    [command_buffer submit];
  }
}
@end

@implementation XeMetal4CommandBuffer
- (instancetype)initWithQueue:(XeMetal4Queue*)queue {
  if (!(self = [super init])) {
    return nil;
  }
  owner_ = queue;
  own_recorder_ = [queue takeRecorder];
  recorder_ = own_recorder_.get();
  if (!recorder_) {
    return nil;
  }
  recorder_->hazards.Reset(&queue->hazards_);
  untracked_ = !TrackHazards();
  serial_ = queue->residency_.Begin();
  parts_ = [NSMutableArray new];
  completed_handlers_ = [NSMutableArray new];
  status_ = MTLCommandBufferStatusNotEnqueued;
  return self;
}
- (instancetype)initPassesOf:(XeMetal4CommandBuffer*)command_buffer {
  if (!(self = [super init])) {
    return nil;
  }
  owner_ = command_buffer->owner_;
  if (!command_buffer->passes_recorder_) {
    command_buffer->passes_recorder_ = [owner_ takeRecorder];
  }
  recorder_ = command_buffer->passes_recorder_.get();
  if (!recorder_) {
    return nil;
  }
  passes_of_ = command_buffer;
  untracked_ = true;
  serial_ = command_buffer->serial_;
  parts_ = [NSMutableArray new];
  status_ = MTLCommandBufferStatusNotEnqueued;
  return self;
}
- (void)dealloc {
  // Dropped without a commit.
  if (own_recorder_) {
    [self closePart];
    owner_->residency_.End(serial_);
    [owner_ recycle:std::move(own_recorder_)];
    [owner_ recycle:std::move(passes_recorder_)];
  }
}
- (void)closeCompute {
  if (compute_) {
    [compute_ endEncoding];
    compute_ = nil;
    compute_pipeline_ = nullptr;
  }
}
- (void)endCompute:(id<MTL4ComputeCommandEncoder>)encoder
           labeled:(bool)labeled {
  if (labeled) {
    [encoder popDebugGroup];
  }
  if (encoder != compute_) {
    [encoder endEncoding];
  }
}
- (bool)labelCompute:(id<MTL4ComputeCommandEncoder>)encoder
               label:(NSString*)label
             labeled:(bool)labeled {
  if (!encoder.label) {
    encoder.label = label;
  }
  if (encoder != compute_ || !label) {
    return labeled;
  }
  if (labeled) {
    [encoder popDebugGroup];
  }
  [encoder pushDebugGroup:label];
  return true;
}
- (id<MTL4CommandBuffer>)open {
  [self closeCompute];
  if (!open_) {
    open_ = [owner_->device_ newCommandBuffer];
    open_.label = self.label;
    [open_ beginCommandBufferWithAllocator:recorder_->allocator];
  }
  return open_;
}
- (void)closePart {
  [self closeCompute];
  if (open_) {
    [open_ endCommandBuffer];
    [parts_ addObject:open_];
    open_ = nil;
  }
}
- (Metal4Hazards::Resource*)use:(id)allocation {
  auto [it, added] =
      recorder_->seen.try_emplace((__bridge const void*)allocation, nullptr);
  if (added) {
    uint64_t start;
    if (const void* contents =
            owner_->residency_.Use(allocation, serial_, &start)) {
      it->second = recorder_->hazards.Find(contents);
      it->second->start = start;
    }
  }
  return it->second;
}
- (void)use:(id)allocation
      stages:(uint32_t)stages
       write:(bool)write
          on:(id<MTL4CommandEncoder>)encoder {
  [self use:[self use:allocation] inStages:stages write:write on:encoder];
}
- (void)use:(Metal4Hazards::Resource*)resource
    inStages:(uint32_t)stages
       write:(bool)write
          on:(id<MTL4CommandEncoder>)encoder {
  [self use:resource offset:0 length:0 inStages:stages write:write on:encoder];
}
- (void)use:(Metal4Hazards::Resource*)resource
      offset:(NSUInteger)offset
      length:(NSUInteger)length
    inStages:(uint32_t)stages
       write:(bool)write
          on:(id<MTL4CommandEncoder>)encoder {
  if (untracked_ || !resource || !stages) {
    return;
  }
  Metal4FenceSet fences[kMetal4Stages];
  Metal4FenceSet* const fences_out = UseFences() ? fences : nullptr;
  Metal4Hazards& hazards = recorder_->hazards;
  const uint32_t waits =
      length && resource->start
          ? hazards.UseRange(resource, offset, length, stages, write,
                             fences_out)
          : hazards.Use(resource, stages, write, fences_out);
  if (waits) {
    EncodeWaits(encoder, waits);
  }
  const MTLStages before[kMetal4Stages] = {kGeometryStages, kPixelStages,
                                           kComputeStages};
  for (uint32_t stage = 0; stage < kMetal4Stages; ++stage) {
    if (fences[stage].none()) {
      continue;
    }
    for (uint32_t i = 0; i < kMetal4FenceCount; ++i) {
      if (fences[stage][i]) {
        [encoder waitForFence:owner_->fences_[i]
            beforeEncoderStages:before[stage]];
      }
    }
  }
}
- (id<MTLFence>)begin:(id<MTL4CommandEncoder>)encoder
               stages:(MTLStages)stages {
  if (untracked_) {
    EncodeWaitForAll(encoder, stages);
    return nil;
  }
  const bool render = (stages & kPixelStages) != 0;
  const uint32_t fence = recorder_->hazards.BeginEncoder(render);
  return render && UseFences() ? owner_->fences_[fence] : nil;
}
- (MTLGPUAddress)push:(const void*)bytes length:(NSUInteger)length {
  Recorder& r = *recorder_;
  if (r.chunk < r.chunks.size() && r.chunk_used + length > kChunkSize) {
    ++r.chunk;
    r.chunk_used = 0;
  }
  if (r.chunk == r.chunks.size()) {
    r.chunks.push_back([owner_->device_
        newBufferWithLength:std::max(length, kChunkSize)
                    options:MTLResourceStorageModeShared |
                            MTLResourceCPUCacheModeWriteCombined]);
  }
  id<MTLBuffer> chunk = r.chunks[r.chunk];
  if (!r.chunk_used) {
    [self use:chunk];
  }
  const NSUInteger offset = r.chunk_used;
  std::memcpy(static_cast<uint8_t*>(chunk.contents) + offset, bytes, length);
  r.chunk_used = (offset + length + 31) & ~NSUInteger(31);
  return chunk.gpuAddress + offset;
}

- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:
    (MTLRenderPassDescriptor*)pass {
  MTL4RenderPassDescriptor* desc = [MTL4RenderPassDescriptor new];
  for (NSUInteger i = 0; i < 8; ++i) {
    MTLRenderPassColorAttachmentDescriptor* color = pass.colorAttachments[i];
    if (color.texture) {
      desc.colorAttachments[i] = color;
    }
  }
  if (pass.depthAttachment.texture) {
    desc.depthAttachment = pass.depthAttachment;
  }
  if (pass.stencilAttachment.texture) {
    desc.stencilAttachment = pass.stencilAttachment;
  }
  desc.renderTargetArrayLength = pass.renderTargetArrayLength;
  desc.renderTargetWidth = pass.renderTargetWidth;
  desc.renderTargetHeight = pass.renderTargetHeight;
  desc.defaultRasterSampleCount = pass.defaultRasterSampleCount;
  desc.imageblockSampleLength = pass.imageblockSampleLength;
  desc.threadgroupMemoryLength = pass.threadgroupMemoryLength;
  desc.tileWidth = pass.tileWidth;
  desc.tileHeight = pass.tileHeight;
  desc.rasterizationRateMap = pass.rasterizationRateMap;
  if (pass.visibilityResultBuffer) {
    desc.visibilityResultBuffer = pass.visibilityResultBuffer;
    desc.visibilityResultType = pass.visibilityResultType;
  }
  MTLSamplePosition positions[16];
  const NSUInteger position_count = [pass getSamplePositions:nil count:0];
  if (position_count && position_count <= 16) {
    [pass getSamplePositions:positions count:position_count];
    [desc setSamplePositions:positions count:position_count];
  }
  XeMetal4RenderEncoder* encoder = [XeMetal4RenderEncoder new];
  encoder->cb_ = self;
  encoder->enc_ = [[self open] renderCommandEncoderWithDescriptor:desc];
  if (!encoder->enc_) {
    return nil;
  }
  encoder->fence_ =
      [self begin:encoder->enc_ stages:kGeometryStages | kPixelStages];
  auto attach = [&](MTLRenderPassAttachmentDescriptor* attachment) {
    for (id<MTLTexture> texture :
         {attachment.texture, attachment.resolveTexture}) {
      if (texture) {
        [self use:texture stages:kUsePixels write:true on:encoder->enc_];
      }
    }
  };
  for (NSUInteger i = 0; i < 8; ++i) {
    attach(pass.colorAttachments[i]);
  }
  attach(pass.depthAttachment);
  attach(pass.stencilAttachment);
  if (pass.visibilityResultBuffer) {
    // Not a reason to wait for other passes: each query has a place of its
    // own, which only the CPU reads, once the command buffer is done.
    [self use:pass.visibilityResultBuffer];
  }
  encoder->draws_.encoder = encoder->enc_;
  encoder->draws_.command_buffer = (__bridge void*)self;
  const MTLRenderStages stages[4] = {MTLRenderStageVertex,
                                     MTLRenderStageFragment,
                                     MTLRenderStageObject, MTLRenderStageMesh};
  for (uint32_t i = 0; i < 4; ++i) {
    encoder->draws_.stages[i].table = recorder_->tables[i];
    [encoder->enc_ setArgumentTable:recorder_->tables[i] atStages:stages[i]];
  }
  return encoder;
}

- (id<MTL4ComputeCommandEncoder>)orderedComputeEncoder {
  if (compute_) {
    recorder_->hazards.BeginEncoder(false, true);
    return compute_;
  }
  id<MTL4ComputeCommandEncoder> encoder = [[self open] computeCommandEncoder];
  [self begin:encoder stages:kComputeStages];
  if (!untracked_ && JoinCompute()) {
    compute_ = encoder;
  }
  return encoder;
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:
    (MTLDispatchType)type {
  XeMetal4ComputeEncoder* encoder = [XeMetal4ComputeEncoder new];
  encoder->cb_ = self;
  encoder->enc_ = [self orderedComputeEncoder];
  if (!encoder->enc_) {
    return nil;
  }
  encoder->concurrent_ = type == MTLDispatchTypeConcurrent;
  encoder->bindings_.table = recorder_->tables[kCompute];
  [encoder->enc_ setArgumentTable:recorder_->tables[kCompute]];
  return encoder;
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoder {
  return [self computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
  XeMetal4BlitEncoder* encoder = [XeMetal4BlitEncoder new];
  encoder->cb_ = self;
  encoder->enc_ = [self orderedComputeEncoder];
  return encoder->enc_ ? encoder : nil;
}

- (void)presentDrawable:(id<MTLDrawable>)drawable {
  drawable_ = drawable;
}
- (void)presentDrawable:(id<MTLDrawable>)drawable
    afterMinimumDuration:(CFTimeInterval)duration {
  drawable_ = drawable;
  drawable_duration_ = duration;
}
- (void)addCompletedHandler:(MTLCommandBufferHandler)block {
  [completed_handlers_ addObject:[block copy]];
}

- (void)commit {
  [self closePart];
  {
    std::lock_guard<std::mutex> lock(mutex_);
    status_ = MTLCommandBufferStatusCommitted;
  }
  std::lock_guard<std::mutex> submit(owner_->submit_mutex_);
  bool barrier = false;
  first_encoder_ =
      owner_->hazards_.Commit(recorder_->hazards, untracked_, &barrier);
  if (barrier) {
    id<MTL4ComputeCommandEncoder> encoder = [[self open] computeCommandEncoder];
    EncodeWaitForAll(encoder, MTLStageAll);
    [encoder endEncoding];
    [open_ endCommandBuffer];
    [parts_ insertObject:open_ atIndex:0];
    open_ = nil;
  }
  owner_->pending_.push_back(self);
  [owner_ submitReady];
}
- (void)submit {
  owner_->running_.push_back(self);
  owner_->residency_.Commit();
  id<MTL4CommandQueue> queue = owner_->queue_;
  if (drawable_) {
    [queue waitForDrawable:drawable_];
  }
  NSMutableArray* parts = [NSMutableArray new];
  for (id part in parts_) {
    if ([part isKindOfClass:[XeMetal4CommandBuffer class]]) {
      [parts addObjectsFromArray:((XeMetal4CommandBuffer*)part)->parts_];
    } else {
      [parts addObject:part];
    }
  }
  // The feedback comes with the last part, so that is a Metal 4 one.
  if (!parts.count ||
      [parts.lastObject isKindOfClass:[XeMetal3Section class]]) {
    [parts addObject:[self open]];
    [self closePart];
  }
  const NSUInteger count = parts.count;
  for (NSUInteger i = 0; i < count; ++i) {
    id part = parts[i];
    if ([part isKindOfClass:[XeMetal3Section class]]) {
      XeMetal3Section* section = part;
      [queue signalEvent:section->event_ value:1];
      [section->command_buffer_ commit];
      [queue waitForEvent:section->event_ value:2];
      continue;
    }
    // Neighbors go in one commit.
    std::vector<id<MTL4CommandBuffer>> group = {part};
    while (i + 1 < count &&
           ![parts[i + 1] isKindOfClass:[XeMetal3Section class]]) {
      group.push_back(parts[++i]);
    }
    const bool last = i + 1 == count;
    MTL4CommitOptions* options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
      [self partDone:feedback last:last];
    }];
    [queue commit:group.data() count:group.size() options:options];
  }
  if (drawable_) {
    [queue signalDrawable:drawable_];
    if (drawable_duration_ > 0.0) {
      [drawable_ presentAfterMinimumDuration:drawable_duration_];
    } else {
      [drawable_ present];
    }
    drawable_ = nil;
  }
}
- (void)partDone:(id<MTL4CommitFeedback>)feedback last:(bool)last {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (feedback.error && !error_) {
      error_ = feedback.error;
    }
    if (gpu_start_ == 0.0) {
      gpu_start_ = feedback.GPUStartTime;
    }
    gpu_end_ = std::max(gpu_end_, feedback.GPUEndTime);
    if (!last) {
      return;
    }
  }
  std::vector<XeMetal4CommandBuffer*> finished;
  {
    std::lock_guard<std::mutex> lock(owner_->submit_mutex_);
    finished_ = true;
    auto& running = owner_->running_;
    while (!running.empty() && running.front()->finished_) {
      finished.push_back(running.front());
      running.pop_front();
    }
  }
  for (XeMetal4CommandBuffer* command_buffer : finished) {
    [command_buffer finish];
  }
}
- (void)finish {
  owner_->hazards_.End(first_encoder_);
  [parts_ removeAllObjects];
  recorder_ = nullptr;
  [owner_ recycle:std::move(own_recorder_)];
  [owner_ recycle:std::move(passes_recorder_)];
  owner_->residency_.End(serial_);
  // As in Metal 3, a handler sees the final status, and waitUntilCompleted
  // returns once all of them ran.
  {
    std::lock_guard<std::mutex> lock(mutex_);
    status_ = error_ ? MTLCommandBufferStatusError
                     : MTLCommandBufferStatusCompleted;
  }
  for (MTLCommandBufferHandler handler in completed_handlers_) {
    handler(self);
  }
  [completed_handlers_ removeAllObjects];
  std::lock_guard<std::mutex> lock(mutex_);
  handled_ = true;
  done_.notify_all();
}
- (void)waitUntilCompleted {
  std::unique_lock<std::mutex> lock(mutex_);
  done_.wait(lock, [self] { return handled_; });
}
- (MTLCommandBufferStatus)status {
  std::lock_guard<std::mutex> lock(mutex_);
  return status_;
}
- (NSError*)error {
  std::lock_guard<std::mutex> lock(mutex_);
  return error_;
}
- (CFTimeInterval)GPUStartTime {
  std::lock_guard<std::mutex> lock(mutex_);
  return gpu_start_;
}
- (CFTimeInterval)GPUEndTime {
  std::lock_guard<std::mutex> lock(mutex_);
  return gpu_end_;
}
- (id<MTLDevice>)device {
  return owner_->device_;
}
- (id<MTLCommandQueue>)commandQueue {
  return owner_;
}
- (void)pushDebugGroup:(NSString*)string {
  [[self open] pushDebugGroup:string];
}
- (void)popDebugGroup {
  [[self open] popDebugGroup];
}
@end

@implementation XeMetal4RenderEncoder
- (id<MTLDevice>)device {
  return cb_->owner_->device_;
}
- (NSString*)label {
  return enc_.label;
}
- (void)setLabel:(NSString*)label {
  enc_.label = label;
}
- (void)pushDebugGroup:(NSString*)string {
  [enc_ pushDebugGroup:string];
}
- (void)popDebugGroup {
  [enc_ popDebugGroup];
}
- (void)insertDebugSignpost:(NSString*)string {
  [enc_ insertDebugSignpost:string];
}
- (void)endEncoding {
  if (fence_) {
    [enc_ updateFence:fence_ afterEncoderStages:kPixelStages];
  }
  [enc_ endEncoding];
}
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)state {
  [cb_ use:state];
  [enc_ setRenderPipelineState:state];
}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)state {
  if (state) {
    [cb_ use:state];
  }
  [enc_ setDepthStencilState:state];
}
- (void)setViewport:(MTLViewport)viewport {
  [enc_ setViewport:viewport];
}
- (void)setScissorRect:(MTLScissorRect)rect {
  [enc_ setScissorRect:rect];
}
- (void)setCullMode:(MTLCullMode)mode {
  [enc_ setCullMode:mode];
}
- (void)setFrontFacingWinding:(MTLWinding)winding {
  [enc_ setFrontFacingWinding:winding];
}
- (void)setTriangleFillMode:(MTLTriangleFillMode)mode {
  [enc_ setTriangleFillMode:mode];
}
- (void)setDepthClipMode:(MTLDepthClipMode)mode {
  [enc_ setDepthClipMode:mode];
}
- (void)setDepthBias:(float)bias slopeScale:(float)slope clamp:(float)clamp {
  [enc_ setDepthBias:bias slopeScale:slope clamp:clamp];
}
- (void)setBlendColorRed:(float)red
                   green:(float)green
                    blue:(float)blue
                   alpha:(float)alpha {
  [enc_ setBlendColorRed:red green:green blue:blue alpha:alpha];
}
- (void)setStencilReferenceValue:(uint32_t)value {
  [enc_ setStencilReferenceValue:value];
}
- (void)setStencilFrontReferenceValue:(uint32_t)front
                   backReferenceValue:(uint32_t)back {
  [enc_ setStencilFrontReferenceValue:front backReferenceValue:back];
}
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)mode
                         offset:(NSUInteger)offset {
  [enc_ setVisibilityResultMode:mode offset:offset];
}
- (void)setObjectThreadgroupMemoryLength:(NSUInteger)length
                                 atIndex:(NSUInteger)index {
  [enc_ setObjectThreadgroupMemoryLength:length atIndex:index];
}

- (void)bindBuffer:(id<MTLBuffer>)buffer
            offset:(NSUInteger)offset
             table:(uint32_t)table
             index:(NSUInteger)index {
  if (buffer) {
    [cb_ use:buffer stages:StageOf(table) write:false on:enc_];
  }
  BindBuffer(draws_.stages[table], buffer, offset, index);
}
- (void)bindTexture:(id<MTLTexture>)texture
              table:(uint32_t)table
              index:(NSUInteger)index {
  if (texture) {
    [cb_ use:texture stages:StageOf(table) write:false on:enc_];
  }
  BindTexture(draws_.stages[table], texture, index);
}
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {
  [self bindBuffer:b offset:o table:kVertex index:i];
}
- (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {
  [self bindBuffer:b offset:o table:kFragment index:i];
}
- (void)setObjectBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {
  [self bindBuffer:b offset:o table:kObject index:i];
}
- (void)setMeshBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {
  [self bindBuffer:b offset:o table:kMesh index:i];
}
- (void)setVertexBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {
  draws_.stages[kVertex].Offset(o, i);
}
- (void)setFragmentBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {
  draws_.stages[kFragment].Offset(o, i);
}
- (void)setObjectBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {
  draws_.stages[kObject].Offset(o, i);
}
- (void)setMeshBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {
  draws_.stages[kMesh].Offset(o, i);
}
- (void)setVertexBytes:(const void*)p length:(NSUInteger)n atIndex:(NSUInteger)i {
  BindBytes(cb_, draws_.stages[kVertex], p, n, i);
}
- (void)setFragmentBytes:(const void*)p length:(NSUInteger)n atIndex:(NSUInteger)i {
  BindBytes(cb_, draws_.stages[kFragment], p, n, i);
}
- (void)setObjectBytes:(const void*)p length:(NSUInteger)n atIndex:(NSUInteger)i {
  BindBytes(cb_, draws_.stages[kObject], p, n, i);
}
- (void)setMeshBytes:(const void*)p length:(NSUInteger)n atIndex:(NSUInteger)i {
  BindBytes(cb_, draws_.stages[kMesh], p, n, i);
}
- (void)setVertexTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {
  [self bindTexture:t table:kVertex index:i];
}
- (void)setFragmentTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {
  [self bindTexture:t table:kFragment index:i];
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i {
  BindSampler(cb_, draws_.stages[kFragment], s, i);
}

- (void)useResource:(id<MTLResource>)resource
              usage:(MTLResourceUsage)usage
             stages:(MTLRenderStages)stages {
  [cb_ use:resource
      stages:StagesOf(stages)
       write:(usage & MTLResourceUsageWrite) != 0
          on:enc_];
}
- (void)useResources:(const id<MTLResource>[])resources
               count:(NSUInteger)count
               usage:(MTLResourceUsage)usage
              stages:(MTLRenderStages)stages {
  for (NSUInteger i = 0; i < count; ++i) {
    [self useResource:resources[i] usage:usage stages:stages];
  }
}
- (void)useHeaps:(const id<MTLHeap>[])heaps
           count:(NSUInteger)count
          stages:(MTLRenderStages)stages {
  for (NSUInteger i = 0; i < count; ++i) {
    [cb_ use:heaps[i]];
  }
}
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope
                   afterStages:(MTLRenderStages)after
                  beforeStages:(MTLRenderStages)before {
  // The bits of MTLStages are those of MTLRenderStages.
  [enc_ barrierAfterEncoderStages:MTLStages(after)
              beforeEncoderStages:MTLStages(before)
                visibilityOptions:MTL4VisibilityOptionDevice];
}
// The order comes from the resources.
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages {
}
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages {
}

- (void)drawPrimitives:(MTLPrimitiveType)type
           vertexStart:(NSUInteger)start
           vertexCount:(NSUInteger)count {
  [enc_ drawPrimitives:type vertexStart:start vertexCount:count];
}
- (void)drawPrimitives:(MTLPrimitiveType)type
           vertexStart:(NSUInteger)start
           vertexCount:(NSUInteger)count
         instanceCount:(NSUInteger)instances {
  [enc_ drawPrimitives:type
           vertexStart:start
           vertexCount:count
         instanceCount:instances];
}
- (void)drawPrimitives:(MTLPrimitiveType)type
           vertexStart:(NSUInteger)start
           vertexCount:(NSUInteger)count
         instanceCount:(NSUInteger)instances
          baseInstance:(NSUInteger)base {
  [enc_ drawPrimitives:type
           vertexStart:start
           vertexCount:count
         instanceCount:instances
          baseInstance:base];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type
                   indexCount:(NSUInteger)count
                    indexType:(MTLIndexType)index_type
                  indexBuffer:(id<MTLBuffer>)buffer
            indexBufferOffset:(NSUInteger)offset
                instanceCount:(NSUInteger)instances
                   baseVertex:(NSInteger)base_vertex
                 baseInstance:(NSUInteger)base_instance {
  draws_.DrawIndexed(type, count, index_type, buffer, offset, instances,
                     base_vertex, base_instance);
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type
                   indexCount:(NSUInteger)count
                    indexType:(MTLIndexType)index_type
                  indexBuffer:(id<MTLBuffer>)buffer
            indexBufferOffset:(NSUInteger)offset {
  [self drawIndexedPrimitives:type
                   indexCount:count
                    indexType:index_type
                  indexBuffer:buffer
            indexBufferOffset:offset
                instanceCount:1
                   baseVertex:0
                 baseInstance:0];
}
- (void)drawMeshThreadgroups:(MTLSize)groups
    threadsPerObjectThreadgroup:(MTLSize)object
      threadsPerMeshThreadgroup:(MTLSize)mesh {
  [enc_ drawMeshThreadgroups:groups
      threadsPerObjectThreadgroup:object
        threadsPerMeshThreadgroup:mesh];
}
@end

@implementation XeMetal4ComputeEncoder
- (id<MTLDevice>)device {
  return cb_->owner_->device_;
}
- (NSString*)label {
  return enc_.label;
}
- (void)setLabel:(NSString*)label {
  labeled_ = [cb_ labelCompute:enc_ label:label labeled:labeled_];
}
- (void)pushDebugGroup:(NSString*)string {
  [enc_ pushDebugGroup:string];
}
- (void)popDebugGroup {
  [enc_ popDebugGroup];
}
- (void)endEncoding {
  [cb_ endCompute:enc_ labeled:labeled_];
}
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state {
  if (enc_ != cb_->compute_ ||
      cb_->compute_pipeline_ != (__bridge const void*)state) {
    [cb_ use:state];
    [enc_ setComputePipelineState:state];
    cb_->compute_pipeline_ = (__bridge const void*)state;
  }
  XeMetal4ComputeBindings* bindings =
      objc_getAssociatedObject(state, &kComputeBindingsKey);
  pipeline_ = bindings ? &bindings->bindings_ : nullptr;
}
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i {
  buffers_[i] = b ? [cb_ use:b] : nullptr;
  BindBuffer(bindings_, b, o, i);
}
- (void)setBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i {
  bindings_.Offset(o, i);
}
- (void)setBytes:(const void*)p length:(NSUInteger)n atIndex:(NSUInteger)i {
  buffers_[i] = nullptr;
  BindBytes(cb_, bindings_, p, n, i);
}
- (void)setTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i {
  textures_[i] = t ? [cb_ use:t] : nullptr;
  writable_[i] = t && (t.usage & MTLTextureUsageShaderWrite);
  BindTexture(bindings_, t, i);
}
- (void)setSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i {
  BindSampler(cb_, bindings_, s, i);
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)i {
  [enc_ setThreadgroupMemoryLength:length atIndex:i];
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage {
  [cb_ use:resource
      stages:kUseCompute
       write:(usage & MTLResourceUsageWrite) != 0
          on:enc_];
}
- (void)barrier {
  [enc_ barrierAfterEncoderStages:MTLStageDispatch
              beforeEncoderStages:MTLStageDispatch
                visibilityOptions:MTL4VisibilityOptionDevice];
}
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope {
  [self barrier];
}
- (void)useBuffer:(Metal4Hazards::Resource*)buffer write:(bool)write {
  const bool limited = buffer && buffer == limited_;
  [cb_ use:buffer
       offset:limited ? limited_offset_ : 0
        length:limited ? limited_length_ : 0
      inStages:kUseCompute
         write:write
            on:enc_];
}
// A serial encoder runs its dispatches one after the other.
- (void)willDispatch {
  if (pipeline_) {
    for (const ComputeBinding& binding : *pipeline_) {
      if (binding.texture) {
        [cb_ use:textures_[binding.index]
            inStages:kUseCompute
               write:binding.writes
                  on:enc_];
      } else {
        [self useBuffer:buffers_[binding.index] write:binding.writes];
      }
    }
  } else {
    for (Metal4Hazards::Resource* buffer : buffers_) {
      [self useBuffer:buffer write:true];
    }
    for (NSUInteger i = 0; i < kTextureSlots; ++i) {
      [cb_ use:textures_[i] inStages:kUseCompute write:writable_[i] on:enc_];
    }
  }
  if (dispatched_ && !concurrent_) {
    [self barrier];
  }
  dispatched_ = true;
}
- (void)dispatchThreads:(MTLSize)threads threadsPerThreadgroup:(MTLSize)group {
  [self willDispatch];
  [enc_ dispatchThreads:threads threadsPerThreadgroup:group];
}
- (void)dispatchThreadgroups:(MTLSize)groups
       threadsPerThreadgroup:(MTLSize)group {
  [self willDispatch];
  [enc_ dispatchThreadgroups:groups threadsPerThreadgroup:group];
}
@end

@implementation XeMetal4BlitEncoder
- (id<MTLDevice>)device {
  return cb_->owner_->device_;
}
- (NSString*)label {
  return enc_.label;
}
- (void)setLabel:(NSString*)label {
  labeled_ = [cb_ labelCompute:enc_ label:label labeled:labeled_];
}
- (void)pushDebugGroup:(NSString*)string {
  [enc_ pushDebugGroup:string];
}
- (void)popDebugGroup {
  [enc_ popDebugGroup];
}
- (void)endEncoding {
  [cb_ endCompute:enc_ labeled:labeled_];
}
- (void)updateFence:(id<MTLFence>)fence {
}
- (void)waitForFence:(id<MTLFence>)fence {
}
// Copies of one encoder run at once, unless one needs another's result. The
// ranges are those of buffers, with a length of 0 if not known.
- (void)willCopy:(id<MTLResource>)source
           range:(NSRange)source_range
              to:(id<MTLResource>)destination
           range:(NSRange)range {
  Metal4Hazards::Resource* from = source ? [cb_ use:source] : nullptr;
  Metal4Hazards::Resource* to = [cb_ use:destination];
  [cb_ use:from
       offset:source_range.location
        length:source_range.length
      inStages:kUseCompute
         write:false
            on:enc_];
  [cb_ use:to
       offset:range.location
        length:range.length
      inStages:kUseCompute
         write:true
            on:enc_];
  if (written_.count(to) || read_.count(to) || (from && written_.count(from))) {
    [enc_ barrierAfterEncoderStages:MTLStageBlit
                beforeEncoderStages:MTLStageBlit
                  visibilityOptions:MTL4VisibilityOptionDevice];
    read_.clear();
    written_.clear();
  }
  if (from) {
    read_.insert(from);
  }
  written_.insert(to);
}
- (void)fillBuffer:(id<MTLBuffer>)buffer range:(NSRange)range value:(uint8_t)value {
  [self willCopy:nil range:NSMakeRange(0, 0) to:buffer range:range];
  [enc_ fillBuffer:buffer range:range value:value];
}
- (void)copyFromBuffer:(id<MTLBuffer>)source
          sourceOffset:(NSUInteger)source_offset
              toBuffer:(id<MTLBuffer>)destination
     destinationOffset:(NSUInteger)destination_offset
                  size:(NSUInteger)size {
  [self willCopy:source
           range:NSMakeRange(source_offset, size)
              to:destination
           range:NSMakeRange(destination_offset, size)];
  [enc_ copyFromBuffer:source
           sourceOffset:source_offset
               toBuffer:destination
      destinationOffset:destination_offset
                   size:size];
}
- (void)copyFromBuffer:(id<MTLBuffer>)source
          sourceOffset:(NSUInteger)source_offset
     sourceBytesPerRow:(NSUInteger)row
   sourceBytesPerImage:(NSUInteger)image
            sourceSize:(MTLSize)size
             toTexture:(id<MTLTexture>)destination
      destinationSlice:(NSUInteger)slice
      destinationLevel:(NSUInteger)level
     destinationOrigin:(MTLOrigin)origin {
  [self willCopy:source
           range:NSMakeRange(0, 0)
              to:destination
           range:NSMakeRange(0, 0)];
  [enc_ copyFromBuffer:source
           sourceOffset:source_offset
      sourceBytesPerRow:row
    sourceBytesPerImage:image
             sourceSize:size
              toTexture:destination
       destinationSlice:slice
       destinationLevel:level
      destinationOrigin:origin];
}
- (void)copyFromTexture:(id<MTLTexture>)source
               sourceSlice:(NSUInteger)slice
               sourceLevel:(NSUInteger)level
              sourceOrigin:(MTLOrigin)origin
                sourceSize:(MTLSize)size
                  toBuffer:(id<MTLBuffer>)destination
         destinationOffset:(NSUInteger)offset
    destinationBytesPerRow:(NSUInteger)row
  destinationBytesPerImage:(NSUInteger)image
                   options:(MTLBlitOption)options {
  [self willCopy:source
           range:NSMakeRange(0, 0)
              to:destination
           range:NSMakeRange(0, 0)];
  [enc_ copyFromTexture:source
                   sourceSlice:slice
                   sourceLevel:level
                  sourceOrigin:origin
                    sourceSize:size
                      toBuffer:destination
             destinationOffset:offset
        destinationBytesPerRow:row
      destinationBytesPerImage:image
                       options:options];
}
- (void)copyFromTexture:(id<MTLTexture>)source
               sourceSlice:(NSUInteger)slice
               sourceLevel:(NSUInteger)level
              sourceOrigin:(MTLOrigin)origin
                sourceSize:(MTLSize)size
                  toBuffer:(id<MTLBuffer>)destination
         destinationOffset:(NSUInteger)offset
    destinationBytesPerRow:(NSUInteger)row
  destinationBytesPerImage:(NSUInteger)image {
  [self copyFromTexture:source
                   sourceSlice:slice
                   sourceLevel:level
                  sourceOrigin:origin
                    sourceSize:size
                      toBuffer:destination
             destinationOffset:offset
        destinationBytesPerRow:row
      destinationBytesPerImage:image
                       options:MTLBlitOptionNone];
}
- (void)copyFromTexture:(id<MTLTexture>)source
            sourceSlice:(NSUInteger)source_slice
            sourceLevel:(NSUInteger)source_level
           sourceOrigin:(MTLOrigin)source_origin
             sourceSize:(MTLSize)size
              toTexture:(id<MTLTexture>)destination
       destinationSlice:(NSUInteger)slice
       destinationLevel:(NSUInteger)level
      destinationOrigin:(MTLOrigin)origin {
  [self willCopy:source
           range:NSMakeRange(0, 0)
              to:destination
           range:NSMakeRange(0, 0)];
  [enc_ copyFromTexture:source
            sourceSlice:source_slice
            sourceLevel:source_level
           sourceOrigin:source_origin
             sourceSize:size
              toTexture:destination
       destinationSlice:slice
       destinationLevel:level
      destinationOrigin:origin];
}
@end

namespace xe {
namespace ui {
namespace metal {

bool Metal4Supported(id<MTLDevice> device) {
  if (@available(macOS 26.0, *)) {
    return [device supportsFamily:MTLGPUFamilyMetal4];
  }
  return false;
}

id<MTLCommandQueue> NewMetal4Queue(id<MTLDevice> device) {
  if (@available(macOS 26.0, *)) {
    if (Metal4Supported(device)) {
      return [[XeMetal4Queue alloc] initWithDevice:device];
    }
  }
  return nil;
}

bool IsMetal4Queue(id<MTLCommandQueue> queue) {
  if (@available(macOS 26.0, *)) {
    return [(NSObject*)queue isKindOfClass:[XeMetal4Queue class]];
  }
  return false;
}

Metal4Draws* GetMetal4Draws(id<MTLRenderCommandEncoder> encoder) {
  return [(NSObject*)encoder isKindOfClass:[XeMetal4RenderEncoder class]]
             ? &((XeMetal4RenderEncoder*)encoder)->draws_
             : nullptr;
}

void Metal4Draws::UseIndexBuffer(id<MTLBuffer> buffer) {
  XeMetal4CommandBuffer* cb = (__bridge XeMetal4CommandBuffer*)command_buffer;
  Metal4Hazards::Resource* resource = [cb use:buffer];
  index_ranged = resource && resource->start ? resource : nullptr;
  index_first = index_last = NSUIntegerMax;
  if (!index_ranged) {
    [cb use:resource inStages:kUseGeometry write:false on:encoder];
  }
}

void Metal4Draws::UseIndexRange(NSUInteger offset, NSUInteger length) {
  if (!length) {
    return;
  }
  const NSUInteger first = offset / kMetal4BlockBytes;
  const NSUInteger last = (offset + length - 1) / kMetal4BlockBytes;
  if (first == index_first && last == index_last) {
    return;
  }
  index_first = first;
  index_last = last;
  [(__bridge XeMetal4CommandBuffer*)command_buffer
           use:static_cast<Metal4Hazards::Resource*>(index_ranged)
        offset:offset
        length:length
      inStages:kUseGeometry
         write:false
            on:encoder];
}

void UseMetal4BufferRange(id<MTLRenderCommandEncoder> encoder,
                          id<MTLBuffer> buffer, NSUInteger offset,
                          NSUInteger length, MTLRenderStages stages) {
  if (@available(macOS 26.0, *)) {
    XeMetal4RenderEncoder* render = (XeMetal4RenderEncoder*)encoder;
    XeMetal4CommandBuffer* cb = render->cb_;
    Metal4Hazards::Resource* resource = [cb use:buffer];
    if (length) {
      [cb use:resource
             offset:offset
             length:length
           inStages:StagesOf(stages)
              write:false
                 on:render->enc_];
    }
  }
}

void LimitMetal4Buffer(id<MTLComputeCommandEncoder> encoder,
                       id<MTLBuffer> buffer, NSUInteger offset,
                       NSUInteger length) {
  if (@available(macOS 26.0, *)) {
    if ([(NSObject*)encoder isKindOfClass:[XeMetal4ComputeEncoder class]]) {
      XeMetal4ComputeEncoder* compute = (XeMetal4ComputeEncoder*)encoder;
      compute->limited_ = [compute->cb_ use:buffer];
      compute->limited_offset_ = offset;
      compute->limited_length_ = length;
    }
  }
}

void Metal4Draws::Buffer(uint32_t stage, id<MTLBuffer> buffer,
                         NSUInteger offset, NSUInteger index) {
  if (buffer) {
    [(__bridge XeMetal4CommandBuffer*)command_buffer use:buffer
                                                  stages:StageOf(stage)
                                                   write:false
                                                      on:encoder];
  }
  BindBuffer(stages[stage], buffer, offset, index);
}

id<MTLComputePipelineState> NewComputePipeline(id<MTLDevice> device,
                                               id<MTLFunction> function,
                                               NSError** error) {
  if (@available(macOS 26.0, *)) {
    if (function && Metal4Supported(device)) {
      MTLComputePipelineReflection* reflection = nil;
      id<MTLComputePipelineState> state = [device
          newComputePipelineStateWithFunction:function
                                      options:MTLPipelineOptionBindingInfo
                                   reflection:&reflection
                                        error:error];
      if (state && reflection) {
        XeMetal4ComputeBindings* bindings = [XeMetal4ComputeBindings new];
        for (id<MTLBinding> binding in reflection.bindings) {
          const bool texture = binding.type == MTLBindingTypeTexture;
          if (!binding.used ||
              (!texture && binding.type != MTLBindingTypeBuffer)) {
            continue;
          }
          const NSUInteger count =
              texture ? std::max<NSUInteger>(
                            1, ((id<MTLTextureBinding>)binding).arrayLength)
                      : 1;
          const NSUInteger slots = texture ? kTextureSlots : kBufferSlots;
          for (NSUInteger i = binding.index;
               i < std::min(slots, binding.index + count); ++i) {
            bindings->bindings_.push_back(
                {uint16_t(i), texture,
                 binding.access != MTLBindingAccessReadOnly});
          }
        }
        objc_setAssociatedObject(state, &kComputeBindingsKey, bindings,
                                 OBJC_ASSOCIATION_RETAIN);
      }
      return state;
    }
  }
  return [device newComputePipelineStateWithFunction:function error:error];
}

id<MTLCommandBuffer> NewMetal4Passes(id<MTLCommandBuffer> command_buffer) {
  if (@available(macOS 26.0, *)) {
    if ([(NSObject*)command_buffer
            isKindOfClass:[XeMetal4CommandBuffer class]]) {
      XeMetal4CommandBuffer* cb = (XeMetal4CommandBuffer*)command_buffer;
      XeMetal4CommandBuffer* passes =
          [[XeMetal4CommandBuffer alloc] initPassesOf:cb];
      if (!passes) {
        return nil;
      }
      [cb closePart];
      [cb->parts_ addObject:passes];
      cb->untracked_ = true;
      std::lock_guard<std::mutex> lock(cb->owner_->submit_mutex_);
      ++cb->unfinished_passes_;
      return passes;
    }
  }
  return nil;
}

void FinishMetal4Passes(id<MTLCommandBuffer> passes) {
  if (@available(macOS 26.0, *)) {
    XeMetal4CommandBuffer* cb = (XeMetal4CommandBuffer*)passes;
    [cb closePart];
    XeMetal4CommandBuffer* of = cb->passes_of_;
    cb->passes_of_ = nil;
    std::lock_guard<std::mutex> lock(of->owner_->submit_mutex_);
    --of->unfinished_passes_;
    [of->owner_ submitReady];
  }
}

id<MTL4Compiler> Metal4FxCompiler(id<MTLCommandBuffer> command_buffer) {
  if (![(NSObject*)command_buffer
          isKindOfClass:[XeMetal4CommandBuffer class]]) {
    return nil;
  }
  // XE_METAL4_FX=0: MetalFX through Metal 3, to compare.
  static const bool s_enabled = [] {
    const char* v = std::getenv("XE_METAL4_FX");
    return !(v && v[0] == '0' && !v[1]);
  }();
  if (!s_enabled) {
    return nil;
  }
  XeMetal4Queue* queue = ((XeMetal4CommandBuffer*)command_buffer)->owner_;
  std::call_once(queue->fx_compiler_once_, [&]() {
    NSError* error = nil;
    queue->fx_compiler_ = [queue->device_
        newCompilerWithDescriptor:[MTL4CompilerDescriptor new]
                            error:&error];
    if (!queue->fx_compiler_) {
      XELOGW("Metal 4: no compiler for MetalFX, using Metal 3: {}",
             error ? error.localizedDescription.UTF8String : "nil");
    }
  });
  return queue->fx_compiler_;
}

void EncodeMetal4Fx(id<MTLCommandBuffer> command_buffer, id effect,
                    std::initializer_list<id<MTLTexture>> textures) {
  XeMetal4CommandBuffer* cb = (XeMetal4CommandBuffer*)command_buffer;
  for (id<MTLTexture> texture : textures) {
    if (texture) {
      [cb use:texture];
    }
  }
  // The effect's encoders wait for nothing but its fence. What follows waits
  // for the effect as for everything earlier in the queue.
  id<MTL4FXSpatialScaler> fx = effect;
  if (!fx.fence) {
    fx.fence = [cb.device newFence];
  }
  id<MTL4ComputeCommandEncoder> earlier = [[cb open] computeCommandEncoder];
  EncodeWaitForAll(earlier, kComputeStages);
  cb->recorder_->hazards.Opaque();
  [earlier updateFence:fx.fence
      afterEncoderStages:MTLStageDispatch | MTLStageBlit];
  [earlier endEncoding];
  [fx encodeToCommandBuffer:[cb open]];
}

void EncodeWithMetal3(id<MTLCommandBuffer> command_buffer,
                      void (^encode)(id<MTLCommandBuffer>)) {
  if (@available(macOS 26.0, *)) {
    if ([(NSObject*)command_buffer
            isKindOfClass:[XeMetal4CommandBuffer class]]) {
      XeMetal4CommandBuffer* cb = (XeMetal4CommandBuffer*)command_buffer;
      [cb closePart];
      XeMetal3Section* section = [XeMetal3Section new];
      section->event_ = [cb.device newEvent];
      section->command_buffer_ = [cb->owner_->queue3_ commandBuffer];
      [section->command_buffer_ encodeWaitForEvent:section->event_ value:1];
      encode(section->command_buffer_);
      [section->command_buffer_ encodeSignalEvent:section->event_ value:2];
      [cb->parts_ addObject:section];
      cb->recorder_->hazards.Finished();
      return;
    }
  }
  encode(command_buffer);
}

}  // namespace metal
}  // namespace ui
}  // namespace xe
