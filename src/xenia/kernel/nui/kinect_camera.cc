/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/nui/kinect_camera.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <thread>
#include <vector>

#include "xenia/base/cvar.h"
#include "xenia/base/filesystem.h"
#include "xenia/base/logging.h"
#include "xenia/base/platform.h"
#include "xenia/base/string.h"
#include "xenia/kernel/nui/kinect_microphones.h"

#if XE_PLATFORM_MAC
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

#include "third_party/libusb/libusb/libusb.h"
#endif

DEFINE_bool(kinect_mirror, false,
            "Flip the Kinect's depth and color left to right. Titles' trackers "
            "take the sensor's own orientation: flipped, a left arm reads as a "
            "right one.",
            "Kernel");

DEFINE_path(kinect_timing_log, "",
            "For measuring the Kinect's delay: write when each frame passes "
            "each stage on its way to a title to this CSV file.",
            "Kernel");

DEFINE_path(kinect_playback_path, "",
            "Play a recording made with kinect_record_path to Kinect titles, "
            "over and over, instead of streaming from a Kinect.",
            "Kernel");

namespace xe {
namespace kernel {
namespace nui {

// Each frame of a recording: a header, then the frame as the sensor sent it.
struct KinectRecordingFrame {
  uint32_t stream;   // KinectRecorder::Stream.
  uint32_t time_ms;  // Since the recording started.
  uint32_t size;
};

void LogKinectTiming(const char* event, double value) {
  if (cvars::kinect_timing_log.empty()) {
    return;
  }
  static std::mutex mutex;
  static FILE* file = nullptr;
  static bool failed = false;
  static std::chrono::steady_clock::time_point start;
  const auto now = std::chrono::steady_clock::now();
  std::lock_guard<std::mutex> lock(mutex);
  if (!file) {
    if (failed) {
      return;
    }
    file = xe::filesystem::OpenFile(cvars::kinect_timing_log, "w");
    if (!file) {
      failed = true;
      XELOGW("Kinect: can't write the timing log {}",
             xe::path_to_utf8(cvars::kinect_timing_log));
      return;
    }
    // A line at a time, so quitting loses none.
    std::setvbuf(file, nullptr, _IOLBF, 1 << 16);
    std::fputs("ms,event,value\n", file);
    start = now;
  }
  std::fprintf(file, "%.2f,%s,%g\n",
               std::chrono::duration<double, std::milli>(now - start).count(),
               event, value);
}

KinectRecorder::KinectRecorder(const std::filesystem::path& path) {
  file_ = xe::filesystem::OpenFile(path, "wb");
  if (file_) {
    XELOGI("Kinect: recording to {}", xe::path_to_utf8(path));
  } else {
    XELOGW("Kinect: can't record to {}", xe::path_to_utf8(path));
  }
  start_ = std::chrono::steady_clock::now();
}

KinectRecorder::~KinectRecorder() {
  if (file_) {
    fclose(file_);
  }
}

void KinectRecorder::AddFrame(Stream stream, const uint8_t* data, size_t size) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!file_) {
    return;
  }
  KinectRecordingFrame header;
  header.stream = uint32_t(stream);
  header.time_ms =
      uint32_t(std::chrono::duration_cast<std::chrono::milliseconds>(
                   std::chrono::steady_clock::now() - start_)
                   .count());
  header.size = uint32_t(size);
  fwrite(&header, sizeof(header), 1, file_);
  fwrite(data, 1, size, file_);
}

namespace {

// Plays a recording back, at the pace it was made, looping at its end.
class KinectCameraPlayback : public KinectCamera {
 public:
  ~KinectCameraPlayback() override {
    Stop();
    if (file_) {
      fclose(file_);
    }
  }

  bool Initialize(const std::filesystem::path& path) {
    file_ = xe::filesystem::OpenFile(path, "rb");
    if (!file_) {
      XELOGW("Kinect: can't open the recording {}", xe::path_to_utf8(path));
      return false;
    }
    XELOGI("Kinect: playing the recording {}", xe::path_to_utf8(path));
    return true;
  }

  bool Start(FrameCallback depth_callback,
             FrameCallback color_callback) override {
    if (running_) {
      return true;
    }
    depth_callback_ = std::move(depth_callback);
    color_callback_ = std::move(color_callback);
    running_ = true;
    thread_ = std::thread([this]() { PlayerMain(); });
    return true;
  }

