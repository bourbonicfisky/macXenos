/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>

#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <limits>
#include <memory>
#include <thread>
#include <vector>

#include "third_party/catch/include/catch.hpp"
#include "xenia/apu/apu_flags.h"
#include "xenia/apu/audio_workgroup_mac.h"
#include "xenia/apu/conversion.h"
#include "xenia/apu/coreaudio/ac3_spdif_encoder.h"
#include "xenia/apu/coreaudio/coreaudio_audio_driver.h"
#include "xenia/apu/coreaudio/coreaudio_speaker_test.h"
#include "xenia/apu/coreaudio/dialogue_enhancer.h"
#include "xenia/base/byte_order.h"
#include "xenia/base/threading.h"

namespace xe {
namespace apu {
namespace coreaudio {
namespace {

TEST_CASE("FrameRingBuffer FIFO, capacity, wraparound, and clear",
          "[coreaudio]") {
  FrameRingBuffer ring;
  constexpr size_t kSamples = 16;
  std::array<float, AudioDriver::kFrameSamplesMax> in{};
  std::array<float, AudioDriver::kFrameSamplesMax> out{};

  REQUIRE(ring.Size() == 0);
  REQUIRE_FALSE(ring.Pop(out.data(), kSamples));

  // Fill to exact capacity and confirm overflow returns false.
  for (size_t i = 0; i < FrameRingBuffer::kCapacity; ++i) {
    in.fill(static_cast<float>(i + 1));
    REQUIRE(ring.Push(in.data(), kSamples));
  }
  REQUIRE(ring.Size() == FrameRingBuffer::kCapacity);
  REQUIRE_FALSE(ring.Push(in.data(), kSamples));

  // Drain half and push again to verify wraparound.
  for (size_t i = 0; i < FrameRingBuffer::kCapacity / 2; ++i) {
    REQUIRE(ring.Pop(out.data(), kSamples));
    REQUIRE(out[0] == Approx(static_cast<float>(i + 1)));
    REQUIRE(out[kSamples - 1] == Approx(static_cast<float>(i + 1)));
  }
  REQUIRE(ring.Size() == FrameRingBuffer::kCapacity / 2);

  for (size_t i = 0; i < FrameRingBuffer::kCapacity / 2; ++i) {
    in.fill(static_cast<float>(1000 + i));
    REQUIRE(ring.Push(in.data(), kSamples));
  }
  REQUIRE(ring.Size() == FrameRingBuffer::kCapacity);

  ring.Clear();
  REQUIRE(ring.Size() == 0);
  REQUIRE_FALSE(ring.Pop(out.data(), kSamples));
}

TEST_CASE("FrameRingBuffer lock-free SPSC concurrency stress", "[coreaudio]") {
  FrameRingBuffer ring;
  constexpr uint32_t kTotalFrames = 4096;
  constexpr size_t kSamples = AudioDriver::kFrameSamplesMax;
  std::atomic<bool> mismatch{false};

  std::thread producer([&]() {
    std::array<float, kSamples> frame{};
    for (uint32_t i = 0; i < kTotalFrames; ++i) {
      frame[0] = static_cast<float>(i);
      frame[kSamples - 1] = static_cast<float>(i * 3 + 7);
      while (!ring.Push(frame.data(), kSamples)) {
        std::this_thread::yield();
      }
    }
  });

  std::array<float, kSamples> out{};
  for (uint32_t i = 0; i < kTotalFrames; ++i) {
    while (!ring.Pop(out.data(), kSamples)) {
      std::this_thread::yield();
    }
    if (out[0] != static_cast<float>(i) ||
        out[kSamples - 1] != static_cast<float>(i * 3 + 7)) {
      mismatch.store(true, std::memory_order_relaxed);
      break;
    }
  }
  producer.join();
  REQUIRE_FALSE(mismatch.load());
  REQUIRE(ring.Size() == 0);
}

TEST_CASE("DetermineOutputChannels distinguishes true surround from stereo",
          "[coreaudio]") {
  REQUIRE(IsSurroundLayoutTag(kAudioChannelLayoutTag_MPEG_5_1_A));
  REQUIRE(IsSurroundLayoutTag(kAudioChannelLayoutTag_AudioUnit_5_1));
  REQUIRE(IsSurroundLayoutTag(kAudioChannelLayoutTag_MPEG_7_1_C));
  REQUIRE_FALSE(IsSurroundLayoutTag(kAudioChannelLayoutTag_Stereo));
  REQUIRE_FALSE(IsSurroundLayoutTag(kAudioChannelLayoutTag_DiscreteInOrder | 8));
  REQUIRE_FALSE(IsSurroundLayoutTag(kAudioChannelLayoutTag_Unknown));

  // Standard 2ch speakers/headphones.
  DeviceChannelLayoutInfo stereo_dev;
  stereo_dev.output_channels = 2;
  stereo_dev.has_surround_layout = false;
  REQUIRE(DetermineOutputChannels(6, stereo_dev) == 2);
  REQUIRE(DetermineOutputChannels(2, stereo_dev) == 2);

  // 8-channel studio USB interface configured as stereo in Audio MIDI Setup:
  // must NOT output 6ch into unconnected line outs.
  DeviceChannelLayoutInfo studio_stereo;
  studio_stereo.output_channels = 8;
  studio_stereo.has_surround_layout = false;
  studio_stereo.stereo_channels[0] = 1;
  studio_stereo.stereo_channels[1] = 2;
  REQUIRE(DetermineOutputChannels(6, studio_stereo) == 2);

  // 5.1 HDMI receiver.
  DeviceChannelLayoutInfo hdmi_51;
  hdmi_51.output_channels = 6;
  hdmi_51.has_surround_layout = true;
  REQUIRE(DetermineOutputChannels(6, hdmi_51) == 6);
  // Stereo guest stream (e.g. XMP music player) stays stereo.
  REQUIRE(DetermineOutputChannels(2, hdmi_51) == 2);

  // 7.1 receiver.
  DeviceChannelLayoutInfo hdmi_71;
  hdmi_71.output_channels = 8;
  hdmi_71.has_surround_layout = true;
  REQUIRE(DetermineOutputChannels(6, hdmi_71) == 6);
}

TEST_CASE("BuildChannelMap routes stereo and surround speakers accurately",
          "[coreaudio]") {
  SECTION("2ch stereo identity needs no explicit map") {
    DeviceChannelLayoutInfo layout;
    layout.output_channels = 2;
    layout.stereo_channels[0] = 1;
    layout.stereo_channels[1] = 2;
    REQUIRE(BuildChannelMap(2, layout).empty());
  }

  SECTION("Stereo on 8ch studio interface routes only to preferred stereo pair") {
    DeviceChannelLayoutInfo layout;
    layout.output_channels = 8;
    layout.stereo_channels[0] = 3;
    layout.stereo_channels[1] = 4;
    const std::vector<int32_t> expected = {-1, -1, 0, 1, -1, -1, -1, -1};
    REQUIRE(BuildChannelMap(2, layout) == expected);
  }

  SECTION("5.1 MPEG_5_1_A (L R C LFE Ls Rs) matches Xbox 360 order directly") {
    DeviceChannelLayoutInfo layout;
    layout.output_channels = 6;
    layout.has_surround_layout = true;
    layout.channel_labels = {
        kAudioChannelLabel_Left,         kAudioChannelLabel_Right,
        kAudioChannelLabel_Center,       kAudioChannelLabel_LFEScreen,
        kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
    };
    REQUIRE(BuildChannelMap(6, layout).empty());
  }

  SECTION("5.1 MPEG_5_1_B (L R Ls Rs C LFE) remaps to Xbox 360 channels") {
    DeviceChannelLayoutInfo layout;
    layout.output_channels = 6;
    layout.has_surround_layout = true;
    layout.channel_labels = {
        kAudioChannelLabel_Left,          kAudioChannelLabel_Right,
        kAudioChannelLabel_LeftSurround,  kAudioChannelLabel_RightSurround,
        kAudioChannelLabel_Center,        kAudioChannelLabel_LFEScreen,
    };
    const std::vector<int32_t> expected = {0, 1, 4, 5, 2, 3};
    REQUIRE(BuildChannelMap(6, layout) == expected);
  }

  SECTION("7.1 MPEG_7_1_C silences unused rear channels") {
    DeviceChannelLayoutInfo layout;
    layout.output_channels = 8;
    layout.has_surround_layout = true;
    layout.channel_labels = {
        kAudioChannelLabel_Left,
        kAudioChannelLabel_Right,
        kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen,
        kAudioChannelLabel_LeftSurround,
        kAudioChannelLabel_RightSurround,
        kAudioChannelLabel_RearSurroundLeft,
        kAudioChannelLabel_RearSurroundRight,
    };
    const std::vector<int32_t> expected = {0, 1, 2, 3, 4, 5, -1, -1};
    REQUIRE(BuildChannelMap(6, layout) == expected);
  }

  SECTION("7.1 MPEG_7_1_D (L R Rls Rrs Ls Rs C LFE) maps all 6 channels") {
    DeviceChannelLayoutInfo layout;
    layout.output_channels = 8;
    layout.has_surround_layout = true;
    layout.channel_labels = {
        kAudioChannelLabel_Left,
        kAudioChannelLabel_Right,
        kAudioChannelLabel_RearSurroundLeft,
        kAudioChannelLabel_RearSurroundRight,
        kAudioChannelLabel_LeftSurround,
        kAudioChannelLabel_RightSurround,
        kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen,
    };
    const std::vector<int32_t> expected = {0, 1, -1, -1, 4, 5, 2, 3};
    REQUIRE(BuildChannelMap(6, layout) == expected);
  }

  SECTION("5.1 using RearSurroundLeft/Right labels maps surrounds cleanly") {
    DeviceChannelLayoutInfo layout;
    layout.output_channels = 6;
    layout.has_surround_layout = true;
    layout.channel_labels = {
        kAudioChannelLabel_Left,
        kAudioChannelLabel_Right,
        kAudioChannelLabel_Center,
        kAudioChannelLabel_LFEScreen,
        kAudioChannelLabel_RearSurroundLeft,
        kAudioChannelLabel_RearSurroundRight,
    };
    REQUIRE(BuildChannelMap(6, layout).empty());
  }
}

TEST_CASE("5.1 to stereo conversion preserves left/right rear channel polarity",
          "[coreaudio]") {
  constexpr size_t kSamples = 4;
  std::array<float, 6 * kSamples> input_be{};
  std::array<float, 2 * kSamples> output_stereo{};
  std::array<float, 6 * kSamples> output_51{};

  // Channel 4 = Back Left (bl): must fold ONLY into Left output.
  input_be.fill(0.0f);
  for (size_t s = 0; s < kSamples; ++s) {
    input_be[4 * kSamples + s] = xe::byte_swap(1.0f);
  }
  conversion::sequential_6_BE_to_interleaved_2_LE(output_stereo.data(),
                                                  input_be.data(), kSamples);
  for (size_t s = 0; s < kSamples; ++s) {
    REQUIRE(output_stereo[s * 2 + 0] == Approx(1.0f / 2.5f));
    REQUIRE(output_stereo[s * 2 + 1] == Approx(0.0f));
  }

  // Channel 5 = Back Right (br): must fold ONLY into Right output.
  input_be.fill(0.0f);
  for (size_t s = 0; s < kSamples; ++s) {
    input_be[5 * kSamples + s] = xe::byte_swap(1.0f);
  }
  conversion::sequential_6_BE_to_interleaved_2_LE(output_stereo.data(),
                                                  input_be.data(), kSamples);
  for (size_t s = 0; s < kSamples; ++s) {
    REQUIRE(output_stereo[s * 2 + 0] == Approx(0.0f));
    REQUIRE(output_stereo[s * 2 + 1] == Approx(1.0f / 2.5f));
  }

  // 5.1 interleaved passthrough preserves all 6 channels in L R C LFE Ls Rs.
  input_be.fill(0.0f);
  for (size_t ch = 0; ch < 6; ++ch) {
    for (size_t s = 0; s < kSamples; ++s) {
      input_be[ch * kSamples + s] =
          xe::byte_swap(static_cast<float>(ch + 1) * 0.1f);
    }
  }
  conversion::sequential_6_BE_to_interleaved_6_LE(output_51.data(),
                                                  input_be.data(), kSamples);
  for (size_t s = 0; s < kSamples; ++s) {
    for (size_t ch = 0; ch < 6; ++ch) {
      REQUIRE(output_51[s * 6 + ch] ==
              Approx(static_cast<float>(ch + 1) * 0.1f));
    }
  }
}

TEST_CASE("CoreAudioDriver muted live AudioUnit lifecycle and semaphore pacing",
          "[coreaudio]") {
  const auto devices = EnumerateCoreAudioOutputDevices();
  if (devices.empty()) {
    // Headless Mac with no CoreAudio output devices; skip live hardware step.
    WARN("No CoreAudio output devices present; skipping live AudioUnit test");
    return;
  }

  // Keep output strictly silent during automated testing.
  const bool prev_mute = cvars::mute;
  const int32_t prev_vol = cvars::volume;
  cvars::mute = true;
  cvars::volume = 0;

  auto sem = xe::threading::Semaphore::Create(0, 16);
  REQUIRE(sem != nullptr);

  CoreAudioDriver driver(sem.get(), AudioDriver::kFrameFrequencyDefault,
                         AudioDriver::kFrameChannelsDefault, true);
  REQUIRE(driver.Initialize());
  REQUIRE(driver.current_device_id() != kAudioObjectUnknown);
  REQUIRE((driver.output_channels() == 2 || driver.output_channels() == 6));

  // Submit 6 silent guest frames and verify CoreAudio consumes them and
  // releases semaphore permits on the real-time render thread.
  std::array<float, AudioDriver::kFrameSamplesMax> silence{};
  for (int i = 0; i < 6; ++i) {
    driver.SubmitFrame(silence.data());
  }

  int released = 0;
  const auto deadline =
      std::chrono::steady_clock::now() + std::chrono::seconds(2);
  while (released < 6 && std::chrono::steady_clock::now() < deadline) {
    auto res = xe::threading::Wait(sem.get(), false,
                                   std::chrono::milliseconds(100));
    if (res == xe::threading::WaitResult::kSuccess) {
      ++released;
    }
  }
  REQUIRE(released == 6);

  // Verify Pause / Resume / RefreshOutputDevice / Shutdown never hang or crash.
  driver.Pause();
  driver.Resume();
  driver.RefreshOutputDevice();
  std::this_thread::sleep_for(std::chrono::milliseconds(30));
  driver.Shutdown();

  cvars::mute = prev_mute;
  cvars::volume = prev_vol;
}

TEST_CASE("ResolveOutputMode handles auto, stereo, pcm51, and ac3 passthrough",
          "[coreaudio]") {
  REQUIRE(ParseSurroundMode("auto") == SurroundMode::kAuto);
  REQUIRE(ParseSurroundMode("stereo") == SurroundMode::kStereo);
  REQUIRE(ParseSurroundMode("pcm51") == SurroundMode::kPcm51);
  REQUIRE(ParseSurroundMode("5.1") == SurroundMode::kPcm51);
  REQUIRE(ParseSurroundMode("ac3") == SurroundMode::kAc3);
  REQUIRE(ParseSurroundMode("spdif") == SurroundMode::kAc3);
  REQUIRE(ParseSurroundMode("unknown") == SurroundMode::kAuto);

  // 2ch built-in speakers: no surround, no AC-3 passthrough.
  DeviceChannelLayoutInfo speakers;
  speakers.output_channels = 2;
  speakers.has_surround_layout = false;
  speakers.supports_ac3_passthrough = false;
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kAuto, speakers) ==
          ActiveOutputMode::kStereoPcm);
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kPcm51, speakers) ==
          ActiveOutputMode::kStereoPcm);
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kAc3, speakers) ==
          ActiveOutputMode::kStereoPcm);

  // 8ch studio interface configured as stereo in Audio MIDI Setup:
  // Auto stays Stereo, explicit pcm51 forces 5.1 LPCM.
  DeviceChannelLayoutInfo studio;
  studio.output_channels = 8;
  studio.has_surround_layout = false;
  studio.supports_ac3_passthrough = false;
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kAuto, studio) ==
          ActiveOutputMode::kStereoPcm);
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kPcm51, studio) ==
          ActiveOutputMode::kSurround51Pcm);
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kStereo, studio) ==
          ActiveOutputMode::kStereoPcm);

  // 2ch optical S/PDIF / HDMI ARC device exposing IEC 60958 AC-3:
  DeviceChannelLayoutInfo spdif;
  spdif.output_channels = 2;
  spdif.has_surround_layout = false;
  spdif.supports_ac3_passthrough = true;
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kAuto, spdif) ==
          ActiveOutputMode::kStereoPcm);
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kAc3, spdif) ==
          ActiveOutputMode::kAc3SpdifPassthrough);
  // Stereo guest streams (e.g. XMP music player) stay stereo PCM.
  REQUIRE(ResolveOutputMode(2, false, SurroundMode::kAc3, spdif) ==
          ActiveOutputMode::kStereoPcm);

  // 5.1 HDMI AVR supporting both LPCM 5.1 and AC-3 passthrough:
  DeviceChannelLayoutInfo hdmi_avr;
  hdmi_avr.output_channels = 6;
  hdmi_avr.has_surround_layout = true;
  hdmi_avr.supports_ac3_passthrough = true;
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kAuto, hdmi_avr) ==
          ActiveOutputMode::kSurround51Pcm);
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kStereo, hdmi_avr) ==
          ActiveOutputMode::kStereoPcm);
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kPcm51, hdmi_avr) ==
          ActiveOutputMode::kSurround51Pcm);
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kAc3, hdmi_avr) ==
          ActiveOutputMode::kAc3SpdifPassthrough);
}

