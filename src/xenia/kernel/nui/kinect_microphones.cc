/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/nui/kinect_microphones.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <climits>
#include <cstring>
#include <thread>
#include <vector>

#include "xenia/apu/audio_input_device.h"
#include "xenia/apu/audio_system.h"
#include "xenia/base/cvar.h"
#include "xenia/base/filesystem.h"
#include "xenia/base/logging.h"
#include "xenia/base/math.h"
#include "xenia/base/platform.h"
#include "xenia/base/string.h"
#include "xenia/kernel/nui/kinect_camera.h"
#include "xenia/vfs/device.h"
#include "xenia/vfs/devices/xcontent_container_device.h"
#include "xenia/vfs/entry.h"
#include "xenia/vfs/file.h"
#include "xenia/xbox.h"

#if XE_PLATFORM_MAC
#include "third_party/libusb/libusb/libusb.h"
#endif

DEFINE_string(kinect_microphone, "auto",
              "What Kinect titles hear through the Kinect's microphone array: "
              "\"auto\" for the Kinect's own microphones, or the host's "
              "recording device if they can't be used; \"kinect\" or \"host\" "
              "for only one of them; \"off\" for none.",
              "Kernel");
DEFINE_string(kinect_host_microphone, "",
              "The host recording device that stands in for the Kinect's "
              "microphones, by part of its name. Empty for the default one.",
              "Kernel");
DEFINE_path(kinect_audio_firmware_path, "",
            "The Kinect's audio firmware, which its microphones need: "
            "audios.bin, or the system package FFFE07DF00000001 it's in, from "
            "the $SystemUpdate folder of an Xbox 360 system update. Without "
            "it, that package installed with File > Install Content is used.",
            "Kernel");
DEFINE_int32(kinect_microphone_gain, 8,
             "Multiply the Kinect's microphone samples by this: they come off "
             "USB quieter than titles expect. A host recording device is used "
             "as it is.",
             "Kernel");

namespace xe {
namespace kernel {
namespace nui {

void MicrophoneWindowQueue::Push(const MicrophoneWindow& window) {
  std::lock_guard<std::mutex> lock(mutex_);
  windows_[written_ % kCapacity] = window;
  ++written_;
  if (written_ - read_ > kMaxBacklog) {
    read_ = written_ - kPrime;
  }
}

bool MicrophoneWindowQueue::Pop(MicrophoneWindow& window) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (!primed_) {
    if (written_ - read_ < kPrime) {
      return false;
    }
    primed_ = true;
  }
  if (read_ == written_) {
    primed_ = false;
    return false;
  }
  window = windows_[read_ % kCapacity];
  ++read_;
  return true;
}

namespace {

constexpr uint32_t kFirmwareMagic = 0xCA77F00D;

uint32_t LoadLe32(const uint8_t* p) {
  return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 |
         uint32_t(p[3]) << 24;
}

bool IsAudioFirmware(const std::vector<uint8_t>& data) {
  return data.size() >= 28 && LoadLe32(data.data()) == kFirmwareMagic;
}

bool ReadHostFile(const std::filesystem::path& path,
                  std::vector<uint8_t>& data) {
  FILE* file = xe::filesystem::OpenFile(path, "rb");
  if (!file) {
    return false;
  }
  data.clear();
  uint8_t buffer[0x10000];
  size_t read;
  while ((read = fread(buffer, 1, sizeof(buffer), file)) > 0) {
    data.insert(data.end(), buffer, buffer + read);
  }
  fclose(file);
  return true;
}

// Reads audios.bin from the Xbox 360 system package FFFE07DF00000001.
bool ReadFirmwareFromPackage(const std::filesystem::path& path,
                             std::vector<uint8_t>& data) {
  auto device = vfs::XContentContainerDevice::CreateContentDevice("", path);
  if (!device || !device->Initialize()) {
    return false;
  }
  vfs::Entry* entry =
      static_cast<vfs::Device*>(device.get())->ResolvePath("audios.bin");
  vfs::File* file = nullptr;
  if (!entry || XFAILED(entry->Open(vfs::FileAccess::kFileReadData, &file))) {
    return false;
  }
  data.resize(entry->size());
  size_t bytes_read = 0;
  const X_STATUS status = file->ReadSync(data, 0, &bytes_read);
  file->Destroy();
  return XSUCCEEDED(status) && bytes_read == data.size();
}

std::vector<uint8_t> FindAudioFirmware(
    const std::filesystem::path& content_root) {
  std::vector<uint8_t> data;
  if (!cvars::kinect_audio_firmware_path.empty()) {
    const std::filesystem::path& path = cvars::kinect_audio_firmware_path;
    if ((ReadHostFile(path, data) && IsAudioFirmware(data)) ||
        (ReadFirmwareFromPackage(path, data) && IsAudioFirmware(data))) {
      return data;
    }
    XELOGW(
        "Kinect: {} is neither the Kinect's audio firmware nor a package "
        "with it",
        xe::path_to_utf8(path));
    return {};
  }
  const std::filesystem::path installed =
      content_root / "0000000000000000" / "FFFE07DF" / "00008000";
  std::error_code ec;
  for (const auto& entry : std::filesystem::directory_iterator(installed, ec)) {
    if (entry.is_directory(ec) &&
        ReadHostFile(entry.path() / "audios.bin", data) &&
        IsAudioFirmware(data)) {
      return data;
    }
    if (entry.is_regular_file(ec) &&
        ReadFirmwareFromPackage(entry.path(), data) &&
        IsAudioFirmware(data)) {
      return data;
    }
  }
  return {};
}

// Host recording device standing in for the Kinect 4-mic array via macXenos's
// native AudioInputCapture (CoreAudio / SDL3): its mono channel feeds both the
// processed mix and all four raw microphone channels.
class HostMicrophones : public KinectMicrophones {
 public:
  explicit HostMicrophones(std::unique_ptr<apu::AudioInputCapture> capture)
      : capture_(std::move(capture)) {}