  bool IsColorStreaming() const override { return bool(color_callback_); }
  bool IsColorRegistered() const override { return color_registered_; }
  bool NeedsSimulatedMotor() const override { return true; }

  void Stop() override {
    if (!running_.exchange(false)) {
      return;
    }
    if (thread_.joinable()) {
      thread_.join();
    }
  }

 private:
  void PlayerMain() {
    using clock = std::chrono::steady_clock;
    std::vector<uint8_t> frame;
    auto loop_start = clock::now();
    while (running_) {
      KinectRecordingFrame header;
      if (fread(&header, sizeof(header), 1, file_) != 1 ||
          header.size > 4 * 1024 * 1024) {
        if (std::ftell(file_) <= long(sizeof(header))) {
          XELOGW("Kinect: the recording has no frames");
          return;
        }
        std::fseek(file_, 0, SEEK_SET);
        loop_start = clock::now();
        continue;
      }
      frame.resize(header.size);
      if (fread(frame.data(), 1, frame.size(), file_) != frame.size()) {
        std::fseek(file_, 0, SEEK_SET);
        loop_start = clock::now();
        continue;
      }
      const auto due = loop_start + std::chrono::milliseconds(header.time_ms);
      while (running_ && clock::now() < due) {
        std::this_thread::sleep_for(std::min<clock::duration>(
            due - clock::now(), std::chrono::milliseconds(50)));
      }
      if (header.stream == uint32_t(KinectRecorder::Stream::kWebcam)) {
        continue;
      }
      const bool color =
          header.stream != uint32_t(KinectRecorder::Stream::kDepth);
      if (color) {
        color_registered_ =
            header.stream == uint32_t(KinectRecorder::Stream::kRegisteredColor);
      }
      const FrameCallback& callback = color ? color_callback_ : depth_callback_;
      if (running_ && callback) {
        callback(frame.data(), frame.size(), header.time_ms);
      }
    }
  }

  FILE* file_ = nullptr;
  FrameCallback depth_callback_;
  FrameCallback color_callback_;
  std::atomic<bool> running_ = false;
  std::atomic<bool> color_registered_ = false;
  std::thread thread_;
};

// Simulated tilt motor that reaches any requested angle at ~15 deg/s so titles'
// tilt calibration runs smoothly on cameras without a standalone 1414 motor
// (Model 1473 without audio firmware, recordings, or synthetic depth).
class SimulatedTilt {
 public:
  static SimulatedTilt& Get() {
    static SimulatedTilt tilt;
    return tilt;
  }

  void Set(int degrees) {
    std::lock_guard<std::mutex> lock(mutex_);
    from_degrees_ = CurrentDegrees();
    to_degrees_ = float(std::clamp(degrees, -KinectMotor::kMaxTiltDegrees,
                                   KinectMotor::kMaxTiltDegrees));
    move_start_ = std::chrono::steady_clock::now();
  }

  float Degrees(bool* moving = nullptr) {
    std::lock_guard<std::mutex> lock(mutex_);
    const float degrees = CurrentDegrees();
    if (moving) {
      *moving = degrees != to_degrees_;
    }
    return degrees;
  }

 private:
  static constexpr float kDegreesPerSecond = 15.0f;

  float CurrentDegrees() const {
    const float elapsed = std::chrono::duration<float>(
                              std::chrono::steady_clock::now() - move_start_)
                              .count();
    const float distance = to_degrees_ - from_degrees_;
    const float moved = elapsed * kDegreesPerSecond;
    if (moved >= std::abs(distance)) {
      return to_degrees_;
    }
    return from_degrees_ + std::copysign(moved, distance);
  }

  std::mutex mutex_;
  float from_degrees_ = 0.0f;
  float to_degrees_ = 0.0f;
  std::chrono::steady_clock::time_point move_start_;
};

class KinectMotorSimulated : public KinectMotor {
 public:
  bool SetLed(Led led) override { return true; }

  bool SetTilt(int degrees) override {
    SimulatedTilt::Get().Set(degrees);
    return true;
  }