TEST_CASE("Ac3SpdifEncoder produces valid 6144-byte IEC 61937-3 AC-3 bursts",
          "[coreaudio]") {
  Ac3SpdifEncoder encoder;
  REQUIRE(encoder.Initialize(Ac3SpdifEncoder::kDefaultBitrate));

  auto read_le16 = [](const uint8_t* p) -> uint16_t {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
  };

  // Pre-encoded silent burst must itself be a valid IEC 61937-3 AC-3 frame.
  const auto& silent = encoder.silent_burst();
  REQUIRE(read_le16(silent.data() + 0) == 0xF872);
  REQUIRE(read_le16(silent.data() + 2) == 0x4E1F);
  REQUIRE((read_le16(silent.data() + 4) & 0x001F) == 0x0001);
  // 640 kbps @ 48 kHz = 2560 bytes = 20480 bits per 1536-sample AC-3 frame.
  REQUIRE(read_le16(silent.data() + 6) == 2560 * 8);
  // Byte-swapped AC-3 syncword 0x0B77 sits at bytes 8..9.
  REQUIRE(read_le16(silent.data() + 8) == 0x0B77);

  // Feed 6 Xbox 360 5.1 guest frames (6 x 256 = 1536 samples) with a 440 Hz
  // sine on Center (ch 2) and 880 Hz on Left (ch 0).
  std::array<float, AudioDriver::kFrameSamplesMax> guest_be{};
  std::array<uint8_t, Ac3SpdifEncoder::kSpdifBurstBytes> burst{};
  constexpr double kTwoPi = 6.28318530717958647692;
  bool produced = false;
  for (uint32_t f = 0; f < Ac3SpdifEncoder::kGuestFramesPerBurst; ++f) {
    guest_be.fill(0.0f);
    for (uint32_t s = 0; s < Ac3SpdifEncoder::kGuestFrameSamples; ++s) {
      const double t =
          double(f * Ac3SpdifEncoder::kGuestFrameSamples + s) / 48000.0;
      guest_be[0 * 256 + s] =
          xe::byte_swap(static_cast<float>(0.35 * std::sin(kTwoPi * 880.0 * t)));
      guest_be[2 * 256 + s] =
          xe::byte_swap(static_cast<float>(0.50 * std::sin(kTwoPi * 440.0 * t)));
    }
    const bool ready = encoder.PushGuestFrameBE(guest_be.data(), 1.0f, false,
                                                &burst);
    if (f + 1 < Ac3SpdifEncoder::kGuestFramesPerBurst) {
      REQUIRE_FALSE(ready);
    } else {
      REQUIRE(ready);
      produced = true;
    }
  }
  REQUIRE(produced);
  REQUIRE(read_le16(burst.data() + 0) == 0xF872);
  REQUIRE(read_le16(burst.data() + 2) == 0x4E1F);
  REQUIRE((read_le16(burst.data() + 4) & 0x001F) == 0x0001);
  REQUIRE(read_le16(burst.data() + 6) == 2560 * 8);
  REQUIRE(read_le16(burst.data() + 8) == 0x0B77);
  // Remainder after 8-byte header + 2560-byte payload must be zero-padded.
  for (size_t i = 8 + 2560; i < burst.size(); ++i) {
    REQUIRE(burst[i] == 0);
  }

  // Muted feed also produces a valid silent IEC 61937-3 AC-3 burst.
  for (uint32_t f = 0; f < Ac3SpdifEncoder::kGuestFramesPerBurst; ++f) {
    const bool ready =
        encoder.PushGuestFrameBE(guest_be.data(), 1.0f, true, &burst);
    REQUIRE(ready == (f + 1 == Ac3SpdifEncoder::kGuestFramesPerBurst));
  }
  REQUIRE(read_le16(burst.data() + 0) == 0xF872);
  REQUIRE(read_le16(burst.data() + 8) == 0x0B77);

  // SpdifBurstRingBuffer FIFO & wraparound check.
  SpdifBurstRingBuffer ring;
  REQUIRE(ring.Size() == 0);
  for (size_t i = 0; i < SpdifBurstRingBuffer::kCapacity; ++i) {
    burst[0] = static_cast<uint8_t>(i);
    REQUIRE(ring.Push(burst));
  }
  REQUIRE_FALSE(ring.Push(burst));
  SpdifBurstRingBuffer::Burst out{};
  for (size_t i = 0; i < SpdifBurstRingBuffer::kCapacity; ++i) {
    REQUIRE(ring.Pop(&out));
    REQUIRE(out[0] == static_cast<uint8_t>(i));
  }
  REQUIRE(ring.Size() == 0);
}