  ~HostMicrophones() override {
    if (capture_) {
      capture_->Stop();
    }
  }

  std::string name() const override {
    return "host recording device \"" + capture_->device_name() + "\"";
  }

  bool ReadWindow(MicrophoneWindow& window) override {
    int16_t samples[MicrophoneWindow::kSamples * 4];
    size_t bytes_read;
    while ((bytes_read = capture_->Read(samples, sizeof(samples))) >=
           sizeof(int16_t)) {
      const size_t count = bytes_read / sizeof(int16_t);
      pending_.insert(pending_.end(), samples, samples + count);
    }
    size_t offset = 0;
    while (pending_.size() - offset >= MicrophoneWindow::kSamples) {
      MicrophoneWindow filled;
      for (uint32_t i = 0; i < MicrophoneWindow::kSamples; ++i) {
        const int16_t sample = pending_[offset + i];
        filled.processed[i] = sample;
        for (uint32_t m = 0; m < MicrophoneWindow::kMicrophones; ++m) {
          filled.microphones[m][i] = int32_t(sample) * 65536;
        }
      }
      queue_.Push(filled);
      offset += MicrophoneWindow::kSamples;
    }
    pending_.erase(pending_.begin(), pending_.begin() + offset);
    return queue_.Pop(window);
  }

 private:
  std::unique_ptr<apu::AudioInputCapture> capture_;
  std::vector<int16_t> pending_;
  MicrophoneWindowQueue queue_;
};

std::unique_ptr<KinectMicrophones> OpenHostMicrophones(
    apu::AudioSystem* audio_system) {
  if (!audio_system) {
    return nullptr;
  }
  const auto devices = audio_system->EnumerateInputDevices();
  if (devices.empty()) {
    return nullptr;
  }
  const apu::AudioInputDeviceInfo* chosen = nullptr;
  const std::string selector = apu::ToLowerAscii(cvars::kinect_host_microphone);
  if (!selector.empty()) {
    for (const auto& dev : devices) {
      if (apu::ToLowerAscii(dev.name).find(selector) != std::string::npos) {
        chosen = &dev;
        break;
      }
    }
    if (!chosen) {
      XELOGW("Kinect: no host recording device matching \"{}\"; using default",
             cvars::kinect_host_microphone);
    }
  }
  if (!chosen) {
    for (const auto& dev : devices) {
      if (dev.is_default) {
        chosen = &dev;
        break;
      }
    }
  }
  if (!chosen) {
    chosen = &devices.front();
  }
  auto capture = audio_system->CreateInputCapture(chosen->id, chosen->name);
  if (!capture || !capture->Start(KinectMicrophones::kSampleRate, 1)) {
    return nullptr;
  }
  return std::make_unique<HostMicrophones>(std::move(capture));
}

#if XE_PLATFORM_MAC

constexpr uint16_t kVendorMicrosoft = 0x045E;
constexpr uint16_t kProductKinectAudio = 0x02AD;
constexpr unsigned char kCommandEndpoint = 0x01;
constexpr unsigned char kReplyEndpoint = 0x81;
constexpr uint32_t kCommandMagic = 0x06022009;
constexpr uint32_t kReplyMagic = 0x0A6FE000;
constexpr uint32_t kCommandWrite = 0x03;
constexpr uint32_t kCommandExecute = 0x04;
constexpr uint32_t kCommandSetLed1473 = 0x10;
constexpr uint32_t kCommandGetAccel1473 = 0x8032;
constexpr uint32_t kCommandSetTilt1473 = 0x803B;
constexpr uint32_t kFirmwarePageBytes = 0x4000;
constexpr uint32_t kBulkPacketBytes = 512;
constexpr unsigned int kBulkTimeoutMs = 1000;
constexpr unsigned int kMotorTimeoutMs = 1000;
constexpr unsigned int kMotorDrainTimeoutMs = 10;
constexpr auto kMotorStateCacheTtl = std::chrono::milliseconds(50);
constexpr auto kMotorStateStaleFallbackMax = std::chrono::seconds(2);
constexpr auto kReenumerateTimeout = std::chrono::seconds(10);
constexpr auto kReenumeratePollInterval = std::chrono::milliseconds(250);
constexpr unsigned char kMicrophoneEndpoint = 0x82;
constexpr unsigned char kSpeakerEndpoint = 0x02;
constexpr int kMicrophonePacketBytes = 524;
constexpr int kMicrophoneHeaderBytes = 12;
constexpr uint32_t kMicrophonePacketMagic = 0x80000080;
constexpr int kSpeakerPacketBytes = 76;
constexpr int kTransferCount = 8;
constexpr int kPacketsPerTransfer = 16;
constexpr uint32_t kRawChannels = 0x1FE;

void StoreLe32(uint8_t* p, uint32_t v) {
  p[0] = uint8_t(v);
  p[1] = uint8_t(v >> 8);
  p[2] = uint8_t(v >> 16);
  p[3] = uint8_t(v >> 24);
}

// Single shared handle to the Kinect USB audio/motor device (045e:02ad) so
// Model 1473 motor/LED commands (Interface 0) and the 4-microphone stream
// (Interface 1) can run simultaneously without colliding on macOS exclusive
// USB device ownership.
class SharedKinectAudio1473 {
 public:
  static std::shared_ptr<SharedKinectAudio1473> Acquire(
      const std::filesystem::path& content_root, bool log_errors) {
    static std::mutex instance_mutex;
    static std::weak_ptr<SharedKinectAudio1473> weak_instance;
    std::lock_guard<std::mutex> lock(instance_mutex);
    if (auto existing = weak_instance.lock()) {
      return existing;
    }
    auto created = std::shared_ptr<SharedKinectAudio1473>(
        new SharedKinectAudio1473());
    if (!created->Initialize(content_root, log_errors)) {
      return nullptr;
    }
    weak_instance = created;
    return created;
  }