  bool GetState(State& state) override {
    bool moving;
    const float degrees = SimulatedTilt::Get().Degrees(&moving);
    const float radians = degrees * 3.14159265f / 180.0f;
    state.accel[0] = 0;
    state.accel[1] = int16_t(std::lround(kCountsPerG * std::cos(radians)));
    state.accel[2] = int16_t(std::lround(kCountsPerG * std::sin(radians)));
    state.tilt_half_degrees = int8_t(std::lround(degrees * 2.0f));
    state.status = moving ? TiltStatus::kMoving : TiltStatus::kStopped;
    return true;
  }
};

}  // namespace

uint16_t KinectRawDepthToMillimeters(uint32_t raw) {
  // 2047 is no reading. The tangent passes 90 degrees just past 1084.
  if (raw >= 1084) {
    return 0;
  }
  const double meters = 0.1236 * std::tan(double(raw) / 2842.5 + 1.1863);
  if (meters <= 0.0 || meters * 1000.0 > 8191.0) {
    return 0;
  }
  return uint16_t(meters * 1000.0 + 0.5);
}

uint16_t MillimetersToKinectRawDepth(uint32_t millimeters) {
  constexpr uint16_t kNoReading = 2047;
  if (!millimeters) {
    return kNoReading;
  }
  const double raw =
      2842.5 * (std::atan(double(millimeters) / 123.6) - 1.1863) + 0.5;
  if (raw < 0.0 || raw >= 1084.0) {
    return kNoReading;
  }
  const uint16_t value = uint16_t(raw);
  return KinectRawDepthToMillimeters(value) ? value : kNoReading;
}

void PackKinectDepth(const uint16_t* raw, uint8_t* packed) {
  constexpr size_t kPixels =
      size_t(KinectCamera::kDepthWidth) * KinectCamera::kDepthHeight;
  uint32_t bits = 0;
  uint32_t bit_count = 0;
  for (size_t i = 0; i < kPixels; ++i) {
    bits = (bits << 11) | (raw[i] & 0x7FF);
    bit_count += 11;
    while (bit_count >= 8) {
      bit_count -= 8;
      *packed++ = uint8_t(bits >> bit_count);
    }
  }
}

void UnpackKinectDepth(const uint8_t* packed, uint16_t* raw) {
  constexpr size_t kPixels =
      size_t(KinectCamera::kDepthWidth) * KinectCamera::kDepthHeight;
  uint32_t bits = 0;
  uint32_t bit_count = 0;
  for (size_t i = 0; i < kPixels; ++i) {
    while (bit_count < 11) {
      bits = (bits << 8) | *packed++;
      bit_count += 8;
    }
    bit_count -= 11;
    raw[i] = uint16_t((bits >> bit_count) & 0x7FF);
  }
}

#if XE_PLATFORM_MAC
namespace {

constexpr uint16_t kVendorMicrosoft = 0x045E;
constexpr uint16_t kProductKinectAudio = 0x02AD;
constexpr uint16_t kProductKinectCamera = 0x02AE;
constexpr uint16_t kProductKinectMotor1414 = 0x02B0;
constexpr uint16_t kProductKinectHub1473 = 0x02C2;
// Isochronous packets: a 12-byte "RB" header, then frame data. The header's
// flag is the stream's base ORed with 1 for the start of a frame, 2 for the
// middle and 5 for the end.
constexpr unsigned char kDepthEndpoint = 0x82;
constexpr int kDepthPacketSize = 1760;
constexpr uint8_t kDepthFlagBase = 0x70;
constexpr unsigned char kColorEndpoint = 0x81;
constexpr int kColorPacketSize = 1920;
constexpr uint8_t kColorFlagBase = 0x80;
constexpr int kPacketsPerTransfer = 16;
constexpr int kTransferCount = 16;
constexpr unsigned int kControlTimeoutMs = 1600;

uint16_t LoadLe16(const uint8_t* p) { return uint16_t(p[0] | p[1] << 8); }
uint32_t LoadLe32(const uint8_t* p) {
  return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 |
         uint32_t(p[3]) << 24;
}
void StoreLe16(uint8_t* p, uint16_t v) {
  p[0] = uint8_t(v);
  p[1] = uint8_t(v >> 8);
}

class KinectCameraUsb : public KinectCamera {
 public:
  ~KinectCameraUsb() override {
    Stop();
    CloseDevice();
  }

  void CloseDevice() {
    if (handle_) {
      libusb_release_interface(handle_, 0);
      libusb_close(handle_);
      handle_ = nullptr;
    }
    if (context_) {
      libusb_exit(context_);
      context_ = nullptr;
    }
  }

  void DrainControlReplies() {
    uint8_t stale[0x200];
    for (int i = 0; i < 16 && libusb_control_transfer(handle_, 0xC0, 0, 0, 0,
                                                      stale, sizeof(stale),
                                                      200) > 0;
         ++i) {
    }
  }

