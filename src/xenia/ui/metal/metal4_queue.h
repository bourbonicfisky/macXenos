/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_UI_METAL_METAL4_QUEUE_H_
#define XENIA_UI_METAL_METAL4_QUEUE_H_

#import <Metal/Metal.h>

#include <initializer_list>

namespace xe {
namespace ui {
namespace metal {

// The Metal 4 renderer (the metal4 setting). The renderer is written against
// the Metal 3 protocols; the queue made here accepts those calls and submits
// Metal 4 command buffers, so both share all code above the encoders. It does
// what Metal 4 leaves to the application: keeps the resources of a command
// buffer alive and resident, makes work wait for earlier work that wrote what
// it reads or used what it writes (metal4_hazards.h), and gives inline
// constants memory. Only the methods the renderer calls are there; another one
// stops with an unrecognized selector naming it.

// macOS 26 and a GPU of the Metal 4 family.
bool Metal4Supported(id<MTLDevice> device);

// Null where unsupported, or if creation fails.
id<MTLCommandQueue> NewMetal4Queue(id<MTLDevice> device);

// Whether the queue is one of the above.
bool IsMetal4Queue(id<MTLCommandQueue> queue);

// A compute pipeline with, for the above, what it writes. One made otherwise
// works too, but counts as writing all of its buffers. Same for Metal 3.
id<MTLComputePipelineState> NewComputePipeline(id<MTLDevice> device,
                                               id<MTLFunction> function,
                                               NSError** error);

// Render passes of `command_buffer` that another thread encodes while this one
// goes on with it, which Metal 3 does not allow: they take the place in its
// order that they have at this call. Returns the command buffer to encode them
// into, one after another, on one thread; that thread then calls
// FinishMetal4Passes. `command_buffer` may be committed before that: it and
// those committed after it go to the GPU once their passes are finished. Null
// for a Metal 3 command buffer. No encoder may be open.
id<MTLCommandBuffer> NewMetal4Passes(id<MTLCommandBuffer> command_buffer);
void FinishMetal4Passes(id<MTLCommandBuffer> passes);

// What to make a MetalFX effect with so that it encodes into `command_buffer`
// (EncodeMetal4Fx). Null for a Metal 3 one, or if there is no compiler.
API_AVAILABLE(macos(26.0))
id<MTL4Compiler> Metal4FxCompiler(id<MTLCommandBuffer> command_buffer);

// Encodes a MetalFX effect made with the above, after what `command_buffer`
// holds and before what is encoded into it next. `textures` are the effect's.
// No encoder may be open.
API_AVAILABLE(macos(26.0))
void EncodeMetal4Fx(id<MTLCommandBuffer> command_buffer, id effect,
                    std::initializer_list<id<MTLTexture>> textures);

// For what only takes a Metal 3 command buffer (MetalFX where the above is
// null): calls `encode` with
// `command_buffer`, or, if that is a Metal 4 one, with a Metal 3 one ordered
// between what it holds and what is encoded into it next. No encoder may be
// open.
void EncodeWithMetal3(id<MTLCommandBuffer> command_buffer,
                      void (^encode)(id<MTLCommandBuffer>));

// Of a large buffer such as guest memory, that the draws to come read only
// `length` bytes from `offset`, in place of a useResource for all of it. Work
// on other parts then has nothing to wait for (metal4_hazards.h). A length of 0
// only keeps the buffer resident. Only for encoders of a Metal 4 queue.
void UseMetal4BufferRange(id<MTLRenderCommandEncoder> encoder,
                          id<MTLBuffer> buffer, NSUInteger offset,
                          NSUInteger length, MTLRenderStages stages);

// The same for all dispatches of `encoder`, which has `buffer` bound; a length
// of 0 is all of it. Nothing on another queue. Copies need no such call.
void LimitMetal4Buffer(id<MTLComputeCommandEncoder> encoder,
                       id<MTLBuffer> buffer, NSUInteger offset,
                       NSUInteger length);

constexpr NSUInteger kMetal4BufferSlots = 31;

// The bindings of one stage of a Metal 4 encoder.
struct API_AVAILABLE(macos(26.0)) Metal4Bindings {
  id<MTL4ArgumentTable> __unsafe_unretained table;
  MTLGPUAddress base[kMetal4BufferSlots];

  void Offset(NSUInteger offset, NSUInteger index) {
    [table setAddress:base[index] + offset atIndex:index];
  }
};

// The calls nearly every draw of a game makes, straight to the Metal 4 encoder
// under a render encoder of a Metal 4 queue. Mixes with calls to that encoder.
struct API_AVAILABLE(macos(26.0)) Metal4Draws {
  id<MTL4RenderCommandEncoder> __unsafe_unretained encoder;
  void* command_buffer;
  Metal4Bindings stages[4];  // Vertex, fragment, object, mesh.
  // The index buffer of the last draw, mostly that of the next too.
  const void* index_buffer;
  MTLGPUAddress index_address;
  NSUInteger index_length;
  // Of a large one, each draw's part is noted (UseIndexRange): the buffer, and
  // the blocks noted last.
  void* index_ranged;
  NSUInteger index_first, index_last;

  void UseIndexBuffer(id<MTLBuffer> buffer);
  void UseIndexRange(NSUInteger offset, NSUInteger length);
  void Buffer(uint32_t stage, id<MTLBuffer> buffer, NSUInteger offset,
              NSUInteger index);
  void DrawIndexed(MTLPrimitiveType type, NSUInteger count,
                   MTLIndexType index_type,
                   id<MTLBuffer> __unsafe_unretained buffer, NSUInteger offset,
                   NSUInteger instances, NSInteger base_vertex,
                   NSUInteger base_instance) {
    if (index_buffer != (__bridge const void*)buffer) {
      UseIndexBuffer(buffer);
      index_buffer = (__bridge const void*)buffer;
      index_address = buffer.gpuAddress;
      index_length = buffer.length;
    }
    const NSUInteger bytes = count * (index_type == MTLIndexTypeUInt32 ? 4 : 2);
    const NSUInteger left = index_length > offset ? index_length - offset : 0;
    if (index_ranged) {
      UseIndexRange(offset, bytes < left ? bytes : left);
    }
    [encoder drawIndexedPrimitives:type
                        indexCount:count
                         indexType:index_type
                       indexBuffer:index_address + offset
                 indexBufferLength:bytes < left ? bytes : left
                     instanceCount:instances
                        baseVertex:base_vertex
                      baseInstance:base_instance];
  }
};

// Null for an encoder of another queue. Lives as long as the encoder.
Metal4Draws* GetMetal4Draws(id<MTLRenderCommandEncoder> encoder)
    API_AVAILABLE(macos(26.0));

}  // namespace metal
}  // namespace ui
}  // namespace xe

#endif  // XENIA_UI_METAL_METAL4_QUEUE_H_