  ~SharedKinectAudio1473() {
    if (handle_) {
      if (interface1_claimed_) {
        libusb_release_interface(handle_, 1);
      }
      if (interface0_claimed_) {
        libusb_release_interface(handle_, 0);
      }
      libusb_close(handle_);
    }
    if (context_) {
      libusb_exit(context_);
    }
  }

  libusb_context* context() const { return context_; }
  libusb_device_handle* handle() const { return handle_; }

  bool ClaimAudioInterface() {
    std::lock_guard<std::mutex> lock(cmd_mutex_);
    if (interface1_claimed_) {
      return true;
    }
    const int result = libusb_claim_interface(handle_, 1);
    if (result < 0) {
      XELOGW("Kinect: can't claim audio interface 1 ({})",
             libusb_error_name(result));
      return false;
    }
    interface1_claimed_ = true;
    return true;
  }

  void ReleaseAudioInterface() {
    std::lock_guard<std::mutex> lock(cmd_mutex_);
    if (interface1_claimed_ && handle_) {
      libusb_release_interface(handle_, 1);
      interface1_claimed_ = false;
    }
  }

  bool SetLed(KinectMotor::Led led) {
    uint32_t alt_state = 3;  // Solid green.
    switch (led) {
      case KinectMotor::Led::kOff:
        alt_state = 1;
        break;
      case KinectMotor::Led::kBlinkGreen:
        alt_state = 2;
        break;
      case KinectMotor::Led::kGreen:
      case KinectMotor::Led::kYellow:
        alt_state = 3;
        break;
      case KinectMotor::Led::kRed:
      case KinectMotor::Led::kBlinkRedYellow:
        alt_state = 4;
        break;
    }
    std::lock_guard<std::mutex> lock(cmd_mutex_);
    return SendMotorCommand20(kCommandSetLed1473, alt_state);
  }

  bool SetTilt(int degrees) {
    degrees = std::clamp(degrees, -KinectMotor::kMaxTiltDegrees,
                         KinectMotor::kMaxTiltDegrees);
    std::lock_guard<std::mutex> lock(cmd_mutex_);
    if (!SendMotorCommand20(kCommandSetTilt1473, uint32_t(int32_t(degrees)))) {
      XELOGW("Kinect: Model 1473 SetTilt({}) USB command failed", degrees);
      return false;
    }
    target_tilt_degrees_ = degrees;
    last_tilt_time_ = std::chrono::steady_clock::now();
    // Force the next GetTiltState() call to poll the updated motor status
    // rather than serving a pre-tilt cached reading.
    cached_state_valid_ = false;
    return true;
  }