  bool Initialize() {
    if (libusb_init(&context_) < 0) {
      context_ = nullptr;
      return false;
    }
    handle_ = libusb_open_device_with_vid_pid(context_, kVendorMicrosoft,
                                              kProductKinectCamera);
    if (!handle_) {
      XELOGW("Kinect: no Xbox 360 Kinect camera found (USB {:04x}:{:04x})",
             kVendorMicrosoft, kProductKinectCamera);
      return false;
    }
    int result = libusb_claim_interface(handle_, 0);
    if (result < 0) {
      XELOGW("Kinect: can't claim camera interface 0: {}",
             libusb_error_name(result));
      return false;
    }
    // Drain replies left unread by an earlier session.
    DrainControlReplies();
    XELOGI("Kinect: USB camera ({:04x}:{:04x}) opened", kVendorMicrosoft,
           kProductKinectCamera);
    return true;
  }

  bool Start(FrameCallback depth_callback,
             FrameCallback color_callback) override {
    if (running_) {
      return true;
    }
    if (!handle_ && !Initialize()) {
      CloseDevice();
      return false;
    }
    running_ = true;
    if (!StartSession(depth_callback, color_callback)) {
      running_ = false;
      return false;
    }
    event_thread_ = std::thread([this, depth = std::move(depth_callback),
                                 color = std::move(color_callback)] {
      while (running_) {
        PumpEvents();
        if (!running_ || !disconnected_) {
          continue;
        }
        if (!Reconnect(depth, color)) {
          return;
        }
      }
      DrainTransfers();
      WriteRegister(0x06, 0x00);
      WriteRegister(0x05, 0x00);
    });
    return true;
  }

  bool IsColorStreaming() const override { return color_streaming_; }

  void Stop() override {
    if (running_.exchange(false)) {
      event_thread_.join();
      color_streaming_ = false;
    }
  }

 private:
  // A USB reset invalidates the handle even if the same sensor is already
  // back. Keep guest requests queued while replacing the USB session.
  bool Reconnect(const FrameCallback& depth, const FrameCallback& color) {
    XELOGW("Kinect: camera disconnected, waiting for USB reconnect");
    LogKinectTiming("disconnect");
    DrainTransfers();
    CloseDevice();
    for (int attempt = 0; attempt < 15; ++attempt) {
      // Retry every two seconds, allowing Stop to interrupt the wait.
      for (int i = 0; running_ && i < 20; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
      }
      if (!running_) {
        return false;
      }
      if (Initialize() && running_ && StartSession(depth, color)) {
        XELOGI("Kinect: USB camera reconnected");
        LogKinectTiming("reconnect");
        return true;
      }
      CloseDevice();
    }
    XELOGW("Kinect: USB reconnect timed out");
    return false;
  }

