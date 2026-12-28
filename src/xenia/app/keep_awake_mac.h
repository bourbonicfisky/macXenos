/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APP_KEEP_AWAKE_MAC_H_
#define XENIA_APP_KEEP_AWAKE_MAC_H_

namespace xe {
namespace app {

// While on, neither the display nor the Mac goes to sleep for want of
// keyboard and mouse input (a controller does not count as any), and macOS
// does not slow the app's timers down. UI thread only.
void SetKeepAwake(bool on);

}  // namespace app
}  // namespace xe

#endif  // XENIA_APP_KEEP_AWAKE_MAC_H_