  bool GetTiltState(KinectMotor::State& state) {
    std::lock_guard<std::mutex> lock(cmd_mutex_);
    const auto now = std::chrono::steady_clock::now();
    if (cached_state_valid_ && now - cached_state_time_ < kMotorStateCacheTtl) {
      state = cached_state_;
      UpdateMovingStatus(state, now);
      return true;
    }
    uint8_t data[256] = {};
    int data_len = 0;
    bool ok = false;
    for (int attempt = 0; attempt < 2; ++attempt) {
      const uint32_t expected_tag = tag_++;
      uint8_t cmd[16];
      StoreLe32(cmd + 0, kCommandMagic);
      StoreLe32(cmd + 4, expected_tag);
      StoreLe32(cmd + 8, 0x68);
      StoreLe32(cmd + 12, kCommandGetAccel1473);
      int transferred = 0;
      const int res = libusb_bulk_transfer(handle_, kCommandEndpoint, cmd,
                                           sizeof(cmd), &transferred,
                                           kMotorTimeoutMs);
      if ((res == LIBUSB_ERROR_PIPE || res == LIBUSB_ERROR_TIMEOUT) &&
          attempt == 0) {
        RecoverMotorPipes();
        continue;
      }
      if (res != 0 || transferred != int(sizeof(cmd))) {
        break;
      }
      const int r2 = libusb_bulk_transfer(handle_, kReplyEndpoint, data,
                                          sizeof(data), &data_len,
                                          kMotorTimeoutMs);
      if (r2 != 0 || data_len < 32) {
        if (attempt == 0) {
          RecoverMotorPipes();
          continue;
        }
        break;
      }
      if (!ReadMotorReply(expected_tag)) {
        if (attempt == 0) {
          RecoverMotorPipes();
          continue;
        }
        break;
      }
      ok = true;
      break;
    }
    if (!ok) {
      if (cached_state_valid_ &&
          now - cached_state_time_ < kMotorStateStaleFallbackMax) {
        state = cached_state_;
        UpdateMovingStatus(state, now);
        return true;
      }
      return false;
    }
    const int32_t ax = int32_t(LoadLe32(data + 16));
    const int32_t ay = int32_t(LoadLe32(data + 20));
    const int32_t az = int32_t(LoadLe32(data + 24));
    const int32_t tilt = int32_t(LoadLe32(data + 28));
    state.accel[0] = int16_t(std::clamp<int32_t>(ax, INT16_MIN, INT16_MAX));
    state.accel[1] = int16_t(std::clamp<int32_t>(ay, INT16_MIN, INT16_MAX));
    state.accel[2] = int16_t(std::clamp<int32_t>(az, INT16_MIN, INT16_MAX));
    state.tilt_half_degrees =
        int8_t(std::clamp<int32_t>(tilt * 2, -127, 127));
    UpdateMovingStatus(state, now);
    cached_state_ = state;
    cached_state_time_ = now;
    cached_state_valid_ = true;
    return true;
  }

 private:
  SharedKinectAudio1473() = default;

  bool Initialize(const std::filesystem::path& content_root, bool log_errors) {
    if (libusb_init(&context_) < 0) {
      context_ = nullptr;
      return false;
    }
    handle_ = libusb_open_device_with_vid_pid(context_, kVendorMicrosoft,
                                              kProductKinectAudio);
    if (!handle_) {
      if (log_errors) {
        XELOGW("Kinect: no Xbox 360 Kinect audio device found (USB {:04x}:{:04x})",
               kVendorMicrosoft, kProductKinectAudio);
      }
      return false;
    }
    const int interfaces = ConfigureAndCountInterfaces();
    if (interfaces <= 0) {
      if (log_errors) {
        XELOGW("Kinect: couldn't read the USB audio/motor configuration");
      }
      return false;
    }
    if (interfaces == 1) {
      // Boot loader state: firmware must be uploaded after every power cycle.
      std::vector<uint8_t> firmware = FindAudioFirmware(content_root);
      if (firmware.empty()) {
        if (log_errors) {
          XELOGI(
              "Kinect: USB audio device ({:04x}:{:04x}) has no firmware loaded "
              "(set kinect_audio_firmware_path to audios.bin or "
              "FFFE07DF00000001); falling back if host microphone is enabled",
              kVendorMicrosoft, kProductKinectAudio);
        }
        return false;
      }
      if (!UploadFirmware(firmware) || !Reopen()) {
        return false;
      }
    }
    const int result = libusb_claim_interface(handle_, 0);
    if (result < 0) {
      XELOGW("Kinect: can't claim audio interface 0 ({})",
             libusb_error_name(result));
      return false;
    }
    interface0_claimed_ = true;
    // Clear any halt condition AND drain any unread stale replies left on the
    // bulk reply pipe (0x81) after an unclean exit — an unread reply on 0x81
    // causes subsequent OUT commands on 0x01 to fail with LIBUSB_ERROR_TIMEOUT.
    libusb_clear_halt(handle_, kCommandEndpoint);
    libusb_clear_halt(handle_, kReplyEndpoint);
    DrainReplyEndpoint();
    return true;
  }