  bool StartSession(FrameCallback depth_callback, FrameCallback color_callback) {
    disconnected_ = false;
    // Stop any stream left running by an earlier unclean exit before
    // configuring registers. If the camera control pipe is wedged, reset the
    // camera USB device once (this does not reset the 02ad audio firmware).
    if (!WriteRegister(0x06, 0x00)) {
      XELOGW("Kinect: resetting wedged USB camera (045e:02ae) and retrying");
      if (libusb_reset_device(handle_) == 0) {
        std::this_thread::sleep_for(std::chrono::milliseconds(200));
        DrainControlReplies();
      }
      if (!WriteRegister(0x06, 0x00)) {
        XELOGW("Kinect: the camera didn't accept the depth stream settings");
        return false;
      }
    }
    WriteRegister(0x05, 0x00);

    // Configure stream format while both streams are stopped, then start each
    // stream and set its hflip register (0x17 / 0x47) AFTER starting: the
    // PS1080 firmware resets hflip to its default (mirrored) when 0x06=0x02 or
    // 0x05=0x01 starts a stream.
    const uint16_t mirror = cvars::kinect_mirror ? 0x01 : 0x00;
    const bool depth_configured =
        WriteRegister(0x105, 0x00) &&  // Projector auto-cycle off.
        WriteRegister(0x12, 0x03) &&   // 11-bit packed.
        WriteRegister(0x13, 0x01) &&   // 640x480.
        WriteRegister(0x14, 0x1E);     // 30 fps.
    if (!depth_configured) {
      XELOGW("Kinect: the camera didn't accept the depth stream settings");
      return false;
    }
    bool color_configured = false;
    if (color_callback) {
      color_configured = WriteRegister(0x0C, 0x00) &&  // Bayer.
                         WriteRegister(0x0D, 0x01) &&  // 640x480.
                         WriteRegister(0x0E, 0x1E);    // 30 fps.
    }
    if (!WriteRegister(0x06, 0x02)) {  // Depth stream on.
      XELOGW("Kinect: the camera didn't start the depth stream");
      return false;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    if (!WriteRegister(0x17, mirror)) {  // Depth hflip (must be after 0x06=0x02).
      XELOGW("Kinect: couldn't set depth mirror register 0x17");
      WriteRegister(0x06, 0x00);
      return false;
    }
    if (color_configured) {
      color_configured = WriteRegister(0x05, 0x01);  // Color stream on.
      if (color_configured) {
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
        WriteRegister(0x47, mirror);  // Color hflip (must be after 0x05=0x01).
      }
    }
    running_ = true;
    if (!StartStream(depth_, kDepthEndpoint, kDepthPacketSize, kDepthFlagBase,
                     kDepthFrameBytes, std::move(depth_callback))) {
      XELOGW("Kinect: couldn't start reading the depth stream");
      DrainTransfers();
      WriteRegister(0x06, 0x00);
      WriteRegister(0x05, 0x00);
      return false;
    }
    if (color_callback) {
      color_streaming_ =
          color_configured &&
          StartStream(color_, kColorEndpoint, kColorPacketSize, kColorFlagBase,
                      kColorFrameBytes, std::move(color_callback));
      if (!color_streaming_) {
        XELOGW("Kinect: couldn't start the color stream");
      }
    }
    XELOGI("Kinect: depth{} stream started",
           color_streaming_ ? " and color" : "");
    return true;
  }

  void PumpEvents() {
    timeval timeout = {0, 100000};
    libusb_handle_events_timeout_completed(context_, &timeout, nullptr);
  }

  // Only the event thread owns submitted transfers after startup. Every
  // cancellation must reach its callback before freeing any packet buffers.
  void DrainTransfers() {
    disconnected_ = true;
    for (Stream* stream : {&depth_, &color_}) {
      for (libusb_transfer* transfer : stream->transfers) {
        libusb_cancel_transfer(transfer);
      }
    }
    while (depth_.pending || color_.pending) {
      PumpEvents();
    }
    for (Stream* stream : {&depth_, &color_}) {
      for (libusb_transfer* transfer : stream->transfers) {
        libusb_free_transfer(transfer);
      }
      *stream = Stream{};
    }
    color_streaming_ = false;
  }

  // A camera command: a "GM" header, then the payload, answered by an "RB"
  // header and the reply.
  int SendCommand(uint16_t command, const uint8_t* payload,
                  uint16_t payload_size, uint8_t* reply, int reply_capacity) {
    uint8_t out[8 + 0x200];
    if (payload_size > sizeof(out) - 8) {
      return LIBUSB_ERROR_INVALID_PARAM;
    }
    out[0] = 'G';
    out[1] = 'M';
    StoreLe16(out + 2, payload_size / 2);
    StoreLe16(out + 4, command);
    StoreLe16(out + 6, tag_);
    std::memcpy(out + 8, payload, payload_size);
    int result =
        libusb_control_transfer(handle_, 0x40, 0, 0, 0, out,
                                uint16_t(8 + payload_size), kControlTimeoutMs);
    if (result < 0) {
      return result;
    }
    const uint16_t tag = tag_++;
    uint8_t in[0x200];
    int length = 0;
    for (int attempt = 0; attempt < 250; ++attempt) {
      length = libusb_control_transfer(handle_, 0xC0, 0, 0, 0, in, sizeof(in),
                                       kControlTimeoutMs);
      if (length < 0) {
        return length;
      }
      if (length >= 8 && in[0] == 'R' && in[1] == 'B' &&
          LoadLe16(in + 4) == command && LoadLe16(in + 6) == tag) {
        break;
      }
      length = 0;
      std::this_thread::sleep_for(std::chrono::milliseconds(2));
    }
    if (length < 8) {
      return LIBUSB_ERROR_TIMEOUT;
    }
    const int reply_size = length - 8;
    if (reply && reply_size > 0) {
      std::memcpy(reply, in + 8, std::min(reply_size, reply_capacity));
    }
    return reply_size;
  }

  bool WriteRegister(uint16_t reg, uint16_t value) {
    uint8_t payload[4];
    StoreLe16(payload, reg);
    StoreLe16(payload + 2, value);
    uint8_t reply[4];
    int result = 0;
    for (int attempt = 0; attempt < 4; ++attempt) {
      if (attempt) {
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
      }
      result =
          SendCommand(0x03, payload, sizeof(payload), reply, sizeof(reply));
      if (result >= 0) {
        if (attempt) {
          XELOGI("Kinect: writing camera register {:04X} took {} tries", reg,
                 attempt + 1);
        }
        return true;
      }
      if (result == LIBUSB_ERROR_NO_DEVICE) {
        break;
      }
    }
    XELOGW("Kinect: writing camera register {:04X} failed: {}", reg,
           libusb_error_name(result));
    return false;
  }

  struct Stream {
    KinectCameraUsb* camera = nullptr;
    uint8_t flag_base = 0;
    FrameCallback callback;
    std::vector<libusb_transfer*> transfers;
    std::vector<std::vector<uint8_t>> buffers;
    // Touched only on the event thread.
    std::vector<uint8_t> frame;
    int pending = 0;
    size_t frame_size = 0;
    bool frame_damaged = false;
    bool synced = false;
    uint8_t expected_sequence = 0;
  };

  bool StartStream(Stream& stream, unsigned char endpoint, int packet_size,
                   uint8_t flag_base, size_t frame_bytes,
                   FrameCallback callback) {
    stream.camera = this;
    stream.flag_base = flag_base;
    stream.callback = std::move(callback);
    stream.frame.resize(frame_bytes);
    for (int i = 0; i < kTransferCount; ++i) {
      libusb_transfer* transfer = libusb_alloc_transfer(kPacketsPerTransfer);
      if (!transfer) {
        break;
      }
      stream.buffers.emplace_back(packet_size * kPacketsPerTransfer);
      libusb_fill_iso_transfer(transfer, handle_, endpoint,
                               stream.buffers.back().data(),
                               int(stream.buffers.back().size()),
                               kPacketsPerTransfer, OnTransfer, &stream, 0);
      libusb_set_iso_packet_lengths(transfer, packet_size);
      if (libusb_submit_transfer(transfer) != 0) {
        libusb_free_transfer(transfer);
        stream.buffers.pop_back();
        continue;
      }
      stream.transfers.push_back(transfer);
      ++stream.pending;
    }
    return !stream.transfers.empty();
  }

  static void LIBUSB_CALL OnTransfer(libusb_transfer* transfer) {
    auto* stream = static_cast<Stream*>(transfer->user_data);
    KinectCameraUsb* self = stream->camera;
    if (self->running_ && !self->disconnected_ &&
        transfer->status == LIBUSB_TRANSFER_COMPLETED) {
      for (int i = 0; i < transfer->num_iso_packets; ++i) {
        const libusb_iso_packet_descriptor& packet =
            transfer->iso_packet_desc[i];
        if (packet.status == LIBUSB_TRANSFER_COMPLETED &&
            packet.actual_length) {
          ProcessPacket(*stream,
                        libusb_get_iso_packet_buffer_simple(transfer, i),
                        int(packet.actual_length));
        }
      }
    }
    if (self->running_ && !self->disconnected_ &&
        transfer->status != LIBUSB_TRANSFER_CANCELLED &&
        transfer->status != LIBUSB_TRANSFER_NO_DEVICE) {
      const int result = libusb_submit_transfer(transfer);
      if (!result) {
        return;
      }
      if (result == LIBUSB_ERROR_NO_DEVICE) {
        self->disconnected_ = true;
      }
    }
    --stream->pending;
    if (transfer->status == LIBUSB_TRANSFER_NO_DEVICE ||
        (stream == &self->depth_ && !stream->pending)) {
      self->disconnected_ = true;
    }
  }

  // Reassembles frames, dropping any that lost a packet.
  static void ProcessPacket(Stream& stream, const uint8_t* packet, int length) {
    if (length < 12 || packet[0] != 'R' || packet[1] != 'B') {
      return;
    }
    const uint8_t flag = packet[3];
    const uint8_t sequence = packet[5];
    if (flag == (stream.flag_base | 0x1)) {
      stream.frame_size = 0;
      stream.frame_damaged = false;
      stream.synced = true;
    } else if (!stream.synced || (flag != (stream.flag_base | 0x2) &&
                                  flag != (stream.flag_base | 0x5))) {
      return;
    } else if (sequence != stream.expected_sequence) {
      stream.frame_damaged = true;
    }
    stream.expected_sequence = uint8_t(sequence + 1);
    size_t data_size = size_t(length - 12);
    if (stream.frame_size + data_size > stream.frame.size()) {
      stream.frame_damaged = true;
      data_size = stream.frame.size() - stream.frame_size;
    }
    std::memcpy(stream.frame.data() + stream.frame_size, packet + 12,
                data_size);
    stream.frame_size += data_size;
    if (flag == (stream.flag_base | 0x5)) {
      if (!stream.frame_damaged && stream.frame_size == stream.frame.size()) {
        stream.callback(stream.frame.data(), stream.frame_size,
                        LoadLe32(packet + 8));
      }
      stream.synced = false;
    }
  }

  libusb_context* context_ = nullptr;
  libusb_device_handle* handle_ = nullptr;
  uint16_t tag_ = 0;
  std::atomic<bool> running_ = false;
  bool disconnected_ = false;
  std::atomic<bool> color_streaming_ = false;
  Stream depth_;
  Stream color_;
  std::thread event_thread_;
};

// The Model 1414 standalone motor device (045e:02b0): tilt, accelerometer, LED.
class KinectMotorUsb1414 : public KinectMotor {
 public:
  ~KinectMotorUsb1414() override {
    if (handle_) {
      libusb_close(handle_);
    }
    if (context_) {
      libusb_exit(context_);
    }
  }

