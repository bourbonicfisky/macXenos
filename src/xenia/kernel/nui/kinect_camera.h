/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_NUI_KINECT_CAMERA_H_
#define XENIA_KERNEL_NUI_KINECT_CAMERA_H_

#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <functional>
#include <memory>
#include <mutex>
#include <string>

namespace xe {
namespace kernel {
namespace nui {

// The distance a Kinect's raw 11-bit depth value stands for, 0 for no reading.
// An approximation of the sensor's curve, good to a couple of percent, rather
// than one from the sensor's own calibration.
uint16_t KinectRawDepthToMillimeters(uint32_t raw);

class KinectRecorder;

// A Kinect for Xbox 360 (model 1414 or 1473) on the host, read over USB with
// libusb. Streams in the sensor's own formats, which is what the console's
// camera driver hands titles: depth at 640x480, 11 bits per pixel packed
// big-endian, and color at 640x480, 8-bit Bayer.
class KinectCamera {
 public:
  static constexpr uint32_t kDepthWidth = 640;
  static constexpr uint32_t kDepthHeight = 480;
  static constexpr uint32_t kDepthFrameBytes =
      kDepthWidth * kDepthHeight * 11 / 8;
  static constexpr uint32_t kColorWidth = 640;
  static constexpr uint32_t kColorHeight = 480;
  static constexpr uint32_t kColorFrameBytes = kColorWidth * kColorHeight;

  // Called on the USB event thread with each complete frame and the sensor's
  // timestamp for it.
  using FrameCallback =
      std::function<void(const uint8_t* data, size_t size, uint32_t timestamp)>;

  // Opens a recording (kinect_playback_path) or a connected Kinect over USB.
  // Returns nullptr if no sensor is found or it cannot be opened.
  static std::unique_ptr<KinectCamera> Open(
      const std::filesystem::path& storage_root);
  virtual ~KinectCamera() = default;

  // Starts depth, and color too if color_callback isn't null - without
  // failing if only color can't be started.
  virtual bool Start(FrameCallback depth_callback,
                     FrameCallback color_callback) = 0;
  virtual bool IsColorStreaming() const = 0;
  // Whether color comes registered to depth already, each color pixel showing
  // what the depth pixel in its place does, rather than as the Kinect's color
  // camera, beside its depth camera, sees it.
  virtual bool IsColorRegistered() const { return false; }
  // Whether titles should be given a simulated tilt motor, the camera having
  // none of its own (e.g., Model 1473 without audio firmware, or playback).
  virtual bool NeedsSimulatedMotor() const { return false; }
  virtual void SetRecorder(KinectRecorder* recorder) {}
  virtual void Stop() = 0;
};

// For measuring how long frames take to reach titles: an event as a frame
// passes a stage, with a value, to kinect_timing_log (milliseconds since its
// first event). Does nothing without it.
void LogKinectTiming(const char* event, double value = 0.0);

// The raw depth value a Kinect for Xbox 360 reports for a distance, the
// inverse of KinectRawDepthToMillimeters: 2047, no reading, for 0 and for
// distances outside the sensor's range.
uint16_t MillimetersToKinectRawDepth(uint32_t millimeters);

// A frame of raw depth values (KinectCamera::kDepthWidth x kDepthHeight) to and
// from the sensor's 11-bit big-endian packing (KinectCamera::kDepthFrameBytes).
void PackKinectDepth(const uint16_t* raw, uint8_t* packed);
void UnpackKinectDepth(const uint8_t* packed, uint16_t* raw);

// The Kinect's motor device: its tilt motor, which tilts the sensor to an
// angle relative to gravity it measures with its accelerometer, and its LED.
class KinectMotor {
 public:
  static constexpr int kMaxTiltDegrees = 27;
  // About this many accelerometer counts make 1 g.
  static constexpr float kCountsPerG = 819.0f;

  enum class Led : uint16_t {
    kOff = 0,
    kGreen = 1,
    kRed = 2,
    kYellow = 3,
    // What the Kinect shows when nothing on the host drives it.
    kBlinkGreen = 4,
    kBlinkRedYellow = 6,
  };
  enum class TiltStatus : uint8_t {
    kStopped = 0,
    kAtLimit = 1,
    kMoving = 4,
  };
  struct State {
    // x, y and z: with the sensor level, y is about kCountsPerG and z grows as
    // it tilts up.
    int16_t accel[3];
    int8_t tilt_half_degrees;
    TiltStatus status;
  };

  // Opens a real Model 1414 USB motor (045e:02b0) or Model 1473 USB
  // audio/motor controller (045e:02ad, uploading audios.bin if needed), or
  // falls back to a simulated motor when allow_simulated_fallback is true.
  static std::unique_ptr<KinectMotor> Open(
      bool allow_simulated_fallback,
      const std::filesystem::path& content_root = {});
  static std::unique_ptr<KinectMotor> CreateSimulated();
  static float SimulatedTiltDegrees();
  virtual ~KinectMotor() = default;

  virtual bool SetLed(Led led) = 0;
  // Starts tilting to the angle, clamped to kMaxTiltDegrees either way.
  virtual bool SetTilt(int degrees) = 0;
  virtual bool GetState(State& state) = 0;
};

// Non-intrusive USB inspection of connected Xbox 360 Kinect hardware. Reads
// descriptors only without opening or claiming any device, so it is safe to
// call while a title is actively streaming.
struct KinectHardwareStatus {
  bool camera_present = false;
  bool audio_present = false;
  bool audio_firmware_loaded = false;
  bool motor_1414_present = false;
  // "1414", "1473", or empty when no Kinect hardware is detected.
  std::string model;

  bool connected() const { return camera_present; }
  bool has_physical_motor() const {
    return motor_1414_present || (audio_present && audio_firmware_loaded);
  }
  bool operator==(const KinectHardwareStatus&) const = default;
};

KinectHardwareStatus ProbeKinectHardware();

// Writes the frames a Kinect streams to a file, for playing back later with
// kinect_playback_path - to test titles without anyone in front of the sensor.
class KinectRecorder {
 public:
  enum class Stream : uint32_t {
    kDepth = 0,
    kColor = 1,
    // Color registered to depth (KinectCamera::IsColorRegistered).
    kRegisteredColor = 2,
    kWebcam = 3,
  };

  explicit KinectRecorder(const std::filesystem::path& path);
  ~KinectRecorder();
  void AddFrame(Stream stream, const uint8_t* data, size_t size);

 private:
  std::mutex mutex_;
  FILE* file_ = nullptr;
  std::chrono::steady_clock::time_point start_;
};

}  // namespace nui
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_NUI_KINECT_CAMERA_H_