  // The Studio can leave 045e:02ad unconfigured both at power-on and
  // after firmware upload. Configure it before distinguishing the loader
  // from the running firmware. Never reset an already active interface.
  int ConfigureAndCountInterfaces() {
    auto* device = libusb_get_device(handle_);
    libusb_config_descriptor* config = nullptr;
    int result = libusb_get_active_config_descriptor(device, &config);
    if (result == LIBUSB_ERROR_NOT_FOUND) {
      int active = -1;
      if (libusb_get_configuration(handle_, &active) < 0 || active != 0 ||
          libusb_get_config_descriptor(device, 0, &config) < 0) {
        return 0;
      }
      const int value = config->bConfigurationValue;
      libusb_free_config_descriptor(config);
      if (libusb_set_configuration(handle_, value) < 0) {
        return 0;
      }
      XELOGI("Kinect: selected USB audio/motor configuration {}", value);
      result = libusb_get_active_config_descriptor(device, &config);
    }
    if (result < 0) {
      return 0;
    }
    const int count = config->bNumInterfaces;
    libusb_free_config_descriptor(config);
    return count;
  }

  bool Bulk(unsigned char endpoint, uint8_t* data, int bytes,
            int* transferred_out = nullptr) {
    int transferred = 0;
    const int result = libusb_bulk_transfer(handle_, endpoint, data, bytes,
                                            &transferred, kBulkTimeoutMs);
    if (transferred_out) {
      *transferred_out = transferred;
      return result >= 0;
    }
    if (result < 0 || transferred != bytes) {
      XELOGW("Kinect: audio boot loader transfer failed ({}, {} of {} bytes)",
             libusb_error_name(result), transferred, bytes);
      return false;
    }
    return true;
  }

  bool BootCommand(uint32_t command, uint32_t address, const uint8_t* data,
                   uint32_t bytes) {
    uint8_t header[24] = {};
    const uint32_t words[] = {kCommandMagic, tag_, bytes, command, address, 0};
    for (size_t i = 0; i < xe::countof(words); ++i) {
      StoreLe32(header + i * 4, words[i]);
    }
    if (!Bulk(kCommandEndpoint, header, sizeof(header))) {
      return false;
    }
    for (uint32_t sent = 0; sent < bytes; sent += kBulkPacketBytes) {
      if (!Bulk(kCommandEndpoint, const_cast<uint8_t*>(data + sent),
                int(std::min(kBulkPacketBytes, bytes - sent)))) {
        return false;
      }
    }
    uint8_t reply[kBulkPacketBytes];
    int transferred = 0;
    if (!Bulk(kReplyEndpoint, reply, sizeof(reply), &transferred) ||
        transferred != 12 || LoadLe32(reply) != kReplyMagic ||
        LoadLe32(reply + 4) != tag_) {
      XELOGW("Kinect: no reply from the audio boot loader to command {}",
             command);
      return false;
    }
    ++tag_;
    return true;
  }

  bool UploadFirmware(const std::vector<uint8_t>& firmware) {
    const uint32_t base = LoadLe32(firmware.data() + 12);
    const uint32_t size = LoadLe32(firmware.data() + 16);
    const uint32_t entry = LoadLe32(firmware.data() + 20);
    if (size > firmware.size()) {
      XELOGW("Kinect: the audio firmware is cut short");
      return false;
    }
    XELOGI("Kinect: uploading the audio firmware ({} bytes)", size);
    if (libusb_claim_interface(handle_, 0) < 0) {
      XELOGW("Kinect: can't claim the audio boot loader");
      return false;
    }
    bool ok = true;
    for (uint32_t offset = 0; ok && offset < size;
         offset += kFirmwarePageBytes) {
      ok = BootCommand(kCommandWrite, base + offset, firmware.data() + offset,
                       std::min(kFirmwarePageBytes, size - offset));
    }
    ok = ok && BootCommand(kCommandExecute, entry, nullptr, 0);
    libusb_release_interface(handle_, 0);
    return ok;
  }

  bool Reopen() {
    libusb_close(handle_);
    handle_ = nullptr;
    const auto deadline =
        std::chrono::steady_clock::now() + kReenumerateTimeout;
    while (std::chrono::steady_clock::now() < deadline) {
      std::this_thread::sleep_for(kReenumeratePollInterval);
      // Recreate the libusb context so macOS IOKit reflects the freshly
      // re-enumerated 2-interface descriptor immediately instead of a stale
      // cached 1-interface bootloader descriptor.
      if (context_) {
        libusb_exit(context_);
        context_ = nullptr;
      }
      if (libusb_init(&context_) < 0) {
        context_ = nullptr;
        continue;
      }
      handle_ = libusb_open_device_with_vid_pid(context_, kVendorMicrosoft,
                                                kProductKinectAudio);
      if (handle_ && ConfigureAndCountInterfaces() >= 2) {
        tag_ = 1;
        XELOGI("Kinect: the audio firmware is running");
        return true;
      }
      if (handle_) {
        libusb_close(handle_);
        handle_ = nullptr;
      }
    }
    XELOGW("Kinect: the audio device didn't come back after its firmware");
    return false;
  }

