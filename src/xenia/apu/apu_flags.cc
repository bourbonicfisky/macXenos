/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2013 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/apu/apu_flags.h"

DEFINE_bool(mute, false, "Mutes all audio output.", "APU")
DEFINE_int32(volume, 100,
             "Game sound volume, in percent (0 to 100). Applied on top of the "
             "game's own volume, without touching the host's.",
             "APU");
DEFINE_string(
    audio_output_device, "default",
    "Host audio output device for game sound.\n"
    "Use: [default, <device name>]\n"
    " default: Use your Mac's current system default output device.\n"
    " <device name>: Use a specific audio output device by name.",
    "APU");
DEFINE_string(
    audio_surround_mode, "auto",
    "Surround sound output mode for CoreAudio on macOS.\n"
    "Use: [auto, stereo, pcm51, ac3]\n"
    " auto: Match the output device's speaker layout (5.1 LPCM on surround "
    "HDMI/USB devices, stereo otherwise).\n"
    " stereo: Always fold 5.1 game audio down to 2.0 stereo.\n"
    " pcm51: Output discrete 5.1 uncompressed LPCM over HDMI/eARC or "
    "multichannel USB audio interfaces.\n"
    " ac3: Real-time Dolby Digital 5.1 (AC-3 over IEC 61937) bitstream "
    "passthrough for optical S/PDIF, HDMI ARC, and compatible receivers.",
    "APU");
DEFINE_string(
    audio_channel_map, "auto",
    "Optional custom 5.1 speaker-to-CoreAudio output channel map on macOS.\n"
    "Use: [auto, <FL,FR,C,LFE,BL,BR>]\n"
    " auto: Route channels automatically from the device's speaker layout.\n"
    " <FL,FR,C,LFE,BL,BR>: Six comma-separated 1-based CoreAudio hardware "
    "output channel numbers (0 mutes that speaker), e.g. \"1,2,3,4,5,6\" or "
    "\"3,4,5,6,7,8\".",
    "APU");
DEFINE_string(
    audio_dialogue_enhance, "off",
    "Dialogue enhancement for CoreAudio on macOS (centre-channel boost plus "
    "1-4 kHz vocal presence EQ with soft limiting).\n"
    "Use: [off, low, medium, high]\n"
    " off: Unmodified game mix (default).\n"
    " low: Gentle boost (+3 dB centre, +1.5 dB vocal presence).\n"
    " medium: Moderate boost (+6 dB centre, +3 dB vocal presence).\n"
    " high: Strong boost (+9 dB centre, +4.5 dB vocal presence).",
    "APU");
DEFINE_string(
    mic_input_device, "auto",
    "Host audio input device for USB microphone games (e.g. Rock Band, Guitar "
    "Hero).\n"
    "Use: [auto, none, default, <device name>]\n"
    " auto: Automatically uses a connected Xbox 360 / Rock Band / Guitar Hero "
    "USB microphone.\n"
    " none: Disable microphone input.\n"
    " default: Use your Mac's current system default input device.\n"
    " <device name>: Use a specific audio input device by name.",
    "APU");
DEFINE_string(
    mic_input_device_2, "auto",
    "Host audio input device for the second USB microphone slot.\n"
    "Use: [auto, none, default, <device name>]",
    "APU");
DEFINE_int32(
    mic_input_channel, 1,
    "Input channel (1-based) to capture from multi-channel audio interfaces "
    "(e.g. EVO 4, Scarlett). Use 0 to mix all channels.",
    "APU");
