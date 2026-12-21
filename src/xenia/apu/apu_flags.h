/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2013 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APU_APU_FLAGS_H_
#define XENIA_APU_APU_FLAGS_H_

#include "xenia/base/cvar.h"
DECLARE_bool(mute)
DECLARE_int32(volume)
DECLARE_string(audio_output_device)
DECLARE_string(audio_surround_mode)
DECLARE_string(audio_channel_map)
DECLARE_string(audio_dialogue_enhance)
DECLARE_string(mic_input_device)
DECLARE_string(mic_input_device_2)
DECLARE_int32(mic_input_channel)

#endif  // XENIA_APU_APU_FLAGS_H_