  bool Initialize() {
    if (libusb_init(&context_) < 0) {
      context_ = nullptr;
      return false;
    }
    handle_ = libusb_open_device_with_vid_pid(context_, kVendorMicrosoft,
                                              kProductKinectMotor1414);
    if (!handle_) {
      return false;
    }
    XELOGI("Kinect: USB motor ({:04x}:{:04x}) opened", kVendorMicrosoft,
           kProductKinectMotor1414);
    return true;
  }

  bool SetLed(Led led) override {
    std::lock_guard<std::mutex> lock(mutex_);
    return libusb_control_transfer(handle_, 0x40, 0x06, uint16_t(led), 0,
                                   nullptr, 0, kControlTimeoutMs) >= 0;
  }

  bool SetTilt(int degrees) override {
    degrees = std::clamp(degrees, -kMaxTiltDegrees, kMaxTiltDegrees);
    std::lock_guard<std::mutex> lock(mutex_);
    cached_state_valid_ = false;
    return libusb_control_transfer(handle_, 0x40, 0x31,
                                   uint16_t(int16_t(degrees * 2)), 0, nullptr,
                                   0, kControlTimeoutMs) >= 0;
  }

  bool GetState(State& state) override {
    uint8_t reply[10];
    std::lock_guard<std::mutex> lock(mutex_);
    const auto now = std::chrono::steady_clock::now();
    if (cached_state_valid_ &&
        now - cached_state_time_ < std::chrono::milliseconds(50)) {
      state = cached_state_;
      return true;
    }
    if (libusb_control_transfer(handle_, 0xC0, 0x32, 0, 0, reply, sizeof(reply),
                                kControlTimeoutMs) != sizeof(reply)) {
      if (cached_state_valid_ &&
          now - cached_state_time_ < std::chrono::seconds(2)) {
        state = cached_state_;
        return true;
      }
      return false;
    }
    for (int i = 0; i < 3; ++i) {
      state.accel[i] = int16_t(reply[2 + i * 2] << 8 | reply[3 + i * 2]);
    }
    state.tilt_half_degrees = int8_t(reply[8]);
    state.status = TiltStatus(reply[9]);
    cached_state_ = state;
    cached_state_time_ = now;
    cached_state_valid_ = true;
    return true;
  }

