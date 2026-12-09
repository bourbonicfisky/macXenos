/**
******************************************************************************
* Xenia : Xbox 360 Emulator Research Project                                 *
******************************************************************************
* Copyright 2024 Xenia Canary. All rights reserved.                          *
* Released under the BSD license - see LICENSE in the root for more details. *
******************************************************************************
*/

#include "xenia/apu/xma_context_new.h"
#include "xenia/apu/xma_helpers.h"

#include "xenia/base/cvar.h"
#include "xenia/base/logging.h"
#include "xenia/base/platform.h"
#include "xenia/base/profiling.h"

extern "C" {
#if XE_COMPILER_MSVC
#pragma warning(push)
#pragma warning(disable : 4101 4244 5033)
#endif
#include "third_party/FFmpeg/libavcodec/avcodec.h"
#include "third_party/FFmpeg/libavutil/channel_layout.h"
#include "third_party/FFmpeg/libavutil/error.h"
#include "third_party/FFmpeg/libavutil/frame.h"
#include "third_party/FFmpeg/libavutil/intreadwrite.h"
#if XE_COMPILER_MSVC
#pragma warning(pop)
#endif
}  // extern "C"

DEFINE_bool(
    xma_decode_subframe, true,
    "Start an XMA context's first frame at the subframe in context DWORD1 "
    "bits 24-26, as the console does for a sample-accurate start. False reads "
    "those bits as output headroom, the old behavior: the first frame then "
    "decodes in full and the context hands out up to 7 subframes more than "
    "the sound has (GTA V froze in its prologue, GitHub issue 16).",
    "APU");

DEFINE_bool(
    xma_frame_trim, true,
    "Leave out the leading and trailing samples an XMA frame header marks as "
    "encoder delay and padding, in whole 128-sample subframes. Without it "
    "every sound starts with 384 samples of silence and ends with padding, so "
    "a sound the title loops by queueing its buffer again has a 13-22 ms gap "
    "at each pass (OutRun Online Arcade's engine clicked, GitHub issue 25).",
    "APU");

DEFINE_bool(
    xma_frame_trim_keep_counts, true,
    "With xma_frame_trim, hand the title as many output blocks per sound as "
    "the console does (whole frames): the blocks the trims leave out come "
    "back as silence after the sound's last frame, which is not trimmed. "
    "Trims also skip contexts whose output ring can't hold two decode passes "
    "and ignore a trim field FFmpeg carries over a context clear. Titles "
    "count the blocks: Crash: Mind over Mutant held its logos for 100 s "
    "waiting for 4 more, The Darkness stayed on a white screen. False trims "
    "as 1.1 did.",
    "APU");

DEFINE_bool(
    xma_frame_trim_sample_accurate, true,
    "With xma_frame_trim, trim to the exact sample count reported in the XMA "
    "frame header by carrying sub-subframe remainders (<128 samples) across "
    "consecutive frames. Rounding trim_end to whole 128-sample subframes "
    "chops up to 64 samples of live audio on looping sounds whose trim_end "
    "falls mid-subframe (e.g. OutRun Online Arcade accelerator engine loops "
    "with trim_end=64, GitHub issue 25). False restores whole-subframe "
    "rounding.",
    "APU");

// Credits for most of this code goes to:
// https://github.com/koolkdev/libertyv/blob/master/libav_wrapper/xma2dec.c

