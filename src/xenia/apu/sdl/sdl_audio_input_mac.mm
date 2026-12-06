/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#import <AVFoundation/AVFoundation.h>

#include <atomic>

#include "xenia/apu/sdl/sdl_audio_input.h"
#include "xenia/base/logging.h"

namespace xe {
namespace apu {
namespace sdl {

MacMicPermission CheckAndRequestMacMicrophonePermission() {
  const AVAuthorizationStatus status =
      [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
  switch (status) {
    case AVAuthorizationStatusAuthorized:
      return MacMicPermission::kAuthorized;
    case AVAuthorizationStatusNotDetermined: {
      // Request asynchronously so coreaudiod never blocks AudioQueueStart
      // (which shares AudioQueueXPC_Bridge with playback audio!) while waiting
      // for the user to respond to macOS's permission sheet.
      static std::atomic<bool> request_in_flight{false};
      bool expected = false;
      if (request_in_flight.compare_exchange_strong(expected, true)) {
        XELOGI("SDLAudioInput: requesting macOS microphone permission");
        [AVCaptureDevice
            requestAccessForMediaType:AVMediaTypeAudio
                    completionHandler:^(BOOL granted) {
                      XELOGI("SDLAudioInput: macOS microphone permission {}",
                             granted ? "granted" : "denied");
                      request_in_flight.store(false);
                    }];
      }
      return MacMicPermission::kPending;
    }
    case AVAuthorizationStatusDenied:
    case AVAuthorizationStatusRestricted:
    default:
      return MacMicPermission::kDenied;
  }
}

}  // namespace sdl
}  // namespace apu
}  // namespace xe