 private:
  libusb_context* context_ = nullptr;
  libusb_device_handle* handle_ = nullptr;
  std::mutex mutex_;
  State cached_state_{};
  std::chrono::steady_clock::time_point cached_state_time_{};
  bool cached_state_valid_ = false;
};

std::unique_ptr<KinectMotor> OpenKinectMotor() {
  auto motor = std::make_unique<KinectMotorUsb1414>();
  if (!motor->Initialize()) {
    return nullptr;
  }
  return motor;
}

std::unique_ptr<KinectCamera> OpenKinectCamera() {
  auto camera = std::make_unique<KinectCameraUsb>();
  if (!camera->Initialize()) {
    return nullptr;
  }
  return camera;
}

bool ReadIoKitUint16Property(io_service_t service, CFStringRef key,
                             uint16_t* out) {
  CFTypeRef ref = IORegistryEntryCreateCFProperty(service, key,
                                                  kCFAllocatorDefault, 0);
  if (!ref) {
    return false;
  }
  bool ok = false;
  if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
    int32_t value = 0;
    if (CFNumberGetValue(static_cast<CFNumberRef>(ref), kCFNumberSInt32Type,
                         &value) &&
        value >= 0 && value <= 0xFFFF) {
      *out = uint16_t(value);
      ok = true;
    }
  }
  CFRelease(ref);
  return ok;
}

int CountIoKitUsbInterfaces(io_service_t device) {
  io_iterator_t children = IO_OBJECT_NULL;
  if (IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) !=
      KERN_SUCCESS) {
    return 0;
  }
  int count = 0;
  io_object_t child = IO_OBJECT_NULL;
  while ((child = IOIteratorNext(children)) != IO_OBJECT_NULL) {
    if (IOObjectConformsTo(child, "IOUSBHostInterface")) {
      ++count;
    }
    IOObjectRelease(child);
  }
  IOObjectRelease(children);
  return count;
}

KinectHardwareStatus ProbeKinectHardwareUsb() {
  KinectHardwareStatus status;
  CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostDevice");
  if (!matching) {
    return status;
  }
  io_iterator_t iter = IO_OBJECT_NULL;
  if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) !=
      KERN_SUCCESS) {
    return status;
  }
  bool hub_1473_present = false;
  io_service_t service = IO_OBJECT_NULL;
  while ((service = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
    uint16_t vid = 0, pid = 0;
    if (ReadIoKitUint16Property(service, CFSTR("idVendor"), &vid) &&
        vid == kVendorMicrosoft &&
        ReadIoKitUint16Property(service, CFSTR("idProduct"), &pid)) {
      switch (pid) {
        case kProductKinectCamera:
          status.camera_present = true;
          break;
        case kProductKinectAudio:
          status.audio_present = true;
          if (CountIoKitUsbInterfaces(service) >= 2) {
            status.audio_firmware_loaded = true;
          }
          break;
        case kProductKinectMotor1414:
          status.motor_1414_present = true;
          break;
        case kProductKinectHub1473:
          hub_1473_present = true;
          break;
        default:
          break;
      }
    }
    IOObjectRelease(service);
  }
  IOObjectRelease(iter);

  if (status.motor_1414_present) {
    status.model = "1414";
  } else if (status.camera_present || status.audio_present ||
             hub_1473_present) {
    status.model = "1473";
  }
  return status;
}

}  // namespace
#else
namespace {
std::unique_ptr<KinectMotor> OpenKinectMotor() { return nullptr; }
std::unique_ptr<KinectCamera> OpenKinectCamera() { return nullptr; }
KinectHardwareStatus ProbeKinectHardwareUsb() { return {}; }
}  // namespace
#endif

