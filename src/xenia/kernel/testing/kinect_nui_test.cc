/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <filesystem>
#include <thread>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/base/cvar.h"
#include "xenia/base/memory.h"
#include "xenia/kernel/nui.h"
#include "xenia/kernel/nui/kinect_camera.h"
#include "xenia/kernel/nui/kinect_microphones.h"
#include "xenia/kernel/nui/kinect_view.h"
#include "xenia/kernel/nui/nui_data_store.h"
#include "xenia/kernel/nui/nui_hud.h"

DECLARE_bool(allow_nui_initialization);
DECLARE_string(kinect_mode);
DECLARE_path(kinect_playback_path);

namespace xe::kernel::nui {

TEST_CASE("Kinect preview selects panels and overlays tracked joints",
          "[kernel][kinect]") {
  auto& view = KinectView::Get();
  struct ResetPreview {
    ~ResetPreview() { KinectView::Get().Configure(false, "both", true); }
  } reset;
  view.Configure(true, "both", true);
  std::vector<uint8_t> color(KinectCamera::kColorFrameBytes, 75);
  std::vector<uint8_t> depth(KinectCamera::kDepthFrameBytes, 0xFF);
  view.PublishBayerColor(color.data(), color.size());
  view.PublishPackedDepth(depth.data(), depth.size());
  KinectView::Skeleton players[KinectView::kSkeletonCount] = {};
  players[0].state = 2;
  players[0].joints[0] = {0, 0, 2, 2};
  view.PublishSkeletons(players);

  std::vector<uint8_t> rgba, bmp;
  uint32_t width = 0;
  uint64_t version = 0;
  int tracked = 0;
  auto check = [&](const char* mode, bool skeleton, uint32_t expected_width,
                   int first_pixel, int center_pixel) {
    const uint64_t previous = version;
    view.Configure(true, mode, skeleton);
    REQUIRE(view.CopyPreviewRgba(rgba, width, version, tracked));
    CHECK(version != previous);
    CHECK(tracked == 1);
    REQUIRE(width == expected_width);
    REQUIRE(rgba.size() == width * 240 * 4);
    CHECK(rgba[0] == first_pixel);
    CHECK(rgba[(120 * width + 160) * 4] == center_pixel);
    if (width == 640) {
      CHECK(rgba[320 * 4] == 18);
      CHECK(rgba[(120 * width + 480) * 4] == (skeleton ? 255 : 18));
    }
    REQUIRE(view.EncodePreviewBmp(bmp));
    REQUIRE(bmp.size() == 54 + width * 240 * 3);
    CHECK((bmp[18] | (bmp[19] << 8)) == int(width));
    CHECK(bmp[56] == first_pixel);
  };
  check("both", true, 640, 75, 75);
  check("camera", true, 320, 75, 255);
  check("camera", false, 320, 75, 75);
  check("depth", true, 320, 18, 255);
  check("depth", false, 320, 18, 18);
  check("unknown", false, 640, 75, 75);
}

TEST_CASE("Kinect raw depth and millimeter conversion", "[kernel][kinect]") {
  REQUIRE(KinectRawDepthToMillimeters(2047) == 0);
  REQUIRE(KinectRawDepthToMillimeters(1084) == 0);
  REQUIRE(MillimetersToKinectRawDepth(0) == 2047);

  // Typical play-space distances: 0.8 m to 4.0 m.
  for (uint32_t mm : {800u, 1200u, 2000u, 3000u, 4000u}) {
    const uint16_t raw = MillimetersToKinectRawDepth(mm);
    REQUIRE(raw < 1084);
    const uint16_t roundtrip = KinectRawDepthToMillimeters(raw);
    REQUIRE(std::abs(int(roundtrip) - int(mm)) <= 25);
  }
}

TEST_CASE("Kinect 11-bit depth packing roundtrip", "[kernel][kinect]") {
  constexpr size_t kPixels =
      size_t(KinectCamera::kDepthWidth) * KinectCamera::kDepthHeight;
  std::vector<uint16_t> input(kPixels);
  for (size_t i = 0; i < kPixels; ++i) {
    input[i] = uint16_t((i * 131 + 7) & 0x7FF);
  }
  std::vector<uint8_t> packed(KinectCamera::kDepthFrameBytes);
  std::vector<uint16_t> unpacked(kPixels, 0);

  PackKinectDepth(input.data(), packed.data());
  UnpackKinectDepth(packed.data(), unpacked.data());
  REQUIRE(unpacked == input);
}

TEST_CASE("Kinect simulated motor reports level gravity and tilts",
          "[kernel][kinect]") {
  auto motor = KinectMotor::CreateSimulated();
  REQUIRE(motor != nullptr);
  REQUIRE(motor->SetTilt(0));
  KinectMotor::State state = {};
  REQUIRE(motor->GetState(state));
  REQUIRE(state.accel[0] == 0);
  REQUIRE(state.accel[1] > 700);

  REQUIRE(motor->SetTilt(15));
  REQUIRE(motor->GetState(state));
  REQUIRE(state.status == KinectMotor::TiltStatus::kMoving);
}

TEST_CASE("NuiDataStore persists versioned blobs", "[kernel][kinect]") {
  const auto dir = std::filesystem::temp_directory_path() /
                   "xenia_kinect_nui_data_store_test";
  std::error_code ec;
  std::filesystem::remove_all(dir, ec);

  NuiDataStore store(dir);
  const std::vector<uint8_t> payload = {0xDE, 0xAD, 0xBE, 0xEF, 0x42};
  REQUIRE(store.Write(NuiDataStore::Kind::kNamed, "NuiIdentity", 0x12345678ULL,
                      payload.data(), payload.size()));

  uint64_t version = 0;
  std::vector<uint8_t> read_back;
  REQUIRE(store.Read(NuiDataStore::Kind::kNamed, "NuiIdentity", version,
                     read_back));
  REQUIRE(version == 0x12345678ULL);
  REQUIRE(read_back == payload);

  store.Delete(NuiDataStore::Kind::kNamed, "NuiIdentity");
  REQUIRE_FALSE(store.Read(NuiDataStore::Kind::kNamed, "NuiIdentity", version,
                           read_back));
  std::filesystem::remove_all(dir, ec);
}

TEST_CASE("NuiHud parses big-endian skeleton frame and computes hand cursor",
          "[kernel][kinect]") {
  // 48-byte header + 6 * 448-byte skeletons.
  std::vector<uint8_t> msg(48 + 6 * 448, 0);
  uint8_t* skel = msg.data() + 48;
  xe::store_and_swap<uint32_t>(skel + 0, 2);        // Tracked
  xe::store_and_swap<uint32_t>(skel + 4, 0x1234u);  // Tracking ID

  auto set_joint = [&](int index, float x, float y, float z, uint32_t state) {
    uint8_t* pos = skel + 32 + index * 16;
    xe::store_and_swap<float>(pos + 0, x);
    xe::store_and_swap<float>(pos + 4, y);
    xe::store_and_swap<float>(pos + 8, z);
    xe::store_and_swap<uint32_t>(skel + 352 + index * 4, state);
  };
  set_joint(2, 0.0f, 0.4f, 2.0f, 2);     // Shoulder center
  set_joint(7, -0.2f, 0.2f, 2.0f, 2);    // Left hand
  set_joint(11, 0.25f, 0.25f, 1.5f, 2);  // Right hand (closer -> pointing)

  NuiHud hud;
  hud.OnSkeletonFrame(msg.data(), uint32_t(msg.size()));

  float cx = 0.0f;
  float cy = 0.0f;
  REQUIRE(hud.GetHandCursor(0x1234u, cx, cy));
  REQUIRE(cx == Approx(1.0f).margin(0.01f));
  REQUIRE(cy == Approx(0.5f).margin(0.05f));
}

TEST_CASE("Kinect Guide needs a sustained pose from one player",
          "[kernel][kinect]") {
  std::vector<uint8_t> msg(48 + 6 * 448);
  auto* player = msg.data() + 48;
  xe::store_and_swap<uint32_t>(player, 2);
  xe::store_and_swap<uint32_t>(player + 4, 1);
  auto joint = [&](int index, float x, float y, float z = 2.0f) {
    auto* position = player + 32 + index * 16;
    xe::store_and_swap<float>(position, x);
    xe::store_and_swap<float>(position + 4, y);
    xe::store_and_swap<float>(position + 8, z);
    xe::store_and_swap<uint32_t>(player + 352 + index * 4, 2);
  };
  joint(4, -0.2f, 0.5f);
  joint(7, -0.6f, 0.1f);
  joint(8, 0.2f, 0.5f);
  joint(11, 0.25f, 0.0f);
  NuiHud hud;
  auto frame = [&](int ms) {
    return hud.OnSkeletonFrame(msg.data(), uint32_t(msg.size()),
                               NuiHud::Clock::time_point{} +
                                   std::chrono::milliseconds(ms));
  };
  SECTION("one open until release, including across a dashboard pause") {
    for (int t = 0; t < 800; t += 40) {
      REQUIRE_FALSE(frame(t));
    }
    REQUIRE(frame(800));
    for (int t = 3000; t < 4000; t += 40) {
      REQUIRE_FALSE(frame(t));
    }
    joint(7, -0.2f, 0);
    REQUIRE_FALSE(frame(4200));
    joint(7, -0.6f, 0.1f);
    for (int t = 4300; t < 5100; t += 40) {
      REQUIRE_FALSE(frame(t));
    }
    REQUIRE(frame(5100));
  }
  SECTION("tracking changes and gaps restart a partial hold") {
    for (int t = 0; t < 700; t += 50) {
      REQUIRE_FALSE(frame(t));
    }
    xe::store_and_swap<uint32_t>(player + 4, 2);
    for (int t = 700; t < 1400; t += 50) {
      REQUIRE_FALSE(frame(t));
    }
    REQUIRE_FALSE(frame(1800));
  }
  SECTION("inferred or reaching hands and a raised right arm are ignored") {
    xe::store_and_swap<uint32_t>(player + 352 + 7 * 4, 1);
    for (int t = 0; t < 1000; t += 50) {
      REQUIRE_FALSE(frame(t));
    }
    joint(7, -0.6f, 0.1f, 1.5f);
    for (int t = 1000; t < 2000; t += 50) {
      REQUIRE_FALSE(frame(t));
    }
    joint(7, -0.6f, 0.1f);
    joint(11, 0.6f, 0.1f);
    for (int t = 2000; t < 3000; t += 50) {
      REQUIRE_FALSE(frame(t));
    }
  }
}

TEST_CASE("MicrophoneWindowQueue primes, pops in FIFO order, and caps backlog",
          "[kernel][kinect]") {
  MicrophoneWindowQueue queue;
  MicrophoneWindow out = {};

  auto make_window = [](int16_t tag) {
    MicrophoneWindow w = {};
    w.processed[0] = tag;
    w.microphones[0][0] = int32_t(tag) * 65536;
    return w;
  };

  // Needs 2 windows to prime before Pop succeeds.
  REQUIRE_FALSE(queue.Pop(out));
  queue.Push(make_window(1));
  REQUIRE_FALSE(queue.Pop(out));
  queue.Push(make_window(2));
  REQUIRE(queue.Pop(out));
  REQUIRE(out.processed[0] == 1);
  REQUIRE(queue.Pop(out));
  REQUIRE(out.processed[0] == 2);
  // Emptying un-primes the queue again.
  REQUIRE_FALSE(queue.Pop(out));

  // Pushing 10 items triggers backlog trim at item 16 (7 > kMaxBacklog=6),
  // advancing read_ to leave kPrime=2 items (15, 16), followed by 17, 18, 19.
  for (int16_t i = 10; i < 20; ++i) {
    queue.Push(make_window(i));
  }
  for (int16_t expected = 15; expected < 20; ++expected) {
    REQUIRE(queue.Pop(out));
    REQUIRE(out.processed[0] == expected);
  }
  REQUIRE_FALSE(queue.Pop(out));
}

TEST_CASE("ProbeKinectHardware returns consistent status", "[kinect]") {
  const KinectHardwareStatus status = ProbeKinectHardware();
  REQUIRE((status.model.empty() || status.model == "1414" ||
           status.model == "1473"));
  if (status.motor_1414_present) {
    REQUIRE(status.model == "1414");
  }
  if (status.connected()) {
    REQUIRE(status.camera_present);
    REQUIRE_FALSE(status.model.empty());
  }
}

TEST_CASE("NUIController::IsKinectEnabled honors auto, on, off, and legacy bool",
          "[kernel][kinect]") {
  const std::string prev_mode = cvars::kinect_mode;
  const bool prev_legacy = cvars::allow_nui_initialization;

  cvars::allow_nui_initialization = false;
  cvars::kinect_mode = "on";
  REQUIRE(NUIController::IsKinectEnabled());

  cvars::kinect_mode = "off";
  cvars::allow_nui_initialization = true;
  REQUIRE_FALSE(NUIController::IsKinectEnabled());

  cvars::kinect_mode = "auto";
  cvars::allow_nui_initialization = true;
  REQUIRE(NUIController::IsKinectEnabled());

  cvars::allow_nui_initialization = false;
  REQUIRE(NUIController::IsKinectEnabled() ==
          ProbeKinectHardware().connected());

  cvars::kinect_mode = prev_mode;
  cvars::allow_nui_initialization = prev_legacy;
}

// Hidden by default. Only an explicit [kinect-usb] run opens the sensor.
// Retain counts and timestamps only, never camera images or audio.
TEST_CASE("Kinect USB delivers complete depth and color frames after reopen",
          "[.][kinect-usb]") {
  REQUIRE(cvars::kinect_playback_path.empty());
  const auto status = ProbeKinectHardware();
  REQUIRE(status.camera_present);
  struct Counter {
    std::atomic<unsigned> frames{0};
    uint32_t last_timestamp = 0;
    unsigned bad_frames = 0;

    KinectCamera::FrameCallback Observe(size_t expected) {
      return [this, expected](const uint8_t* data, size_t size,
                              uint32_t timestamp) {
        if (!data || size != expected ||
            (frames.load() && timestamp == last_timestamp)) {
          ++bad_frames;
        }
        last_timestamp = timestamp;
        ++frames;
      };
    }
  };
  for (int session = 1; session <= 2; ++session) {
    CAPTURE(session);
    Counter depth, color;
    auto camera = KinectCamera::Open({});
    REQUIRE(camera);
    REQUIRE(camera->Start(depth.Observe(KinectCamera::kDepthFrameBytes),
                          color.Observe(KinectCamera::kColorFrameBytes)));
    REQUIRE(camera->IsColorStreaming());
    const auto deadline =
        std::chrono::steady_clock::now() + std::chrono::seconds(8);
    while ((depth.frames < 60 || color.frames < 60) &&
           std::chrono::steady_clock::now() < deadline) {
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    camera->Stop();
    std::printf("Kinect %s session %d: depth=%u color=%u invalid=%u\n",
                status.model.c_str(), session, depth.frames.load(),
                color.frames.load(), depth.bad_frames + color.bad_frames);
    CHECK(depth.frames.load() >= 60);
    CHECK(color.frames.load() >= 60);
    CHECK(depth.bad_frames == 0);
    CHECK(color.bad_frames == 0);
    CHECK_FALSE(camera->IsColorStreaming());
  }
}

}  // namespace xe::kernel::nui