  void DrainReplyEndpoint() {
    uint8_t stale[kBulkPacketBytes];
    int transferred = 0;
    for (int i = 0; i < 16; ++i) {
      const int res = libusb_bulk_transfer(handle_, kReplyEndpoint, stale,
                                           sizeof(stale), &transferred,
                                           kMotorDrainTimeoutMs);
      if (res != 0) {
        break;
      }
    }
  }

  void RecoverMotorPipes() {
    libusb_clear_halt(handle_, kCommandEndpoint);
    libusb_clear_halt(handle_, kReplyEndpoint);
    DrainReplyEndpoint();
  }

  void UpdateMovingStatus(KinectMotor::State& state,
                          std::chrono::steady_clock::time_point now) const {
    const int tilt_degrees = state.tilt_half_degrees / 2;
    const bool recently_moved =
        last_tilt_time_.time_since_epoch().count() != 0 &&
        now - last_tilt_time_ < std::chrono::milliseconds(1500) &&
        std::abs(tilt_degrees - target_tilt_degrees_) > 1;
    state.status = recently_moved ? KinectMotor::TiltStatus::kMoving
                                  : KinectMotor::TiltStatus::kStopped;
  }

  bool SendMotorCommand20(uint32_t command, uint32_t arg2) {
    for (int attempt = 0; attempt < 2; ++attempt) {
      const uint32_t expected_tag = tag_++;
      uint8_t cmd[20];
      StoreLe32(cmd + 0, kCommandMagic);
      StoreLe32(cmd + 4, expected_tag);
      StoreLe32(cmd + 8, 0);
      StoreLe32(cmd + 12, command);
      StoreLe32(cmd + 16, arg2);
      int transferred = 0;
      const int res = libusb_bulk_transfer(handle_, kCommandEndpoint, cmd,
                                           sizeof(cmd), &transferred,
                                           kMotorTimeoutMs);
      if ((res == LIBUSB_ERROR_PIPE || res == LIBUSB_ERROR_TIMEOUT) &&
          attempt == 0) {
        RecoverMotorPipes();
        continue;
      }
      if (res != 0 || transferred != int(sizeof(cmd))) {
        return false;
      }
      if (ReadMotorReply(expected_tag)) {
        return true;
      }
      if (attempt == 0) {
        RecoverMotorPipes();
      }
    }
    return false;
  }

  bool ReadMotorReply(uint32_t expected_tag) {
    uint8_t reply[kBulkPacketBytes];
    for (int reads = 0; reads < 4; ++reads) {
      int transferred = 0;
      if (libusb_bulk_transfer(handle_, kReplyEndpoint, reply, sizeof(reply),
                               &transferred, kMotorTimeoutMs) != 0) {
        return false;
      }
      if (transferred != 12 || LoadLe32(reply) != kReplyMagic) {
        continue;
      }
      if (LoadLe32(reply + 4) != expected_tag) {
        continue;
      }
      return LoadLe32(reply + 8) == 0;
    }
    return false;
  }

  libusb_context* context_ = nullptr;
  libusb_device_handle* handle_ = nullptr;
  bool interface0_claimed_ = false;
  bool interface1_claimed_ = false;
  std::mutex cmd_mutex_;
  uint32_t tag_ = 1;
  int target_tilt_degrees_ = 0;
  std::chrono::steady_clock::time_point last_tilt_time_{};
  KinectMotor::State cached_state_{};
  std::chrono::steady_clock::time_point cached_state_time_{};
  bool cached_state_valid_ = false;
};

class KinectMotorUsb1473 : public KinectMotor {
 public:
  explicit KinectMotorUsb1473(std::shared_ptr<SharedKinectAudio1473> device)
      : device_(std::move(device)) {
    XELOGI("Kinect: Model 1473 USB motor/LED (045e:02ad) opened");
  }

  bool SetLed(Led led) override { return device_->SetLed(led); }
  bool SetTilt(int degrees) override { return device_->SetTilt(degrees); }
  bool GetState(State& state) override { return device_->GetTiltState(state); }

 private:
  std::shared_ptr<SharedKinectAudio1473> device_;
};

class KinectMicrophonesUsb : public KinectMicrophones {
 public:
  ~KinectMicrophonesUsb() override {
    Stop();
    if (device_) {
      device_->ReleaseAudioInterface();
    }
  }

  bool Initialize(const std::filesystem::path& content_root, bool log_errors) {
    device_ = SharedKinectAudio1473::Acquire(content_root, log_errors);
    if (!device_ || !device_->ClaimAudioInterface()) {
      device_.reset();
      return false;
    }
    return Start();
  }

