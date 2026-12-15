/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/nui/pscam_device.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <thread>

#include "xenia/base/clock.h"
#include "xenia/base/cvar.h"
#include "xenia/base/filesystem.h"
#include "xenia/base/logging.h"
#include "xenia/base/memory.h"
#include "xenia/base/string.h"
#include "xenia/cpu/processor.h"
#include "xenia/emulator.h"
#include "xenia/kernel/kernel_state.h"
#include "xenia/kernel/nui/kinect_camera.h"
#include "xenia/kernel/nui/kinect_view.h"
#include "xenia/kernel/xthread.h"

DECLARE_bool(log_kinect);

DEFINE_bool(kinect_packed_depth, false,
            "Force 11-bit packed depth delivery even when a title provides a "
            "16-bit depth buffer. Off, format is chosen from the request's "
            "buffer size (16-bit unpacked or 11-bit packed).",
            "Kernel");

DEFINE_path(kinect_record_path, "",
            "Record what the Kinect streams to Kinect titles to this file, for "
            "kinect_playback_path. About 22 MB a second.",
            "Kernel");

DEFINE_bool(kinect_synthetic_depth, false,
            "Without a Kinect, stream empty depth frames to Kinect titles, for "
            "testing.",
            "Kernel");

namespace xe {
namespace kernel {
namespace nui {

namespace {
// The frame buffer request (code 0x05) a title queues.
struct X_PSCAM_FRAME_REQUEST {
  xe::be<uint32_t> code;
  xe::be<uint32_t> unknown_04[3];
  xe::be<uint32_t> context;             // 0x10, the title's
  xe::be<uint32_t> completion_routine;  // 0x14
  xe::be<uint32_t> stream;              // 0x18
  xe::be<uint32_t> buffer_ptr;          // 0x1C
  xe::be<uint32_t> buffer_size;         // 0x20
  xe::be<uint32_t> unknown_24;
  xe::be<uint32_t> result_ptr;  // 0x28, the request's +0x40
  // For color, the generation of the color settings the frame was taken
  // with (see kColorSettingsGenerationOffset).
  uint8_t color_settings_generation;  // 0x2C
  uint8_t unknown_2d[19];
  // The frame's sequence number and timestamp, which become the skeleton
  // frame's dwFrameNumber and liTimeStamp.
  xe::be<uint32_t> sequence;  // 0x40
  xe::be<uint32_t> unknown_44;
  xe::be<uint64_t> timestamp_ms;  // 0x48
};
static_assert_size(X_PSCAM_FRAME_REQUEST, 0x50);

constexpr uint32_t kRequestCompletionOffset = 0x14;
constexpr uint32_t kRequestSetColorSettings = 0x23;
constexpr uint32_t kColorSettingsGenerationOffset = 0x18;
constexpr uint32_t kStreamColor = 2;
constexpr uint32_t kStreamDepth = 4;
constexpr auto kFrameInterval = std::chrono::microseconds(33333);
constexpr X_STATUS kStatusDeviceNotConnected = X_STATUS(0xC000009D);

// Color-to-depth registration measured on an Xbox 360 Kinect so that color
// pixels line up with depth pixels under an identity calibration table.
constexpr float kColorScale = 0.915f;
constexpr float kColorOffsetX = -12.5f;
constexpr float kColorOffsetY = 26.5f;

// Transforms the sensor's 8-bit Bayer (GRBG) color frame into the view a title
// expects: registered to depth (unless already registered), zoomed to the 2x
// face window if active, and scaled by the title's exposure gains.
void ViewColorFrame(const uint8_t* in,
                    const PsCamDevice::ColorSettings& settings, bool registered,
                    uint8_t* out) {
  const float scale = registered ? 1.0f : kColorScale;
  const float offset_x = registered ? 0.0f : kColorOffsetX;
  const float offset_y = registered ? 0.0f : kColorOffsetY;
  constexpr int kWidth = int(KinectCamera::kColorWidth);
  constexpr int kHeight = int(KinectCamera::kColorHeight);
  struct Tap {
    int32_t i0, i1;
    float weight;
  };
  auto taps = [scale](int size, bool window, int32_t window_offset,
                      float offset, std::vector<Tap>& phase0,
                      std::vector<Tap>& phase1) {
    phase0.resize(size);
    phase1.resize(size);
    const float center = (size - 1) * 0.5f;
    for (int i = 0; i < size; ++i) {
      const float depth = window ? size * 0.25f + window_offset * 0.5f +
                                       (i + 0.5f) * 0.5f - 0.5f
                                 : float(i);
      const float color = scale * (depth - center) + center + offset;
      for (int phase = 0; phase < 2; ++phase) {
        const int count = size / 2;
        const float f = (color - phase) * 0.5f;
        int k0 = int(std::floor(f));
        float weight = f - k0;
        if (k0 < 0) {
          k0 = 0;
          weight = 0.0f;
        } else if (k0 >= count - 1) {
          k0 = count - 1;
          weight = 0.0f;
        }
        const int k1 = std::min(k0 + 1, count - 1);
        (phase ? phase1 : phase0)[i] = {phase + 2 * k0, phase + 2 * k1, weight};
      }
    }
  };
  std::vector<Tap> columns[2], rows[2];
  taps(kWidth, settings.window, settings.window_x, offset_x, columns[0],
       columns[1]);
  taps(kHeight, settings.window, settings.window_y, offset_y, rows[0], rows[1]);
  auto sample = [&](int column_phase, int row_phase, int x, int y) {
    const Tap& column = columns[column_phase][x];
    const Tap& row = rows[row_phase][y];
    const uint8_t* row0 = in + row.i0 * kWidth;
    const uint8_t* row1 = in + row.i1 * kWidth;
    const float top =
        row0[column.i0] + (row0[column.i1] - row0[column.i0]) * column.weight;
    const float bottom =
        row1[column.i0] + (row1[column.i1] - row1[column.i0]) * column.weight;
    return top + (bottom - top) * row.weight;
  };
  for (int y = 0; y < kHeight; ++y) {
    for (int x = 0; x < kWidth; ++x) {
      float value;
      if ((x ^ y) & 1) {
        value = y & 1 ? sample(0, 1, x, y) * settings.gains[2]
                      : sample(1, 0, x, y) * settings.gains[0];
      } else {
        value = (sample(0, 0, x, y) + sample(1, 1, x, y)) * 0.5f *
                settings.gains[1];
      }
      out[y * kWidth + x] = uint8_t(std::min(value + 0.5f, 255.0f));
    }
  }
}
}  // namespace

PsCamDevice::PsCamDevice(KernelState* kernel_state)
    : kernel_state_(kernel_state) {}

PsCamDevice::~PsCamDevice() { Shutdown(); }

bool PsCamDevice::IsAvailable() {
  std::lock_guard<std::mutex> lock(mutex_);
  OpenCamera();
  return camera_ || synthetic_;
}

void PsCamDevice::OpenCamera() {
  if (camera_ || synthetic_) {
    return;
  }
  const auto now = std::chrono::steady_clock::now();
  if (camera_opened_ &&
      now - last_open_attempt_ < std::chrono::seconds(2)) {
    return;
  }
  camera_opened_ = true;
  last_open_attempt_ = now;
  KinectView::Get().StopStandalonePreview();
  camera_ = KinectCamera::Open(kernel_state_->emulator()->storage_root());
  needs_simulated_motor_ = camera_ && camera_->NeedsSimulatedMotor();
  synthetic_ = !camera_ && cvars::kinect_synthetic_depth;
  if (synthetic_) {
    needs_simulated_motor_ = true;
    XELOGI("Kinect: no Kinect, streaming empty depth frames instead");
  }
}

X_STATUS PsCamDevice::QueueFrameBuffer(uint32_t request_address) {
  std::lock_guard<std::mutex> lock(mutex_);
  OpenCamera();
  if (!camera_ && !synthetic_) {
    return kStatusDeviceNotConnected;
  }
  if (stopping_) {
    return X_STATUS_UNSUCCESSFUL;
  }
  if (!StartStreaming()) {
    return kStatusDeviceNotConnected;
  }
  auto* request =
      kernel_state_->memory()->TranslateVirtual<X_PSCAM_FRAME_REQUEST*>(
          request_address);
  switch (request->stream) {
    case kStreamDepth:
      depth_buffers_.push_back(request_address);
      LogKinectTiming("queue", double(depth_buffers_.size()));
      break;
    case kStreamColor:
      color_buffers_.push_back(request_address);
      break;
    default:
      XELOGW("Kinect: frame buffer for unknown stream {}",
             uint32_t(request->stream));
      return X_STATUS_INVALID_PARAMETER;
  }
  frame_or_buffer_.notify_all();
  return X_STATUS_PENDING;
}

X_STATUS PsCamDevice::QueueAsyncCompletion(uint32_t request_address) {
  const uint32_t completion =
      xe::load_and_swap<uint32_t>(kernel_state_->memory()->TranslateVirtual(
          request_address + kRequestCompletionOffset));
  if (!completion) {
    return X_STATUS_SUCCESS;
  }
  std::lock_guard<std::mutex> lock(mutex_);
  if (stopping_) {
    return X_STATUS_UNSUCCESSFUL;
  }
  StartWorker();
  async_requests_.push_back(request_address);
  frame_or_buffer_.notify_all();
  return X_STATUS_PENDING;
}

void PsCamDevice::SetColorSettings(const ColorSettings& settings) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (cvars::log_kinect && settings.window != color_settings_.window) {
    XELOGI("Kinect: color window {}, at {}, {}", settings.window ? "on" : "off",
           settings.window_x, settings.window_y);
  }
  color_settings_ = settings;
  if (!settings.window) {
    color_settings_.window_x = 0;
    color_settings_.window_y = 0;
  }
}

void PsCamDevice::StartWorker() {
  if (worker_) {
    return;
  }
  worker_running_ = true;
  worker_ = object_ref<XHostThread>(new XHostThread(
      kernel_state_, 64 * 1024, 0,
      [this]() {
        WorkerMain();
        return 0;
      },
      kernel_state_->GetSystemProcess()));
  worker_->set_name("Kinect Camera");
  worker_->Create();
}

bool PsCamDevice::StartStreaming() {
  if (streaming_) {
    return true;
  }
  frame_.assign(KinectCamera::kDepthFrameBytes, 0xFF);
  if (camera_ && !cvars::kinect_record_path.empty()) {
    recorder_ = std::make_unique<KinectRecorder>(cvars::kinect_record_path);
    camera_->SetRecorder(recorder_.get());
  }
  if (camera_ &&
      !camera_->Start([this](const uint8_t* data, size_t size,
                             uint32_t) { OnDepthFrame(data, size); },
                      [this](const uint8_t* data, size_t size, uint32_t) {
                        OnColorFrame(data, size);
                      })) {
    camera_.reset();
    recorder_.reset();
    synthetic_ = cvars::kinect_synthetic_depth;
    needs_simulated_motor_ = synthetic_;
    if (!synthetic_) {
      // Leave the request with the guest so a later queue can retry startup.
      return false;
    }
  }
  real_color_ = camera_ && camera_->IsColorStreaming();
  if (camera_) {
    if (KinectMotor* motor = kernel_state_->kinect_motor()) {
      motor->SetLed(KinectMotor::Led::kGreen);
    }
  }
  streaming_ = true;
  StartWorker();
  return true;
}

void PsCamDevice::OnDepthFrame(const uint8_t* data, size_t size) {
  LogKinectTiming("sensor");
  if (recorder_) {
    recorder_->AddFrame(KinectRecorder::Stream::kDepth, data, size);
  }
  KinectView::Get().PublishPackedDepth(data, size);
  std::lock_guard<std::mutex> lock(mutex_);
  std::memcpy(frame_.data(), data, std::min(size, frame_.size()));
  // A reopened sensor may provide depth only, or regain color.
  real_color_ = camera_->IsColorStreaming();
  frame_ready_ = true;
  frame_time_ms_ = FrameTimeMs();
  frame_or_buffer_.notify_all();
  if (cvars::log_kinect && !(++frames_received_ % 300)) {
    const std::filesystem::path path =
        kernel_state_->emulator()->cache_root() /
        fmt::format("kinect_depth_frame_{:05}.raw", frames_received_);
    if (FILE* file = xe::filesystem::OpenFile(path, "wb")) {
      fwrite(frame_.data(), 1, frame_.size(), file);
      fclose(file);
      XELOGI("Kinect: saved a raw depth frame to {}", xe::path_to_utf8(path));
    }
  }
}

void PsCamDevice::OnColorFrame(const uint8_t* data, size_t size) {
  LogKinectTiming("color");
  if (recorder_) {
    recorder_->AddFrame(camera_->IsColorRegistered()
                            ? KinectRecorder::Stream::kRegisteredColor
                            : KinectRecorder::Stream::kColor,
                        data, size);
  }
  KinectView::Get().PublishBayerColor(data, size);
  std::lock_guard<std::mutex> lock(mutex_);
  color_frame_.assign(data, data + size);
  color_frame_ready_ = true;
  color_frame_time_ms_ = FrameTimeMs();
  frame_or_buffer_.notify_all();
  if (cvars::log_kinect && !(++color_frames_received_ % 300)) {
    const std::filesystem::path path =
        kernel_state_->emulator()->cache_root() /
        fmt::format("kinect_color_frame_{:05}.raw", color_frames_received_);
    if (FILE* file = xe::filesystem::OpenFile(path, "wb")) {
      fwrite(color_frame_.data(), 1, color_frame_.size(), file);
      fclose(file);
      XELOGI("Kinect: saved a raw color frame to {}", xe::path_to_utf8(path));
    }
  }
}

uint64_t PsCamDevice::FrameTimeMs() {
  return std::max<uint64_t>(Clock::QueryGuestUptimeMillis(), 1);
}

void PsCamDevice::WorkerMain() {
  using clock = std::chrono::steady_clock;
  auto next_synthetic_depth = clock::now();
  auto next_color = clock::now();
  std::vector<uint8_t> depth;
  std::vector<uint16_t> raw_depth;
  std::vector<uint8_t> color;
  std::vector<uint8_t> sensor_color;
  while (true) {
    uint32_t depth_request = 0;
    uint32_t depth_number = 0;
    uint64_t depth_time_ms = 0;
    uint32_t color_request = 0;
    uint32_t color_number = 0;
    uint64_t color_time_ms = 0;
    bool view_color = false;
    bool color_registered = false;
    ColorSettings color_settings;
    std::deque<uint32_t> async_requests;
    {
      std::unique_lock<std::mutex> lock(mutex_);
      frame_or_buffer_.wait_for(lock, std::chrono::milliseconds(5), [&]() {
        return stopping_ || !async_requests_.empty() ||
               (frame_ready_ && !depth_buffers_.empty()) ||
               (color_frame_ready_ && !color_buffers_.empty());
      });
      if (stopping_) {
        break;
      }
      async_requests.swap(async_requests_);
      const auto now = clock::now();
      if (synthetic_ && now >= next_synthetic_depth) {
        next_synthetic_depth += kFrameInterval;
        frame_ready_ = true;
        frame_time_ms_ = FrameTimeMs();
      }
      if (frame_ready_ && !depth_buffers_.empty()) {
        depth_request = depth_buffers_.front();
        depth_buffers_.pop_front();
        depth_number = ++depth_frame_number_;
        depth_time_ms = frame_time_ms_;
        frame_ready_ = false;
        auto* request =
            kernel_state_->memory()->TranslateVirtual<X_PSCAM_FRAME_REQUEST*>(
                depth_request);
        const bool deliver_packed =
            cvars::kinect_packed_depth ||
            request->buffer_size <
                KinectCamera::kDepthWidth * KinectCamera::kDepthHeight * 2;
        if (deliver_packed) {
          depth = frame_;
        } else {
          // Big-endian 16-bit values.
          raw_depth.resize(KinectCamera::kDepthWidth *
                           KinectCamera::kDepthHeight);
          UnpackKinectDepth(frame_.data(), raw_depth.data());
          depth.resize(raw_depth.size() * 2);
          for (size_t i = 0; i < raw_depth.size(); ++i) {
            depth[i * 2] = uint8_t(raw_depth[i] >> 8);
            depth[i * 2 + 1] = uint8_t(raw_depth[i]);
          }
        }
      }
      if (!color_buffers_.empty() &&
          (real_color_ ? color_frame_ready_ : now >= next_color)) {
        color_request = color_buffers_.front();
        color_buffers_.pop_front();
        color_number = ++color_frame_number_;
        auto* request =
            kernel_state_->memory()->TranslateVirtual<X_PSCAM_FRAME_REQUEST*>(
                color_request);
        if (real_color_) {
          color_frame_ready_ = false;
          sensor_color = color_frame_;
          color_time_ms = color_frame_time_ms_;
          view_color = sensor_color.size() == KinectCamera::kColorFrameBytes;
          if (!view_color) {
            color = sensor_color;
          }
          color_registered = camera_ && camera_->IsColorRegistered();
          color_settings = color_settings_;
        } else {
          next_color =
              std::max(next_color + kFrameInterval, now - kFrameInterval);
          color.assign(request->buffer_size, 0x80);
          color_time_ms = FrameTimeMs();
        }
      }
    }
    for (uint32_t async_request : async_requests) {
      auto* words =
          kernel_state_->memory()->TranslateVirtual<xe::be<uint32_t>*>(
              async_request);
      if (words[0] == kRequestSetColorSettings) {
        words[kColorSettingsGenerationOffset / 4] =
            ++color_settings_generation_;
      }
      uint64_t args[] = {async_request, uint64_t(X_STATUS_SUCCESS), 0};
      kernel_state_->processor()->Execute(
          worker_->thread_state(),
          xe::load_and_swap<uint32_t>(kernel_state_->memory()->TranslateVirtual(
              async_request + kRequestCompletionOffset)),
          args, xe::countof(args));
    }
    if (depth_request) {
      LogKinectTiming("deliver", double(depth_number));
      CompleteFrameBuffer(depth_request, depth.data(), uint32_t(depth.size()),
                          depth_number, depth_time_ms);
    }
    if (color_request) {
      if (view_color) {
        color.resize(sensor_color.size());
        ViewColorFrame(sensor_color.data(), color_settings, color_registered,
                       color.data());
        if (cvars::log_kinect && !(color_number % 300)) {
          const std::filesystem::path path =
              kernel_state_->emulator()->cache_root() /
              fmt::format("kinect_color_view_{:05}{}.raw", color_number,
                          color_settings.window ? "_window" : "");
          if (FILE* file = xe::filesystem::OpenFile(path, "wb")) {
            fwrite(color.data(), 1, color.size(), file);
            fclose(file);
          }
        }
      }
      kernel_state_->memory()
          ->TranslateVirtual<X_PSCAM_FRAME_REQUEST*>(color_request)
          ->color_settings_generation = color_settings_generation_;
      CompleteFrameBuffer(color_request, color.data(), uint32_t(color.size()),
                          color_number, color_time_ms);
    }
  }
  worker_running_ = false;
}

void PsCamDevice::CompleteFrameBuffer(uint32_t request_address,
                                      const uint8_t* data, uint32_t size,
                                      uint32_t frame_number,
                                      uint64_t timestamp_ms) {
  auto* request =
      kernel_state_->memory()->TranslateVirtual<X_PSCAM_FRAME_REQUEST*>(
          request_address);
  const bool filled = request->buffer_ptr && request->buffer_size >= size;
  if (filled) {
    std::memcpy(kernel_state_->memory()->TranslateVirtual(request->buffer_ptr),
                data, size);
  }
  request->sequence = frame_number;
  request->timestamp_ms = timestamp_ms;
  const uint32_t routine = request->completion_routine;
  if (!routine) {
    return;
  }
  uint64_t args[] = {
      request_address,
      filled ? uint64_t(X_STATUS_SUCCESS) : uint64_t(X_STATUS_BUFFER_TOO_SMALL),
      filled ? uint64_t(size) : 0};
  kernel_state_->processor()->Execute(worker_->thread_state(), routine, args,
                                      xe::countof(args));
}

void PsCamDevice::Shutdown() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    stopping_ = true;
    frame_or_buffer_.notify_all();
  }
  for (int i = 0; i < 200 && worker_running_; ++i) {
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }
  if (camera_) {
    camera_->Stop();
    camera_.reset();
    if (KinectMotor* motor = kernel_state_->kinect_motor()) {
      motor->SetLed(KinectMotor::Led::kBlinkGreen);
    }
  }
  recorder_.reset();
}

}  // namespace nui
}  // namespace kernel
}  // namespace xe