TEST_CASE("Custom 5.1 CoreAudio channel map parsing and routing",
          "[coreaudio]") {
  // Disabled / default / malformed strings stay disabled.
  REQUIRE_FALSE(ParseCustomChannelMap("auto").enabled);
  REQUIRE_FALSE(ParseCustomChannelMap("").enabled);
  REQUIRE_FALSE(ParseCustomChannelMap("off").enabled);
  REQUIRE_FALSE(ParseCustomChannelMap("1,2,3").enabled);
  REQUIRE_FALSE(ParseCustomChannelMap("1,2,3,4,5,6,7").enabled);
  REQUIRE_FALSE(ParseCustomChannelMap("1,2,foo,4,5,6").enabled);
  REQUIRE_FALSE(ParseCustomChannelMap("1,2,-1,4,5,6").enabled);

  // Valid 8-channel interface routing to Line Outs 3..8.
  const CustomChannelMap map_3_to_8 = ParseCustomChannelMap("3, 4, 5, 6, 7, 8");
  REQUIRE(map_3_to_8.enabled);
  REQUIRE(map_3_to_8.hw_channels == std::array<uint32_t, 6>{3, 4, 5, 6, 7, 8});
  const std::vector<int32_t> expected_8ch = {-1, -1, 0, 1, 2, 3, 4, 5};
  REQUIRE(BuildCustomChannelMap(map_3_to_8, 8) == expected_8ch);

  // 4.0 quadraphonic setup on a 4-channel interface (Center & LFE muted).
  const CustomChannelMap quad = ParseCustomChannelMap("1,2,0,0,3,4");
  REQUIRE(quad.enabled);
  const std::vector<int32_t> expected_4ch = {0, 1, 4, 5};
  REQUIRE(BuildCustomChannelMap(quad, 4) == expected_4ch);

  // Out-of-range channel numbers are ignored cleanly without crashing.
  const CustomChannelMap oob = ParseCustomChannelMap("1,2,9,10,3,4");
  REQUIRE(oob.enabled);
  REQUIRE(BuildCustomChannelMap(oob, 4) == expected_4ch);

  // ResolveOutputMode honors custom map on 4ch / 8ch interfaces under auto or
  // pcm51, while respecting explicit stereo and ac3 modes.
  DeviceChannelLayoutInfo quad_iface;
  quad_iface.output_channels = 4;
  quad_iface.has_surround_layout = false;
  quad_iface.supports_ac3_passthrough = false;
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kAuto, quad_iface, quad) ==
          ActiveOutputMode::kSurround51Pcm);
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kPcm51, quad_iface, quad) ==
          ActiveOutputMode::kSurround51Pcm);
  REQUIRE(ResolveOutputMode(6, true, SurroundMode::kStereo, quad_iface, quad) ==
          ActiveOutputMode::kStereoPcm);
}