  std::string name() const override { return "Kinect microphone array"; }

  bool ReadWindow(MicrophoneWindow& window) override {
    return queue_.Pop(window);
  }

 private:
  bool Start() {
    running_ = true;
    bool ok = true;
    for (int i = 0; ok && i < kTransferCount; ++i) {
      ok = Submit(kMicrophoneEndpoint, kMicrophonePacketBytes) &&
           Submit(kSpeakerEndpoint, kSpeakerPacketBytes);
    }
    event_thread_ = std::thread([this]() {
      timeval timeout = {0, 10000};
      while (running_ || in_flight_) {
        libusb_handle_events_timeout_completed(device_->context(), &timeout,
                                               nullptr);
      }
    });
    if (!ok) {
      XELOGW("Kinect: can't start the microphone stream");
      return false;
    }
    XELOGI("Kinect: USB 4-microphone array streaming");
    return true;
  }

  void Stop() {
    if (!running_.exchange(false)) {
      return;
    }
    for (libusb_transfer* transfer : transfers_) {
      libusb_cancel_transfer(transfer);
    }
    if (event_thread_.joinable()) {
      event_thread_.join();
    }
    for (libusb_transfer* transfer : transfers_) {
      libusb_free_transfer(transfer);
    }
    transfers_.clear();
  }

  bool Submit(unsigned char endpoint, int packet_bytes) {
    libusb_transfer* transfer = libusb_alloc_transfer(kPacketsPerTransfer);
    if (!transfer) {
      return false;
    }
    buffers_.emplace_back(size_t(packet_bytes) * kPacketsPerTransfer);
    libusb_fill_iso_transfer(transfer, device_->handle(), endpoint,
                             buffers_.back().data(),
                             packet_bytes * kPacketsPerTransfer,
                             kPacketsPerTransfer, OnTransfer, this, 0);
    libusb_set_iso_packet_lengths(transfer, unsigned(packet_bytes));
    if (endpoint == kSpeakerEndpoint) {
      FillSpeakerPackets(transfer);
    }
    transfers_.push_back(transfer);
    if (libusb_submit_transfer(transfer) < 0) {
      return false;
    }
    ++in_flight_;
    return true;
  }

  static void LIBUSB_CALL OnTransfer(libusb_transfer* transfer) {
    auto* self = static_cast<KinectMicrophonesUsb*>(transfer->user_data);
    const bool input = transfer->endpoint == kMicrophoneEndpoint;
    if (input && transfer->status == LIBUSB_TRANSFER_COMPLETED) {
      const uint8_t* packet = transfer->buffer;
      for (int i = 0; i < transfer->num_iso_packets; ++i) {
        const libusb_iso_packet_descriptor& descriptor =
            transfer->iso_packet_desc[i];
        if (descriptor.status == LIBUSB_TRANSFER_COMPLETED &&
            descriptor.actual_length == unsigned(kMicrophonePacketBytes)) {
          self->AddPacket(packet);
        }
        packet += descriptor.length;
      }
    }
    if (!input) {
      self->FillSpeakerPackets(transfer);
    }
    if (!self->running_ || transfer->status == LIBUSB_TRANSFER_NO_DEVICE ||
        libusb_submit_transfer(transfer) < 0) {
      if (transfer->status == LIBUSB_TRANSFER_NO_DEVICE) {
        XELOGW("Kinect: the audio device went away");
      }
      --self->in_flight_;
    }
  }

  void FillSpeakerPackets(libusb_transfer* transfer) {
    uint8_t* packet = transfer->buffer;
    for (int i = 0; i < transfer->num_iso_packets; ++i) {
      std::memset(packet, 0, kSpeakerPacketBytes);
      packet[0] = uint8_t(speaker_window_);
      packet[1] = uint8_t(speaker_window_ >> 8);
      packet[2] = speaker_sequence_;
      uint8_t marker = 0x01;
      if (speaker_counter_ < 4) {
        marker = uint8_t(
            ((speaker_time_ >> (speaker_counter_ * 4)) & 0xF) << 4 | 0x05);
      } else if (speaker_parity_ == 0 && speaker_counter_ < 8) {
        marker = uint8_t(
            (((speaker_time_ + 23) >> ((speaker_counter_ - 4) * 4)) & 0xF)
                << 4 |
            0x05);
      }
      packet[3] = marker;
      ++speaker_sequence_;
      ++speaker_counter_;
      speaker_time_ += speaker_parity_ == 1 ? 6 : 5;
      if (speaker_sequence_ == 0x80 || speaker_sequence_ == 0x2B ||
          speaker_sequence_ == 0x56) {
        if (speaker_sequence_ == 0x80) {
          speaker_sequence_ = 0;
        }
        speaker_counter_ = 0;
        ++speaker_window_;
        if (++speaker_parity_ == 3) {
          speaker_parity_ = 0;
        }
      }
      packet += transfer->iso_packet_desc[i].length;
    }
  }