namespace xe {
namespace apu {

XmaContextNew::XmaContextNew() = default;

uint32_t XmaContextNew::OutputHeadroom(const XMA_CONTEXT_DATA& data) {
  return cvars::xma_decode_subframe ? 0 : data.decode_subframe;
}

XmaContextNew::~XmaContextNew() {
  if (av_context_) {
    avcodec_free_context(&av_context_);
  }
  if (av_frame_) {
    av_frame_free(&av_frame_);
  }
}

int XmaContextNew::Setup(uint32_t id, Memory* memory, uint32_t guest_ptr) {
  id_ = id;
  memory_ = memory;
  guest_ptr_ = guest_ptr;

  // Allocate ffmpeg stuff:
  av_packet_ = av_packet_alloc();
  assert_not_null(av_packet_);

  // find the XMA2 audio decoder
  av_codec_ = avcodec_find_decoder(AV_CODEC_ID_XMAFRAMES);
  if (!av_codec_) {
    XELOGE("XmaContext {}: Codec not found", id);
    return 1;
  }

  // The codec context and the packet buffer are allocated by PrepareDecoder
  // on the first frame this context decodes. The decoder owns 320 contexts
  // and a title uses a few of them; the codec's private data alone is 464 KB
  // of zeroed memory per context (145 MB for the set).

  av_frame_ = av_frame_alloc();
  if (!av_frame_) {
    XELOGE("XmaContext {}: Couldn't allocate frame", id);
    return 1;
  }

  // FYI: We're purposely not opening the codec here. That is done later.
  return 0;
}

RingBuffer XmaContextNew::PrepareOutputRingBuffer(XMA_CONTEXT_DATA* data) {
  const uint32_t output_capacity =
      data->output_buffer_block_count * kOutputBytesPerBlock;
  const uint32_t output_read_offset =
      data->output_buffer_read_offset * kOutputBytesPerBlock;
  const uint32_t output_write_offset =
      data->output_buffer_write_offset * kOutputBytesPerBlock;

  if (output_capacity > kOutputMaxSizeBytes) {
    XELOGW(
        "XmaContext {}: Output buffer uses more space than expected! "
        "(Actual: {} Max: {})",
        id(), output_capacity, kOutputMaxSizeBytes);
  }

  uint8_t* output_buffer = memory()->TranslatePhysical(data->output_buffer_ptr);

  // Output buffers are in raw PCM samples, 256 bytes per block.
  // Output buffer is a ring buffer. We need to write from the write offset
  // to the read offset.
  RingBuffer output_rb(output_buffer, output_capacity);
  output_rb.set_read_offset(output_read_offset);
  output_rb.set_write_offset(output_write_offset);
  remaining_subframe_blocks_in_output_buffer_ =
      (int32_t)output_rb.write_count() / kOutputBytesPerBlock;

  return output_rb;
}

bool XmaContextNew::Work() {
  if (!is_enabled() || !is_allocated()) {
    return false;
  }

  std::lock_guard<xe_mutex> lock(lock_);
  set_is_enabled(false);

  auto context_ptr = memory()->TranslateVirtual(guest_ptr());
  XMA_CONTEXT_DATA data(context_ptr);
  const XMA_CONTEXT_DATA initial_data = data;

  if (!data.output_buffer_valid) {
    return true;
  }

  RingBuffer output_rb = PrepareOutputRingBuffer(&data);

  if (data.IsConsumeOnlyContext()) {
    // Nothing to drain — don't touch the context or we'll reset the
    // game's output buffer offsets, causing stale PCM to be re-read.
    if (current_frame_remaining_subframes_ == 0) {
      return true;
    }
    XELOGAPU("XmaContext {}: Consume-only context, draining subframes", id());
    Consume(&output_rb, &data);
    data.output_buffer_write_offset =
        output_rb.write_offset() / kOutputBytesPerBlock;

    if (output_rb.empty()) {
      data.output_buffer_valid = false;
    }
    StoreContextMerged(data, initial_data, context_ptr);
    return true;
  }

  // Minimum free blocks needed before attempting a decode.
  // Use the number of subframes Consume() will actually write per iteration
  // (= subframe_decode_count, clamped to 1) plus any headroom requested by
  // output_buffer_padding.  Using a full-frame worth of space (the old
  // formula) was far too restrictive: games like TGM Ace use
  // subframe_decode_count=2 on a small ring buffer and never had 8 free
  // blocks available, causing the decoder to permanently stall.
  const uint32_t effective_sdc =
      std::max(static_cast<uint32_t>(1), data.subframe_decode_count);
  const int32_t minimum_subframe_decode_count =
      static_cast<int32_t>(effective_sdc) + OutputHeadroom(data);

  // We don't have enough space to even make one pass
  // Waiting for decoder to return more space.
  if (minimum_subframe_decode_count >
      remaining_subframe_blocks_in_output_buffer_) {
    XELOGAPU("XmaContext {}: No space for subframe decoding {}/{}!", id(),
             minimum_subframe_decode_count,
             remaining_subframe_blocks_in_output_buffer_);
    StoreContextMerged(data, initial_data, context_ptr);
    return true;
  }

  while (remaining_subframe_blocks_in_output_buffer_ >=
         minimum_subframe_decode_count) {
    XELOGAPU(
        "XmaContext {}: Write Count: {}, Capacity: {} - {} {} Subframes: {} "
        "Padding: {}",
        id(), (uint32_t)output_rb.write_count(),
        remaining_subframe_blocks_in_output_buffer_,
        data.input_buffer_0_valid + (data.input_buffer_1_valid << 1),
        data.output_buffer_valid, data.subframe_decode_count,
        data.decode_subframe);

    const uint32_t pre_decode_offset = data.input_buffer_read_offset;
    const uint8_t pre_remaining_subframes = current_frame_remaining_subframes_;

    Decode(&data);
    Consume(&output_rb, &data);

    // Don't abandon a partially consumed frame. Consume() hands over at most
    // subframe_decode_count blocks per pass so the pass that exhausts the
    // input typically leaves the rest of the frame undelivered. Work() has
    // already cleared is_enabled_ and only XMAEnableContext sets it again.
    // Game polling for the remainder therefore never kicks and nothing
    // else can ever deliver it so keep draining until the frame is out.
    if ((!data.IsAnyInputBufferValid() || data.error_status == 4) &&
        current_frame_remaining_subframes_ == 0) {
      XELOGAPU(
          "XmaContext {}: Work loop exit - buffers_valid={} error_status={}",
          id(), data.IsAnyInputBufferValid(), data.error_status);
      break;
    }

    // If Decode didn't advance the read offset and produced no new frame,
    // we can't make progress. Break to avoid spinning.
    // Only check when there were no pending subframes — if we entered this
    // iteration with subframes remaining, Decode() intentionally skipped
    // (offset unchanged) while Consume() drained the frame.
    if (pre_remaining_subframes == 0 &&
        data.input_buffer_read_offset == pre_decode_offset &&
        current_frame_remaining_subframes_ == 0) {
      XELOGAPU(
          "XmaContext {}: Decode stalled at offset {} (no progress), "
          "waiting for next buffer",
          id(), pre_decode_offset);
      break;
    }
  }

  if (initial_data.IsAnyInputBufferValid()) {
    data.output_buffer_write_offset =
        output_rb.write_offset() / kOutputBytesPerBlock;

  } else {
    // NFS: Carbon and NFS: MW use write_offset as a stall detector
    // make sure that they are equal if we're starved on input.
    if (data.output_buffer_write_offset != data.output_buffer_read_offset) {
      data.output_buffer_write_offset = data.output_buffer_read_offset;
      data.output_buffer_valid = 0;
    }
  }

  // Signal the game that the output buffer is full
  if (remaining_subframe_blocks_in_output_buffer_ == 0 && output_rb.empty()) {
    XELOGAPU("XmaContext {}: Output ring buffer is full, invalidating output",
             id());
    data.output_buffer_valid = 0;
  }

  XELOGAPU("XmaContext {}: Read Output: {} Write Output: {}", id(),
           data.output_buffer_read_offset, data.output_buffer_write_offset);

  StoreContextMerged(data, initial_data, context_ptr);
  return true;
}

void XmaContextNew::Enable() { set_is_enabled(true); }

void XmaContextNew::Clear() {
  std::lock_guard<xe_mutex> lock(lock_);

  auto context_ptr = memory()->TranslateVirtual(guest_ptr());
  XMA_CONTEXT_DATA data(context_ptr);
  ClearLocked(&data);
  data.Store(context_ptr);
}

void XmaContextNew::ClearLocked(XMA_CONTEXT_DATA* data) {
  XELOGAPU("XmaContext: reset context {}", id());

  data->input_buffer_0_valid = 0;
  data->input_buffer_1_valid = 0;
  data->output_buffer_valid = 0;

  data->input_buffer_read_offset = kBitsPerPacketHeader;
  data->output_buffer_read_offset = 0;
  data->output_buffer_write_offset = 0;

  current_frame_remaining_subframes_ = 0;
  loop_frame_output_limit_ = 0;
  loop_start_skip_pending_ = false;
  // A clear doesn't reset the FFmpeg context, which carries a trim field
  // over to the next sound's first frame, so the values it last reported
  // still tell a leftover.
  if (!cvars::xma_frame_trim_keep_counts) {
    prev_trim_start_ = 0;
    prev_trim_end_ = 0;
  }
  trim_deficit_blocks_ = 0;
  trim_carryover_samples_ = 0;
}

void XmaContextNew::Disable() { set_is_enabled(false); }

void XmaContextNew::Release() {
  // Lock it in case the decoder thread is working on it now.
  std::lock_guard<xe_mutex> lock(lock_);
  assert_true(is_allocated());

  set_is_allocated(false);
  auto context_ptr = memory()->TranslateVirtual(guest_ptr());
  std::memset(context_ptr, 0, sizeof(XMA_CONTEXT_DATA));  // Zero it.
}

int XmaContextNew::GetSampleRate(int id) {
  return kIdToSampleRate[std::min(id, 3)];
}

void XmaContextNew::SwapInputBuffer(XMA_CONTEXT_DATA* data) {
  // No more frames.
  XELOGAPU("XmaContext: SwapInputBuffer from buffer {} to {}",
           data->current_buffer, data->current_buffer ^ 1);
  if (data->current_buffer == 0) {
    data->input_buffer_0_valid = 0;
  } else {
    data->input_buffer_1_valid = 0;
  }
  data->current_buffer ^= 1;
  data->input_buffer_read_offset = kBitsPerPacketHeader;
}

void XmaContextNew::Consume(RingBuffer* XE_RESTRICT output_rb,
                            const XMA_CONTEXT_DATA* const XE_RESTRICT data) {
  if (!current_frame_remaining_subframes_) {
    return;
  }

  // Check if the loop end truncation limit has been reached.
  // Total subframes for this frame minus remaining gives how many have already
  // been consumed.  If that reaches the limit, discard the rest.
  if (loop_frame_output_limit_ > 0) {
    const uint8_t total_subframes = frame_total_blocks_;
    const uint8_t consumed =
        total_subframes - current_frame_remaining_subframes_;
    if (consumed >= loop_frame_output_limit_) {
      // Charge headroom as if the frame completed normally so the Work()
      // loop doesn't overestimate available output space.
      XELOGAPU(
          "XmaContext {}: Loop end truncation: discarding {} remaining "
          "subframes (limit {})",
          id(), current_frame_remaining_subframes_, loop_frame_output_limit_);
      remaining_subframe_blocks_in_output_buffer_ -=
          OutputHeadroom(*data);
      current_frame_remaining_subframes_ = 0;
      loop_frame_output_limit_ = 0;
      return;
    }
  }

  // Guard against subframe_decode_count == 0 which would cause zero progress
  // and an infinite loop in Work().  Treat 0 as 1 (minimum progress).
  const uint8_t effective_sdc =
      std::max(static_cast<uint32_t>(1), data->subframe_decode_count);
  int8_t subframes_to_write = std::min(
      (int8_t)current_frame_remaining_subframes_, (int8_t)effective_sdc);

  // Clamp to loop end limit if active.
  if (loop_frame_output_limit_ > 0) {
    const uint8_t total_subframes = frame_total_blocks_;
    const uint8_t consumed =
        total_subframes - current_frame_remaining_subframes_;
    const int8_t remaining_until_limit =
        (int8_t)(loop_frame_output_limit_ - consumed);
    if (subframes_to_write > remaining_until_limit) {
      subframes_to_write = remaining_until_limit;
    }
  }

  const int8_t raw_frame_read_offset =
      frame_total_blocks_ - current_frame_remaining_subframes_;

  output_rb->Write(
      raw_frame_.data() + (kOutputBytesPerBlock * raw_frame_read_offset),
      subframes_to_write * kOutputBytesPerBlock);

  // Reserve extra blocks as headroom when unk_skip_decode is set.
  // Only apply when the frame is fully consumed to avoid double-counting.
  const int8_t headroom =
      (current_frame_remaining_subframes_ - subframes_to_write == 0)
          ? OutputHeadroom(*data)
          : 0;

  remaining_subframe_blocks_in_output_buffer_ -= subframes_to_write + headroom;
  current_frame_remaining_subframes_ -= subframes_to_write;

  XELOGAPU("XmaContext {}: Consume: {} - {} - {} - {} - {}", id(),
           remaining_subframe_blocks_in_output_buffer_,
           data->output_buffer_write_offset, data->output_buffer_read_offset,
           output_rb->write_offset(), current_frame_remaining_subframes_);
}

void XmaContextNew::Decode(XMA_CONTEXT_DATA* data) {
  SCOPE_profile_cpu_f("apu");

  // No available data.
  if (!data->IsAnyInputBufferValid()) {
    XELOGAPU("XmaContext {}: Decode skipped - no valid input buffers", id());
    // data->error_status = 4;
    return;
  }

  if (current_frame_remaining_subframes_ > 0) {
    return;
  }

  if (!data->IsCurrentInputBufferValid()) {
    XELOGAPU("XmaContext {}: Current buffer {} invalid, swapping to other",
             id(), data->current_buffer);
    SwapInputBuffer(data);
    if (!data->IsCurrentInputBufferValid()) {
      XELOGAPU("XmaContext {}: Both buffers invalid after swap, aborting",
               id());
      return;
    }
  }

  uint8_t* current_input_buffer = GetCurrentInputBuffer(data);

  input_buffer_.fill(0);

  // Detect if we're about to decode the loop end frame (before
  // UpdateLoopStatus may reset the offset).
  const bool is_loop_end_frame =
      HasLoopEnd(data) && data->input_buffer_read_offset == data->loop_end;

  UpdateLoopStatus(data);

  if (!data->output_buffer_block_count) {
    XELOGE("XmaContext {}: Error - Received 0 for output_buffer_block_count!",
           id());
    return;
  }

  XELOGAPU(
      "Processing context {} (offset {}, buffer {}, ptr {:p}, output buffer "
      "{:08X}, output buffer count {})",
      id(), data->input_buffer_read_offset, data->current_buffer,
      static_cast<void*>(current_input_buffer), data->output_buffer_ptr,
      data->output_buffer_block_count);

  // Games like Dirt 2 can kick the decoder with read offset 0 (pointing into
  // the packet header) before filling in a valid offset. Clamp to the first
  // valid data position to avoid rejecting the packet entirely.
  if (data->input_buffer_read_offset < kBitsPerPacketHeader) {
    XELOGW(
        "XmaContext {}: Read offset {} is inside packet header, clamping to {}",
        id(), data->input_buffer_read_offset, kBitsPerPacketHeader);
    data->input_buffer_read_offset = kBitsPerPacketHeader;
  }

  const uint32_t current_input_size = GetCurrentInputBufferSize(data);
  const uint32_t current_input_packet_count =
      current_input_size / kBytesPerPacket;

  const int16_t packet_index =
      GetPacketNumber(current_input_size, data->input_buffer_read_offset);

  if (packet_index == -1) {
    XELOGE("XmaContext {}: Invalid packet index. Input read offset: {}", id(),
           data->input_buffer_read_offset);
    return;
  }

  uint8_t* packet = current_input_buffer + (packet_index * kBytesPerPacket);
  const uint32_t packet_first_frame_offset = xma::GetPacketFrameOffset(packet);
  uint32_t relative_offset = data->input_buffer_read_offset % kBitsPerPacket;

  // If the read offset is before the first frame in this packet we're in the
  // tail of a split frame from the previous packet.  We don't have the
  // beginning of that frame so skip ahead to the first complete frame.
  // This also guards against games that kick the decoder with an offset
  // pointing into the packet header (e.g. Dirt 2).
  if (relative_offset < packet_first_frame_offset) {
    XELOGAPU(
        "XmaContext {}: Skipping split frame tail in packet {} "
        "(offset {} -> first frame {})",
        id(), packet_index, relative_offset, packet_first_frame_offset);
    data->input_buffer_read_offset =
        (packet_index * kBitsPerPacket) + packet_first_frame_offset;
    relative_offset = packet_first_frame_offset;
  }
  const uint8_t skip_count = xma::GetPacketSkipCount(packet);

  // Full packet skip — no new frames begin in this packet (XMA2: 0xFF,
  // XMA1: lower 8 bits of 0x7FF also reads as 0xFF).  Advance to the
  // next sequential packet instead of trying to parse frames.
  if (skip_count == 0xFF) {
    XELOGAPU("XmaContext {}: Full packet skip (0xFF) at packet {}/{}", id(),
             packet_index, current_input_packet_count);
    const uint32_t next_packet_index_skip = packet_index + 1;
    uint32_t next_input_offset = GetNextPacketReadOffset(
        data, next_packet_index_skip, current_input_packet_count);
    if (next_packet_index_skip >= current_input_packet_count ||
        next_input_offset == kBitsPerPacketHeader) {
      SwapInputBuffer(data);
    }
    data->input_buffer_read_offset = next_input_offset;
    return;
  }

  kPacketInfo packet_info = GetPacketInfo(packet, relative_offset);
  const uint32_t packet_to_skip = skip_count + 1;
  const uint32_t next_packet_index = packet_index + packet_to_skip;

  // Frame header split across packet boundary — combine packets to read
  // the full 15-bit header and resolve the real frame size.
  if (packet_info.current_frame_size_ == 0) {
    XELOGAPU(
        "XmaContext {}: Split frame header at packet {} boundary, "
        "combining with next packet {}",
        id(), packet_index, next_packet_index);
    const uint8_t* next_packet =
        GetNextPacket(data, next_packet_index, current_input_packet_count);
    if (!next_packet) {
      // Next buffer not available yet.  We can't resolve the split header
      // without it, so consume (swap) the current buffer and move on.
      XELOGAPU(
          "XmaContext {}: Split frame header at packet {}, next buffer "
          "unavailable — swapping input buffer",
          id(), packet_index);
      SwapInputBuffer(data);
      return;
    }
    std::memcpy(input_buffer_.data(), packet + kBytesPerPacketHeader,
                kBytesPerPacketData);
    std::memcpy(input_buffer_.data() + kBytesPerPacketData,
                next_packet + kBytesPerPacketHeader, kBytesPerPacketData);

    BitStream combined(input_buffer_.data(),
                       (kBitsPerPacket - kBitsPerPacketHeader) * 2);
    combined.SetOffset(relative_offset - kBitsPerPacketHeader);

    uint64_t frame_size = combined.Peek(kBitsPerFrameHeader);
    if (frame_size == xma::kMaxFrameLength) {
      XELOGW(
          "XmaContext {}: Split header resolved to kMaxFrameLength (0x7FFF), "
          "setting error_status=4",
          id());
      // Matching split-body error handling below; correct error code unknown.
      data->error_status = 4;
      return;
    }
    packet_info.current_frame_size_ = (uint32_t)frame_size;
  }

  BitStream stream =
      BitStream(current_input_buffer, (packet_index + 1) * kBitsPerPacket);
  stream.SetOffset(data->input_buffer_read_offset);

  const uint64_t bits_to_copy = GetAmountOfBitsToRead(
      (uint32_t)stream.BitsRemaining(), packet_info.current_frame_size_);

  if (bits_to_copy == 0) {
    XELOGE("XmaContext {}: There is no bits to copy!", id());
    SwapInputBuffer(data);
    return;
  }

  if (packet_info.isLastFrameInPacket()) {
    // Frame is a splitted frame
    if (stream.BitsRemaining() < packet_info.current_frame_size_) {
      const uint8_t* next_packet =
          GetNextPacket(data, next_packet_index, current_input_packet_count);

      if (!next_packet) {
        // Error path
        // Decoder probably should return error here
        // Not sure what error code should be returned
        data->error_status = 4;
        return;
      }
      // Copy next packet to buffer
      std::memcpy(input_buffer_.data() + kBytesPerPacketData,
                  next_packet + kBytesPerPacketHeader, kBytesPerPacketData);
    }
  }

  // Copy current packet to buffer
  std::memcpy(input_buffer_.data(), packet + kBytesPerPacketHeader,
              kBytesPerPacketData);

  stream = BitStream(input_buffer_.data(),
                     (kBitsPerPacket - kBitsPerPacketHeader) * 2);
  stream.SetOffset(relative_offset - kBitsPerPacketHeader);

  xma_frame_.fill(0);

  XELOGAPU(
      "XmaContext {}: Reading Frame {}/{} (size: {}) From Packet "
      "{}/{}",
      id(), (int32_t)packet_info.current_frame_, packet_info.frame_count_,
      packet_info.current_frame_size_, packet_index,
      current_input_packet_count);

  const uint32_t padding_start = static_cast<uint8_t>(
      stream.Copy(xma_frame_.data() + 1, packet_info.current_frame_size_));

  raw_frame_.fill(0);

  if (PrepareDecoder(data->sample_rate, bool(data->is_stereo)) > 0 &&
      cvars::xma_frame_trim_keep_counts) {
    // A new codec context starts with no trim fields to carry over.
    prev_trim_start_ = 0;
    prev_trim_end_ = 0;
    trim_carryover_samples_ = 0;
  }
  PreparePacket(packet_info.current_frame_size_, padding_start);
  if (DecodePacket(av_context_, av_packet_, av_frame_)) {
    ConvertFrame(reinterpret_cast<const uint8_t**>(&av_frame_->data),
                 bool(data->is_stereo), raw_frame_.data());
    current_frame_remaining_subframes_ = 4 << data->is_stereo;
    frame_total_blocks_ = current_frame_remaining_subframes_;

    // Loop end: limit output to subframes 0..loop_subframe_end.
    if (is_loop_end_frame) {
      loop_frame_output_limit_ = (data->loop_subframe_end + 1)
                                 << data->is_stereo;
      XELOGAPU(
          "XmaContext {}: Loop end frame - limiting output to {} subframes "
          "(loop_subframe_end={})",
          id(), loop_frame_output_limit_, data->loop_subframe_end);
    } else {
      loop_frame_output_limit_ = 0;
    }

    // Loop start: skip leading subframes per loop_subframe_skip.
    // Reducing remaining shifts the read offset forward in Consume().
    const bool loop_start_frame = loop_start_skip_pending_;
    if (loop_start_skip_pending_) {
      const uint8_t skip = data->loop_subframe_skip << data->is_stereo;
      if (skip < current_frame_remaining_subframes_) {
        XELOGAPU(
            "XmaContext {}: Loop start - skipping {} leading subframes "
            "(loop_subframe_skip={})",
            id(), skip, data->loop_subframe_skip);
        current_frame_remaining_subframes_ -= skip;
      }
      loop_start_skip_pending_ = false;
    }

    if (cvars::xma_frame_trim) {
      // A loop end frame jumps back to the loop start.
      const bool more_follows =
          is_loop_end_frame ||
          MoreFramesFollow(data, current_input_buffer, packet_info,
                           next_packet_index, current_input_packet_count);
      ApplyFrameTrim(data, loop_start_frame, is_loop_end_frame, more_follows);
      if (cvars::xma_frame_trim_keep_counts && !more_follows &&
          trim_deficit_blocks_) {
        // The sound's last frame: the blocks the trims left out follow it
        // as silence, so the title gets the console's count.
        const uint32_t pad = std::min(trim_deficit_blocks_,
                                      kRawFrameBlocks - frame_total_blocks_);
        XELOGAPU("XmaContext {}: {} blocks of silence after the last frame",
                 id(), pad);
        std::memset(raw_frame_.data() +
                        size_t(frame_total_blocks_) * kOutputBytesPerBlock,
                    0, size_t(pad) * kOutputBytesPerBlock);
        frame_total_blocks_ += uint8_t(pad);
        current_frame_remaining_subframes_ += uint8_t(pad);
        trim_deficit_blocks_ -= pad;
      }
    }

    // DWORD1 bits 24-26 name the subframe of this frame to start from: the
    // console writes nothing before it. A title that counts a sound's samples
    // exactly reads that many too many otherwise (GTA V's streamed speech
    // starts its chunks 3 subframes in, read the surplus from the next queued
    // sound before locking it, and spun forever on its empty copy).
    if (cvars::xma_decode_subframe && data->decode_subframe) {
      const uint8_t skip = data->decode_subframe << data->is_stereo;
      XELOGAPU("XmaContext {}: Starting {} subframes into the frame", id(),
               data->decode_subframe);
      current_frame_remaining_subframes_ -=
          std::min(skip, current_frame_remaining_subframes_);
      data->decode_subframe = 0;
    }
  }

  // Compute where to go next.
  if (!packet_info.isLastFrameInPacket()) {
    const uint32_t next_frame_offset =
        (data->input_buffer_read_offset + bits_to_copy) % kBitsPerPacket;

    XELOGAPU("XmaContext {}: Index: {}/{} - Next frame offset: {}", id(),
             (int32_t)packet_info.current_frame_, packet_info.frame_count_,
             next_frame_offset);

    data->input_buffer_read_offset =
        (packet_index * kBitsPerPacket) + next_frame_offset;
    return;
  }

  const uint8_t* next_packet =
      GetNextPacket(data, next_packet_index, current_input_packet_count);

  if (!next_packet) {
    XELOGAPU(
        "XmaContext {}: Last frame in packet {}, next packet {} unavailable "
        "(end of buffer)",
        id(), packet_index, next_packet_index);
  }

  uint32_t next_input_offset = GetNextPacketReadOffset(
      data, next_packet_index, current_input_packet_count);

  if (next_packet_index >= current_input_packet_count ||
      next_input_offset == kBitsPerPacketHeader) {
    SwapInputBuffer(data);
  }

  if (next_input_offset == kBitsPerPacketHeader) {
    // We're at start of next buffer
    // If it have any frame in this packet decoder should go to first frame in
    // packet If it doesn't have any frame then it should immediatelly go to
    // next packet
    if (data->IsAnyInputBufferValid()) {
      next_input_offset = xma::GetPacketFrameOffset(
          memory()->TranslatePhysical(data->GetCurrentInputBufferAddress()));

      if (next_input_offset > kMaxFrameSizeinBits) {
        XELOGAPU(
            "XmaContext {}: Next buffer contains no frames in packet! Frame "
            "offset: {}",
            id(), next_input_offset);
        SwapInputBuffer(data);
        return;
      }
      XELOGAPU("XmaContext {}: Next buffer first frame starts at: {}", id(),
               next_input_offset);
    }
  }
  data->input_buffer_read_offset = next_input_offset;
  return;
}

//  Frame & Packet searching methods

bool XmaContextNew::MoreFramesFollow(const XMA_CONTEXT_DATA* data,
                                     const uint8_t* input_buffer,
                                     const kPacketInfo& packet_info,
                                     uint32_t next_packet_index,
                                     uint32_t packet_count) const {
  if (!packet_info.isLastFrameInPacket() ||
      data->IsInputBufferValid(data->current_buffer ^ 1)) {
    return true;
  }
  // A frame starts in a later packet of this buffer (the packet a split frame
  // ends in counts only the frames that start after it).
  for (uint32_t i = next_packet_index; i < packet_count; ++i) {
    if (xma::GetPacketFrameCount(input_buffer + i * kBytesPerPacket)) {
      return true;
    }
  }
  return false;
}

void XmaContextNew::ApplyFrameTrim(const XMA_CONTEXT_DATA* data,
                                   bool loop_start_frame, bool loop_end_frame,
                                   bool more_follows) {
  // The frame header's trim fields: the encoder delay before a sound's first
  // sample (512 on every first frame seen) and the padding after its last. The
  // xmaframes decoder reports them as skip-samples side data. FFmpeg keeps a
  // field from the frame before when a header sets only the other one, and a
  // sound's last frame is followed directly by the next sound's first when a
  // title queues a buffer again, so a field repeating the previous frame's
  // value is that leftover.
  uint32_t trim_start = 0;
  uint32_t trim_end = 0;
  const AVFrameSideData* side_data =
      av_frame_get_side_data(av_frame_, AV_FRAME_DATA_SKIP_SAMPLES);
  if (!side_data || side_data->size < 8) {
    prev_trim_start_ = 0;
    prev_trim_end_ = 0;
  } else {
    trim_start = AV_RL32(side_data->data);
    trim_end = AV_RL32(side_data->data + 4);
    const uint32_t reported_start = trim_start;
    const uint32_t reported_end = trim_end;
    if (trim_start && trim_start == prev_trim_start_) {
      trim_start = 0;
    }
    if (trim_end && trim_end == prev_trim_end_) {
      trim_end = 0;
    }
    prev_trim_start_ = reported_start;
    prev_trim_end_ = reported_end;
  }

  if (cvars::xma_frame_trim_keep_counts) {
    // The console writes every subframe of every frame, and titles count
    // them: Crash: Mind over Mutant plays its boot sounds one after another
    // and starts the next only when the last has handed over all its
    // blocks, and held its logos for 100 s when a trim left it 4 short. So
    // the blocks trimmed here are owed (trim_deficit_blocks_) and come back
    // as silence after the sound's last frame, whose own padding is left in
    // place (dropping it would only add to the silence). A loop end frame
    // ends where the loop says.
    if (!more_follows || loop_end_frame) {
      trim_end = 0;
    }
    // A trimmed frame also writes fewer blocks than the title's ring and
    // reads are sized for. A pass needs subframe_decode_count free blocks
    // (plus headroom) and a title that reads its ring in halves waits for
    // half of it, so in a ring under two passes a short frame can leave it
    // below its half with no room for the next pass: The Darkness's mono
    // contexts (8-block ring, subframe_decode_count 8) wrote 1 block, the
    // game waited for 4 and the decoder for 8 free, and the opening stayed
    // white. OutRun's rings hold three passes.
    const uint32_t pass_blocks =
        std::max(uint32_t(1), uint32_t(data->subframe_decode_count)) +
        OutputHeadroom(*data);
    if (2 * pass_blocks > data->output_buffer_block_count) {
      trim_carryover_samples_ = 0;
      return;
    }
  }

  // Where the sound sits in this decoder's output: its first sample comes
  // one subframe before trim_start (sample 384 of the first frame for the
  // usual 512, on every OutRun sound measured) and its last trim_end before
  // the end of the last frame. A title that gives a start subframe has placed
  // the start itself, and so has a loop jump with its own subframe skip.
  constexpr uint32_t kSubframes = kSamplesPerFrame / kSamplesPerSubframe;
  const bool start_placed =
      loop_start_frame ||
      (cvars::xma_decode_subframe && data->decode_subframe != 0);

  if (cvars::xma_frame_trim_sample_accurate) {
    const bool is_stereo = bool(data->is_stereo);
    if (start_placed || loop_end_frame || trim_carryover_stereo_ != is_stereo) {
      trim_carryover_samples_ = 0;
    }
    const uint32_t lead_samples =
        (start_placed || trim_start <= kSamplesPerSubframe)
            ? 0u
            : std::min(trim_start - kSamplesPerSubframe, kSamplesPerFrame);
    const uint32_t tail_samples =
        loop_end_frame ? 0u
                       : std::min(trim_end, kSamplesPerFrame - lead_samples);
    if (!lead_samples && !tail_samples && !trim_carryover_samples_) {
      return;
    }
    const uint32_t bps = 2u << data->is_stereo;
    const uint32_t valid_samples =
        kSamplesPerFrame - lead_samples - tail_samples;
    const uint32_t carry = trim_carryover_samples_;
    const uint32_t total = carry + valid_samples;
    uint8_t combined[(kSamplesPerFrame + kSamplesPerSubframe) * 4];
    if (carry) {
      std::memcpy(combined, trim_carryover_.data(), size_t(carry) * bps);
    }
    if (valid_samples) {
      std::memcpy(combined + size_t(carry) * bps,
                  raw_frame_.data() + size_t(lead_samples) * bps,
                  size_t(valid_samples) * bps);
    }
    uint32_t emit_subframes = total / kSamplesPerSubframe;
    uint32_t new_carry = total % kSamplesPerSubframe;
    if (!more_follows && new_carry) {
      std::memset(combined + size_t(total) * bps, 0,
                  size_t(kSamplesPerSubframe - new_carry) * bps);
      ++emit_subframes;
      new_carry = 0;
    }
    const uint32_t emit_samples = emit_subframes * kSamplesPerSubframe;
    if (emit_samples) {
      std::memcpy(raw_frame_.data(), combined, size_t(emit_samples) * bps);
    }
    if (new_carry) {
      std::memcpy(trim_carryover_.data(),
                  combined + size_t(emit_samples) * bps,
                  size_t(new_carry) * bps);
    }
    trim_carryover_samples_ = new_carry;
    trim_carryover_stereo_ = is_stereo;
    const uint8_t full_blocks = uint8_t(kSubframes << data->is_stereo);
    const uint8_t emitted_blocks = uint8_t(emit_subframes << data->is_stereo);
    if (full_blocks > emitted_blocks) {
      trim_deficit_blocks_ += uint32_t(full_blocks - emitted_blocks);
    } else if (emitted_blocks > full_blocks) {
      const uint32_t excess = uint32_t(emitted_blocks - full_blocks);
      trim_deficit_blocks_ =
          trim_deficit_blocks_ > excess ? trim_deficit_blocks_ - excess : 0;
    }
    XELOGAPU(
        "XmaContext {}: Sample trim {} {}: lead {} tail {} carry {}->{} "
        "emit {} blocks",
        id(), trim_start, trim_end, lead_samples, tail_samples, carry,
        new_carry, emitted_blocks);
    frame_total_blocks_ = emitted_blocks;
    current_frame_remaining_subframes_ = emitted_blocks;
    return;
  }

  const uint32_t lead =
      (start_placed || trim_start <= kSamplesPerSubframe)
          ? 0
          : std::min((trim_start - kSamplesPerSubframe) / kSamplesPerSubframe,
                     kSubframes);
  const uint32_t tail =
      std::min((trim_end + kSamplesPerSubframe / 2) / kSamplesPerSubframe,
               kSubframes - lead);
  if (!lead && !tail) {
    return;
  }
  trim_deficit_blocks_ += (lead + tail) << data->is_stereo;
  XELOGAPU("XmaContext {}: Frame trim {} {}: {} leading, {} trailing subframes",
           id(), trim_start, trim_end, lead, tail);
  if (tail) {
    // Counted from the frame's first subframe, like the loop end limit, so
    // it holds with the leading subframes skipped too.
    const uint8_t limit = uint8_t((kSubframes - tail) << data->is_stereo);
    loop_frame_output_limit_ = loop_frame_output_limit_
                                   ? std::min(loop_frame_output_limit_, limit)
                                   : limit;
    if (!limit) {
      current_frame_remaining_subframes_ = 0;
    }
  }
  current_frame_remaining_subframes_ -= std::min(
      uint8_t(lead << data->is_stereo), current_frame_remaining_subframes_);
}

bool XmaContextNew::HasLoopEnd(const XMA_CONTEXT_DATA* data) {
  return data->loop_count > 0 && data->loop_end >= kBitsPerPacketHeader;
}

void XmaContextNew::UpdateLoopStatus(XMA_CONTEXT_DATA* data) {
  if (!HasLoopEnd(data)) {
    return;
  }

  const uint32_t loop_start = std::max(kBitsPerPacketHeader, data->loop_start);

  XELOGAPU("XmaContext {}: Looped Data: {} < {} (Start: {}) Remaining: {}",
           id(), data->input_buffer_read_offset, data->loop_end,
           data->loop_start, data->loop_count);

  if (data->input_buffer_read_offset != data->loop_end) {
    return;
  }

  data->input_buffer_read_offset = loop_start;
  loop_start_skip_pending_ = true;

  if (data->loop_count != 255) {
    data->loop_count--;
  }
}

kPacketHandle XmaContextNew::GetPacketHandle(
    XMA_CONTEXT_DATA* data, uint32_t buffer_index, uint32_t packet_index,
    uint32_t current_input_packet_count) {
  kPacketHandle result{};
  bool is_packet_in_next_buffer = packet_index >= current_input_packet_count;
  if (is_packet_in_next_buffer) {
    buffer_index = buffer_index ^ 1;
    packet_index = packet_index - current_input_packet_count;
  }

  if (!data->IsInputBufferValid(buffer_index)) {
    return result;
  }

  const uint32_t next_buffer_address =
      data->GetInputBufferAddress(buffer_index);
  if (!next_buffer_address) {
    // This should never occur but there is always a chance
    XELOGE(
        "XmaContext {}: the packet is expected to be in the {} buffer, "
        "but the buffer marked valid is null pointer!",
        id(), is_packet_in_next_buffer ? "next" : "current");
    return result;
  }

  const uint32_t next_buffer_packet_count =
      data->GetInputBufferPacketCount(buffer_index);
  if (packet_index >= next_buffer_packet_count) {
    XELOGE(
        "XmaContext {}: the packet is expected to be in the {} buffer, "
        "but the buffer is too short to contain this packet!",
        id(), is_packet_in_next_buffer ? "next" : "current");
    return result;
  }

  result.buffer_index_ = buffer_index;
  result.packet_index_ = packet_index;
  result.is_valid_ = true;
  return result;
}

const uint8_t* XmaContextNew::GetNextPacket(
    XMA_CONTEXT_DATA* data, uint32_t next_packet_index,
    uint32_t current_input_packet_count) {
  kPacketHandle packet_handle =
      GetPacketHandle(data, data->current_buffer, next_packet_index,
                      current_input_packet_count);
  if (!packet_handle.is_valid_) {
    return nullptr;
  }

  const uint32_t next_buffer_address =
      data->GetInputBufferAddress(packet_handle.buffer_index_);
  return memory()->TranslatePhysical(next_buffer_address) +
         packet_handle.packet_index_ * kBytesPerPacket;
}

const uint32_t XmaContextNew::GetNextPacketReadOffset(
    uint8_t* buffer, uint32_t next_packet_index,
    uint32_t current_input_packet_count) {
  // Scan forward for the next packet that contains a new frame.
  while (next_packet_index < current_input_packet_count) {
    uint8_t* next_packet = buffer + (next_packet_index * kBytesPerPacket);
    const uint32_t packet_frame_offset = xma::GetPacketFrameOffset(next_packet);

    if (packet_frame_offset <= kMaxFrameSizeinBits) {
      const uint32_t new_input_buffer_offset =
          (next_packet_index * kBitsPerPacket) + packet_frame_offset;

      XELOGAPU("XmaContext {}: new offset: {} packet_offset: {} packet: {}/{}",
               id(), new_input_buffer_offset, packet_frame_offset,
               next_packet_index, current_input_packet_count);
      return new_input_buffer_offset;
    }

    // No frame *starts* in this packet, it is entirely the continuation of
    // a frame split across the packet boundary.  Follow this packet's own
    // skip count to the next packet of the same sub-stream.
    const uint8_t next_skip = xma::GetPacketSkipCount(next_packet);
    if (next_skip == 0xFF) {
      break;
    }
    next_packet_index += next_skip + 1;
  }

  return kBitsPerPacketHeader;
}

const uint32_t XmaContextNew::GetNextPacketReadOffset(
    XMA_CONTEXT_DATA* data, uint32_t next_packet_index,
    uint32_t current_input_packet_count) {
  kPacketHandle packet_handle =
      GetPacketHandle(data, data->current_buffer, next_packet_index,
                      current_input_packet_count);
  if (!packet_handle.is_valid_) {
    return kBitsPerPacketHeader;
  }

  const uint32_t next_buffer_address =
      data->GetInputBufferAddress(packet_handle.buffer_index_);
  return GetNextPacketReadOffset(
      memory()->TranslatePhysical(next_buffer_address),
      packet_handle.packet_index_,
      data->GetInputBufferPacketCount(packet_handle.buffer_index_));
}

const uint32_t XmaContextNew::GetAmountOfBitsToRead(
    const uint32_t remaining_stream_bits, const uint32_t frame_size) {
  return std::min(remaining_stream_bits, frame_size);
}

uint32_t XmaContextNew::GetCurrentInputBufferSize(XMA_CONTEXT_DATA* data) {
  return data->GetCurrentInputBufferPacketCount() * kBytesPerPacket;
}

uint8_t* XmaContextNew::GetCurrentInputBuffer(XMA_CONTEXT_DATA* data) {
  return memory()->TranslatePhysical(data->GetCurrentInputBufferAddress());
}

const kPacketInfo XmaContextNew::GetPacketInfo(uint8_t* packet,
                                               uint32_t frame_offset) {
  kPacketInfo packet_info = {};

  const uint32_t first_frame_offset = xma::GetPacketFrameOffset(packet);
  BitStream stream(packet, kBitsPerPacket);
  stream.SetOffset(first_frame_offset);

  // Handling of splitted frame
  if (frame_offset < first_frame_offset) {
    packet_info.current_frame_ = 0;
    packet_info.current_frame_size_ = first_frame_offset - frame_offset;
  }

  while (true) {
    if (stream.BitsRemaining() < kBitsPerFrameHeader) {
      // This frame's 15-bit header runs into the next packet, so its size
      // isn't readable yet. Count it anyway, or the caller takes the previous
      // frame for the packet's last and skips straight past this one. Size 0
      // sends it to the split-header path.
      if (stream.BitsRemaining() > 0) {
        if (stream.offset_bits() == frame_offset) {
          packet_info.current_frame_ = packet_info.frame_count_;
          packet_info.current_frame_size_ = 0;
        }
        packet_info.frame_count_++;
      }
      break;
    }

    const uint64_t frame_size = stream.Peek(kBitsPerFrameHeader);
    if (frame_size == 0 || frame_size == xma::kMaxFrameLength) {
      break;
    }

    if (stream.offset_bits() == frame_offset) {
      packet_info.current_frame_ = packet_info.frame_count_;
      packet_info.current_frame_size_ = (uint32_t)frame_size;
    }

    packet_info.frame_count_++;

    if (frame_size > stream.BitsRemaining()) {
      // Last frame.
      break;
    }

    stream.Advance(frame_size - 1);

    // Read the trailing bit to see if frames follow
    if (stream.Read(1) == 0) {
      break;
    }
  }

  if (xma::IsPacketXma2Type(packet)) {
    const uint8_t xma2_frame_count = xma::GetPacketFrameCount(packet);
    if (xma2_frame_count > packet_info.frame_count_) {
      // Frame header split across packet boundary — scanner couldn't
      // peek the full 15-bit header. Trust the XMA2 header count.
      if (packet_info.current_frame_size_ == 0) {
        // Current frame is the split-header frame
        packet_info.current_frame_ = packet_info.frame_count_;
      }
      packet_info.frame_count_ = xma2_frame_count;
    } else if (xma2_frame_count != packet_info.frame_count_) {
      XELOGE(
          "XmaContext {}: XMA2 packet header defines different amount of "
          "frames than internally found! (Header: {} Found: {})",
          id(), xma2_frame_count, packet_info.frame_count_);
    }
  }
  return packet_info;
}

int16_t XmaContextNew::GetPacketNumber(size_t size, size_t bit_offset) {
  if (bit_offset < kBitsPerPacketHeader) {
    assert_always();
    return -1;
  }

  if (bit_offset >= (size << 3)) {
    assert_always();
    return -1;
  }

  size_t byte_offset = bit_offset >> 3;
  size_t packet_number = byte_offset / kBytesPerPacket;

  return (int16_t)packet_number;
}

int XmaContextNew::PrepareDecoder(int sample_rate, bool is_two_channel) {
  sample_rate = GetSampleRate(sample_rate);

  // Re-initialize the context with new sample rate and channels.
  uint32_t channels = is_two_channel ? 2 : 1;
  if (!av_packet_->buf) {
    av_packet_->buf = av_buffer_alloc(128 * 1024);
  }
  if (!av_context_ || av_context_->sample_rate != sample_rate ||
      av_context_->ch_layout.nb_channels != (int)channels) {
    XELOGAPU("XmaContext {}: Codec reinit: rate {} -> {}, channels {} -> {}",
             id(), av_context_ ? av_context_->sample_rate : 0, sample_rate,
             av_context_ ? av_context_->ch_layout.nb_channels : 0, channels);
    // We have to recreate the codec context so it'll realloc whatever data it
    // needs.
    if (av_context_) {
      avcodec_free_context(&av_context_);
    }
    av_context_ = avcodec_alloc_context3(av_codec_);
    if (!av_context_) {
      XELOGE("XmaContext {}: Couldn't allocate context", id());
      return -1;
    }

    av_context_->sample_rate = sample_rate;
    av_channel_layout_default(&av_context_->ch_layout, channels);
    av_context_->flags2 |= AV_CODEC_FLAG2_SKIP_MANUAL;

    if (avcodec_open2(av_context_, av_codec_, NULL) < 0) {
      XELOGE("XmaContext: Failed to reopen FFmpeg context");
      return -1;
    }
    return 1;
  }
  return 0;
}

void XmaContextNew::PreparePacket(const uint32_t frame_size,
                                  const uint32_t frame_padding) {
  av_packet_->data = xma_frame_.data();
  av_packet_->size =
      static_cast<int>(1 + ((frame_padding + frame_size) / 8) +
                       (((frame_padding + frame_size) % 8) ? 1 : 0));

  auto padding_end = av_packet_->size * 8 - (8 + frame_padding + frame_size);
  assert_true(padding_end < 8);
  xma_frame_[0] = ((frame_padding & 7) << 5) | ((padding_end & 7) << 2);
}

bool XmaContextNew::DecodePacket(AVCodecContext* av_context,
                                 const AVPacket* av_packet, AVFrame* av_frame) {
  if (!av_context) {
    // PrepareDecoder could not allocate or open the codec.
    return false;
  }
  auto ret = avcodec_send_packet(av_context, av_packet);
  if (ret < 0) {
    char errbuf[AV_ERROR_MAX_STRING_SIZE];
    av_strerror(ret, errbuf, sizeof(errbuf));
    XELOGE("XmaContext {}: Error sending packet for decoding: {} ({})", id(),
           errbuf, ret);
    return false;
  }
  ret = avcodec_receive_frame(av_context, av_frame);

  if (ret == AVERROR(EAGAIN)) {
    // Codec needs more input before producing output (e.g. first frame warmup).
    return false;
  }
  if (ret < 0) {
    char errbuf[AV_ERROR_MAX_STRING_SIZE];
    av_strerror(ret, errbuf, sizeof(errbuf));
    XELOGE("XmaContext {}: Error during decoding: {} ({})", id(), errbuf, ret);
    return false;
  }
  return true;
}

void XmaContextNew::StoreContextMerged(const XMA_CONTEXT_DATA& data,
                                       const XMA_CONTEXT_DATA& initial_data,
                                       uint8_t* context_ptr) {
  XMA_CONTEXT_DATA fresh(context_ptr);

  // DWORD 0: decoder owns loop_count, output_buffer_write_offset.
  // Only clear valid flags the decoder actually consumed (was 1, now 0).
  fresh.loop_count = data.loop_count;
  fresh.output_buffer_write_offset = data.output_buffer_write_offset;
  if (initial_data.input_buffer_0_valid && !data.input_buffer_0_valid) {
    fresh.input_buffer_0_valid = 0;
  }
  if (initial_data.input_buffer_1_valid && !data.input_buffer_1_valid) {
    fresh.input_buffer_1_valid = 0;
  }

  // DWORD 1: decoder conditionally clears output_buffer_valid, and
  // decode_subframe once it has started there.
  if (initial_data.output_buffer_valid && !data.output_buffer_valid) {
    fresh.output_buffer_valid = 0;
  }
  if (initial_data.decode_subframe && !data.decode_subframe) {
    fresh.decode_subframe = 0;
  }

  // DWORD 2: decoder owns input_buffer_read_offset, error_status
  fresh.input_buffer_read_offset = data.input_buffer_read_offset;
  fresh.error_status = data.error_status;

  // DWORD 4: decoder owns current_buffer
  fresh.current_buffer = data.current_buffer;

  // DWORD 9: decoder owns output_buffer_read_offset (reset by ClearLocked)
  fresh.output_buffer_read_offset = data.output_buffer_read_offset;

  fresh.Store(context_ptr);
}

}  // namespace apu
}  // namespace xe
