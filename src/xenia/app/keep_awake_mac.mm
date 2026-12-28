/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/app/keep_awake_mac.h"

#import <Foundation/Foundation.h>

#include "xenia/base/logging.h"

namespace xe {
namespace app {

void SetKeepAwake(bool on) {
  static id<NSObject> activity = nil;
  if (on == (activity != nil)) {
    return;
  }
  @autoreleasepool {
    if (on) {
      activity = [NSProcessInfo.processInfo
          beginActivityWithOptions:NSActivityUserInteractive |
                                   NSActivityIdleDisplaySleepDisabled
                            reason:@"Playing a game"];
#if !__has_feature(objc_arc)
      [activity retain];
#endif
    } else {
      [NSProcessInfo.processInfo endActivity:activity];
#if !__has_feature(objc_arc)
      [activity release];
#endif
      activity = nil;
    }
  }
  XELOGI("Display sleep: {}", on ? "held off while the game runs" : "allowed");
}

}  // namespace app
}  // namespace xe