TEST_CASE("AudioWorkgroupMember follows the output device", "[coreaudio]") {
  if (EnumerateCoreAudioOutputDevices().empty()) {
    WARN("No CoreAudio output devices present; skipping workgroup test");
    return;
  }
  const bool prev_mute = cvars::mute;
  cvars::mute = true;
  auto sem = xe::threading::Semaphore::Create(0, 16);
  // On a thread of its own: it becomes a real-time one. The drivers are too
  // large for its stack.
  std::array<bool, 5> joined{};
  std::thread([&] {
    AudioWorkgroupMember member("test");
    member.Update();
    joined[0] = member.joined();
    auto first = std::make_unique<CoreAudioDriver>(sem.get());
    first->Initialize();
    member.Update();
    joined[1] = member.joined();
    {
      auto second = std::make_unique<CoreAudioDriver>(sem.get());
      second->Initialize();
      member.Update();
      joined[2] = member.joined();
    }
    // The second output has closed; the first is still open.
    member.Update();
    joined[3] = member.joined();
    first->Shutdown();
    member.Update();
    joined[4] = member.joined();
  }).join();
  cvars::mute = prev_mute;
  REQUIRE(joined == std::array<bool, 5>{false, true, true, true, false});
}

TEST_CASE("CoreAudioSpeakerTest rotates silently and stops cleanly",
          "[coreaudio]") {
  if (EnumerateCoreAudioOutputDevices().empty()) {
    WARN("No CoreAudio output devices present; skipping speaker test");
    return;
  }

  // Keep output strictly silent during automated testing.
  const bool prev_mute = cvars::mute;
  const int32_t prev_vol = cvars::volume;
  cvars::mute = true;
  cvars::volume = 0;

  CoreAudioSpeakerTest test;
  REQUIRE_FALSE(test.status().running);
  REQUIRE(test.status().active_channel == -1);

  // Fast 30 ms/speaker full silent cycle through all active speakers.
  REQUIRE(test.Start(30));
  bool saw_active = false;
  const auto deadline =
      std::chrono::steady_clock::now() + std::chrono::seconds(3);
  while (std::chrono::steady_clock::now() < deadline) {
    const auto st = test.status();
    if (st.running && st.active_channel >= 0) {
      saw_active = true;
    }
    if (!st.running && saw_active) {
      break;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }
  REQUIRE(saw_active);
  REQUIRE_FALSE(test.status().running);
  REQUIRE(test.status().active_channel == -1);
  REQUIRE(test.status().output_mode != SpeakerTestMode::kNone);
  test.ClearResult();
  REQUIRE(test.status().output_mode == SpeakerTestMode::kNone);

  // Verify mid-flight cancellation stops cleanly without hanging.
  REQUIRE(test.Start(1000));
  std::this_thread::sleep_for(std::chrono::milliseconds(40));
  test.Stop(true);
  REQUIRE_FALSE(test.status().running);
  REQUIRE(test.status().active_channel == -1);
  REQUIRE(test.status().output_mode == SpeakerTestMode::kNone);

  cvars::mute = prev_mute;
  cvars::volume = prev_vol;
}

TEST_CASE("CoreAudioSpeakerTest aligns AC-3 pre-roll and trail to 6-frame bursts",
          "[coreaudio]") {
  constexpr uint32_t kBatch = Ac3SpdifEncoder::kGuestFramesPerBurst;
  const uint32_t pre_roll = CoreAudioSpeakerTest::Ac3PreRollGuestFrames();
  REQUIRE(pre_roll >= 132);  // >= ~700 ms at 48 kHz (256 samples/frame)
  REQUIRE(pre_roll % kBatch == 0);
  REQUIRE(CoreAudioSpeakerTest::Ac3PreRollGuestFrames(0) == kBatch);

  const uint32_t ac3_trail = CoreAudioSpeakerTest::TrailingSilentGuestFrames(true);
  REQUIRE(ac3_trail >= kBatch * 2u);
  REQUIRE(ac3_trail % kBatch == 0);
  REQUIRE(CoreAudioSpeakerTest::TrailingSilentGuestFrames(false) == 4u);
}

TEST_CASE("ParseDialogueEnhanceLevel parses valid and fallback values",
          "[coreaudio]") {
  REQUIRE(ParseDialogueEnhanceLevel("off") == DialogueEnhanceLevel::kOff);
  REQUIRE(ParseDialogueEnhanceLevel("OFF") == DialogueEnhanceLevel::kOff);
  REQUIRE(ParseDialogueEnhanceLevel(" low ") == DialogueEnhanceLevel::kLow);
  REQUIRE(ParseDialogueEnhanceLevel("Medium") == DialogueEnhanceLevel::kMedium);
  REQUIRE(ParseDialogueEnhanceLevel("med") == DialogueEnhanceLevel::kMedium);
  REQUIRE(ParseDialogueEnhanceLevel("HIGH") == DialogueEnhanceLevel::kHigh);
  REQUIRE(ParseDialogueEnhanceLevel("1") == DialogueEnhanceLevel::kLow);
  REQUIRE(ParseDialogueEnhanceLevel("2") == DialogueEnhanceLevel::kMedium);
  REQUIRE(ParseDialogueEnhanceLevel("3") == DialogueEnhanceLevel::kHigh);
  REQUIRE(ParseDialogueEnhanceLevel("") == DialogueEnhanceLevel::kOff);
  REQUIRE(ParseDialogueEnhanceLevel("bogus") == DialogueEnhanceLevel::kOff);

  REQUIRE(std::string(DialogueEnhanceLevelToString(
              DialogueEnhanceLevel::kOff)) == "off");
  REQUIRE(std::string(DialogueEnhanceLevelToString(
              DialogueEnhanceLevel::kLow)) == "low");
  REQUIRE(std::string(DialogueEnhanceLevelToString(
              DialogueEnhanceLevel::kMedium)) == "medium");
  REQUIRE(std::string(DialogueEnhanceLevelToString(
              DialogueEnhanceLevel::kHigh)) == "high");
}

TEST_CASE("DialogueEnhancer boosts centre with presence EQ and soft limiting",
          "[coreaudio]") {
  constexpr double kTwoPi = 6.28318530717958647692;
  constexpr uint32_t kRate = 48000;
  constexpr size_t kSamples = 1024;

  auto measure_rms = [](DialogueEnhanceLevel level, double freq_hz,
                        float amplitude) {
    DialogueEnhancer enhancer(kRate);
    double sum_sq = 0.0;
    // Skip first 128 samples so the biquad settles to steady state.
    constexpr size_t kWarmup = 128;
    for (size_t i = 0; i < kSamples; ++i) {
      const float x =
          amplitude * static_cast<float>(std::sin(kTwoPi * freq_hz * i / kRate));
      const float y = enhancer.ProcessCentreSample(x, level);
      REQUIRE(std::isfinite(y));
      REQUIRE(std::fabs(y) <= 1.0f);
      if (i >= kWarmup) {
        sum_sq += double(y) * double(y);
      }
    }
    return std::sqrt(sum_sq / double(kSamples - kWarmup));
  };

  SECTION("Off is bit-exact pass-through") {
    DialogueEnhancer enhancer(kRate);
    for (float s : {-0.99f, -0.5f, 0.0f, 0.25f, 0.99f}) {
      REQUIRE(enhancer.ProcessCentreSample(s, DialogueEnhanceLevel::kOff) == s);
    }
  }

  SECTION("Low, Medium, High produce monotonically stronger centre gain") {
    const double rms_off = measure_rms(DialogueEnhanceLevel::kOff, 400.0, 0.05f);
    const double rms_low = measure_rms(DialogueEnhanceLevel::kLow, 400.0, 0.05f);
    const double rms_med =
        measure_rms(DialogueEnhanceLevel::kMedium, 400.0, 0.05f);
    const double rms_high =
        measure_rms(DialogueEnhanceLevel::kHigh, 400.0, 0.05f);

    REQUIRE(rms_low > rms_off * 1.30);
    REQUIRE(rms_med > rms_low * 1.30);
    REQUIRE(rms_high > rms_med * 1.30);
  }

  SECTION("2.4 kHz vocal presence band gets extra boost over 120 Hz bass") {
    const double bass_ratio =
        measure_rms(DialogueEnhanceLevel::kMedium, 120.0, 0.05f) /
        measure_rms(DialogueEnhanceLevel::kOff, 120.0, 0.05f);
    const double vocal_ratio =
        measure_rms(DialogueEnhanceLevel::kMedium, 2400.0, 0.05f) /
        measure_rms(DialogueEnhanceLevel::kOff, 2400.0, 0.05f);
    // Medium: +6 dB (~2.0x) broadband, plus +3 dB (~1.41x) at 2.4 kHz (~2.82x).
    REQUIRE(bass_ratio == Approx(2.0).margin(0.15));
    REQUIRE(vocal_ratio > bass_ratio * 1.30);
    REQUIRE(vocal_ratio == Approx(2.82).margin(0.20));
  }

  SECTION("SoftLimit is transparent below knee and bounded above knee") {
    REQUIRE(DialogueEnhancer::SoftLimit(0.0f) == 0.0f);
    REQUIRE(DialogueEnhancer::SoftLimit(0.5f) == 0.5f);
    REQUIRE(DialogueEnhancer::SoftLimit(-0.85f) == -0.85f);
    const float warm = DialogueEnhancer::SoftLimit(1.0f);
    REQUIRE(warm > 0.85f);
    REQUIRE(warm < 1.0f);
    const float hot = DialogueEnhancer::SoftLimit(3.5f);
    REQUIRE(hot > 0.85f);
    REQUIRE(hot <= 1.0f);
    const float neg_hot = DialogueEnhancer::SoftLimit(-4.0f);
    REQUIRE(neg_hot < -0.85f);
    REQUIRE(neg_hot >= -1.0f);
    REQUIRE(DialogueEnhancer::SoftLimit(std::numeric_limits<float>::quiet_NaN()) ==
            0.0f);
    REQUIRE(DialogueEnhancer::SoftLimit(std::numeric_limits<float>::infinity()) ==
            0.0f);
  }

  SECTION("ProcessInterleaved6 leaves non-centre channels untouched") {
    constexpr size_t kFrames = 256;
    std::vector<float> buf(kFrames * 6, 0.0f);
    for (size_t i = 0; i < kFrames; ++i) {
      buf[i * 6 + 0] = 0.11f;
      buf[i * 6 + 1] = -0.22f;
      buf[i * 6 + 2] =
          0.1f * static_cast<float>(std::sin(kTwoPi * 2400.0 * i / kRate));
      buf[i * 6 + 3] = 0.33f;
      buf[i * 6 + 4] = -0.44f;
      buf[i * 6 + 5] = 0.55f;
    }
    const std::vector<float> orig = buf;

    DialogueEnhancer enhancer(kRate);
    enhancer.ProcessInterleaved6(buf.data(), kFrames,
                                 DialogueEnhanceLevel::kHigh);
    double orig_c_sq = 0.0;
    double out_c_sq = 0.0;
    for (size_t i = 0; i < kFrames; ++i) {
      REQUIRE(buf[i * 6 + 0] == orig[i * 6 + 0]);
      REQUIRE(buf[i * 6 + 1] == orig[i * 6 + 1]);
      REQUIRE(buf[i * 6 + 3] == orig[i * 6 + 3]);
      REQUIRE(buf[i * 6 + 4] == orig[i * 6 + 4]);
      REQUIRE(buf[i * 6 + 5] == orig[i * 6 + 5]);
      REQUIRE(std::fabs(buf[i * 6 + 2]) <= 1.0f);
      orig_c_sq += double(orig[i * 6 + 2]) * double(orig[i * 6 + 2]);
      out_c_sq += double(buf[i * 6 + 2]) * double(buf[i * 6 + 2]);
    }
    REQUIRE(std::sqrt(out_c_sq) > std::sqrt(orig_c_sq) * 3.0);
  }

  SECTION("Stereo downmix boosts centre dialogue and soft-limits hot mixes") {
    constexpr size_t kFrames = 256;
    std::array<float, kFrames * 6> guest_be{};
    for (size_t i = 0; i < kFrames; ++i) {
      const float tone =
          0.1f * static_cast<float>(std::sin(kTwoPi * 2400.0 * i / kRate));
      guest_be[2 * kFrames + i] = xe::byte_swap(tone);
    }

    std::array<float, kFrames * 2> stereo_off{};
    std::array<float, kFrames * 2> stereo_med{};
    DialogueEnhancer enhancer(kRate);
    enhancer.Downmix6BEToInterleaved2LE(stereo_off.data(), guest_be.data(),
                                        kFrames, DialogueEnhanceLevel::kOff);
    enhancer.Downmix6BEToInterleaved2LE(stereo_med.data(), guest_be.data(),
                                        kFrames, DialogueEnhanceLevel::kMedium);

    double off_sq = 0.0;
    double med_sq = 0.0;
    for (size_t i = 0; i < kFrames; ++i) {
      // Centre-only input should stay symmetric between L and R.
      REQUIRE(stereo_med[i * 2] == Approx(stereo_med[i * 2 + 1]).margin(1e-6f));
      off_sq += double(stereo_off[i * 2]) * double(stereo_off[i * 2]);
      med_sq += double(stereo_med[i * 2]) * double(stereo_med[i * 2]);
    }
    REQUIRE(std::sqrt(med_sq) > std::sqrt(off_sq) * 2.2);

    // Hot full-scale mix across all channels + High dialogue enhance must stay
    // strictly within [-1.0, 1.0].
    for (size_t ch = 0; ch < 6; ++ch) {
      for (size_t i = 0; i < kFrames; ++i) {
        guest_be[ch * kFrames + i] = xe::byte_swap(0.95f);
      }
    }
    std::array<float, kFrames * 2> stereo_hot{};
    enhancer.Downmix6BEToInterleaved2LE(stereo_hot.data(), guest_be.data(),
                                        kFrames, DialogueEnhanceLevel::kHigh);
    for (float s : stereo_hot) {
      REQUIRE(std::isfinite(s));
      REQUIRE(std::fabs(s) <= 1.0f);
    }
  }

  SECTION("Ac3SpdifEncoder accepts DialogueEnhancer without error") {
    Ac3SpdifEncoder encoder;
    REQUIRE(encoder.Initialize());
    DialogueEnhancer enhancer(Ac3SpdifEncoder::kSampleRate);
    std::array<float, Ac3SpdifEncoder::kGuestFrameSamples * 6> guest_be{};
    for (size_t i = 0; i < Ac3SpdifEncoder::kGuestFrameSamples; ++i) {
      const float tone =
          0.25f * static_cast<float>(std::sin(
                      kTwoPi * 2400.0 * i / Ac3SpdifEncoder::kSampleRate));
      guest_be[2 * Ac3SpdifEncoder::kGuestFrameSamples + i] =
          xe::byte_swap(tone);
    }
    std::array<uint8_t, Ac3SpdifEncoder::kSpdifBurstBytes> burst{};
    bool produced = false;
    for (uint32_t f = 0; f < Ac3SpdifEncoder::kGuestFramesPerBurst; ++f) {
      produced = encoder.PushGuestFrameBE(guest_be.data(), 1.0f, false, &burst,
                                          &enhancer,
                                          DialogueEnhanceLevel::kHigh);
    }
    REQUIRE(produced);
    // IEC 61937-3 AC-3 sync header Pa=0xF872, Pb=0x4E1F (LE16).
    REQUIRE(burst[0] == 0x72);
    REQUIRE(burst[1] == 0xF8);
    REQUIRE(burst[2] == 0x1F);
    REQUIRE(burst[3] == 0x4E);
  }
}

}  // namespace
}  // namespace coreaudio
}  // namespace apu
}  // namespace xe