  void AddPacket(const uint8_t* packet) {
    const uint32_t magic = LoadLe32(packet);
    const uint16_t channel = uint16_t(packet[4] | packet[5] << 8);
    const uint16_t window = uint16_t(packet[8] | packet[9] << 8);
    if (magic != kMicrophonePacketMagic || channel < 1 || channel > 9) {
      return;
    }
    if (window != assembling_window_) {
      FinishWindow();
      assembling_window_ = window;
      assembling_channels_ = 0;
    }
    if (channel == 1) {
      return;
    }
    const uint8_t* samples = packet + kMicrophoneHeaderBytes;
    const uint32_t half_samples = MicrophoneWindow::kSamples / 2;
    int32_t* out = assembling_.microphones[(channel - 2) / 2] +
                   (channel - 2) % 2 * half_samples;
    const int64_t gain = cvars::kinect_microphone_gain;
    for (uint32_t i = 0; i < half_samples; ++i) {
      out[i] = int32_t(std::clamp<int64_t>(
          int64_t(int32_t(LoadLe32(samples + i * 4))) * gain, INT32_MIN,
          INT32_MAX));
    }
    assembling_channels_ |= 1u << (channel - 1);
  }

  void FinishWindow() {
    if ((assembling_channels_ & kRawChannels) != kRawChannels) {
      return;
    }
    for (uint32_t i = 0; i < MicrophoneWindow::kSamples; ++i) {
      int64_t sum = 0;
      for (uint32_t m = 0; m < MicrophoneWindow::kMicrophones; ++m) {
        sum += assembling_.microphones[m][i];
      }
      assembling_.processed[i] = int16_t(std::clamp<int64_t>(
          sum / MicrophoneWindow::kMicrophones / 65536, INT16_MIN, INT16_MAX));
    }
    queue_.Push(assembling_);
  }

  std::shared_ptr<SharedKinectAudio1473> device_;

  std::atomic<bool> running_ = false;
  std::atomic<int> in_flight_ = 0;
  std::thread event_thread_;
  std::vector<libusb_transfer*> transfers_;
  std::vector<std::vector<uint8_t>> buffers_;

  uint16_t speaker_window_ = 0;
  uint8_t speaker_sequence_ = 0;
  uint32_t speaker_counter_ = 0;
  uint32_t speaker_parity_ = 0;
  uint32_t speaker_time_ = 0;
  MicrophoneWindow assembling_ = {};
  uint16_t assembling_window_ = 0;
  uint32_t assembling_channels_ = 0;

  MicrophoneWindowQueue queue_;
};

std::unique_ptr<KinectMicrophones> OpenKinectMicrophones(
    const std::filesystem::path& content_root, bool log_errors) {
  auto microphones = std::make_unique<KinectMicrophonesUsb>();
  if (!microphones->Initialize(content_root, log_errors)) {
    return nullptr;
  }
  return microphones;
}

std::unique_ptr<KinectMotor> OpenKinectMotor1473Usb(
    const std::filesystem::path& content_root) {
  auto device = SharedKinectAudio1473::Acquire(content_root, true);
  if (!device) {
    return nullptr;
  }
  return std::make_unique<KinectMotorUsb1473>(std::move(device));
}

#else

std::unique_ptr<KinectMicrophones> OpenKinectMicrophones(
    const std::filesystem::path& content_root, bool log_errors) {
  (void)content_root;
  (void)log_errors;
  return nullptr;
}

std::unique_ptr<KinectMotor> OpenKinectMotor1473Usb(
    const std::filesystem::path& content_root) {
  (void)content_root;
  return nullptr;
}

#endif  // XE_PLATFORM_MAC

}  // namespace

std::unique_ptr<KinectMotor> OpenKinectMotor1473(
    const std::filesystem::path& content_root) {
  return OpenKinectMotor1473Usb(content_root);
}

bool HasKinectAudioFirmware(const std::filesystem::path& content_root) {
  return !FindAudioFirmware(content_root).empty();
}

std::unique_ptr<KinectMicrophones> KinectMicrophones::Open(
    apu::AudioSystem* audio_system, const std::filesystem::path& content_root,
    bool log_errors) {
  const std::string& mode = cvars::kinect_microphone;
  std::unique_ptr<KinectMicrophones> microphones;
  if (mode == "auto" || mode == "kinect") {
    microphones = OpenKinectMicrophones(content_root, log_errors);
  }
  if (!microphones && (mode == "auto" || mode == "host")) {
    microphones = OpenHostMicrophones(audio_system);
  }
  if (microphones) {
    XELOGI("Kinect: titles hear the {}", microphones->name());
  } else if (log_errors && mode != "off") {
    XELOGW("Kinect: nothing to record from, so titles hear silence");
  }
  return microphones;
}

}  // namespace nui
}  // namespace kernel
}  // namespace xe
