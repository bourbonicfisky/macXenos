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