KinectHardwareStatus ProbeKinectHardware() { return ProbeKinectHardwareUsb(); }

std::unique_ptr<KinectMotor> KinectMotor::CreateSimulated() {
  return std::make_unique<KinectMotorSimulated>();
}

float KinectMotor::SimulatedTiltDegrees() {
  return SimulatedTilt::Get().Degrees();
}

std::unique_ptr<KinectMotor> KinectMotor::Open(
    bool allow_simulated_fallback,
    const std::filesystem::path& content_root) {
  if (!cvars::kinect_playback_path.empty()) {
    return CreateSimulated();
  }
  if (auto motor = OpenKinectMotor()) {
    return motor;
  }
  if (auto motor1473 = OpenKinectMotor1473(content_root)) {
    return motor1473;
  }
  if (allow_simulated_fallback) {
    XELOGI(
        "Kinect: no physical USB tilt motor available (install "
        "FFFE07DF00000001 / audios.bin for Model 1473 motor); using simulated "
        "tilt/accelerometer");
    return CreateSimulated();
  }
  return nullptr;
}

std::unique_ptr<KinectCamera> KinectCamera::Open(
    const std::filesystem::path& storage_root) {
  (void)storage_root;
  if (!cvars::kinect_playback_path.empty()) {
    auto playback = std::make_unique<KinectCameraPlayback>();
    if (!playback->Initialize(cvars::kinect_playback_path)) {
      return nullptr;
    }
    return playback;
  }
  return OpenKinectCamera();
}

}  // namespace nui
}  // namespace kernel
}  // namespace xe
