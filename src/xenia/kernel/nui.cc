/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/nui.h"

#include <chrono>
#include <mutex>
#include <string>

#include "xenia/base/assert.h"
#include "xenia/base/cvar.h"
#include "xenia/base/utf8.h"
#include "xenia/kernel/kernel_state.h"
#include "xenia/kernel/nui/kinect_camera.h"
#include "xenia/xbox.h"

DEFINE_string(
    kinect_mode, "auto",
    "Xbox 360 Kinect (NUI) mode: auto (enable automatically when a USB Kinect "
    "sensor is connected), on (always enabled), or off (always disabled).",
    "Kernel");

DEFINE_bool(
    allow_nui_initialization, false,
    "Legacy override to always enable Xbox 360 Kinect (NUI) support even when "
    "kinect_mode is auto. Prefer kinect_mode = auto/on/off.",
    "Kernel");

namespace xe {
namespace kernel {

NUIController::NUIController() {}

bool NUIController::IsKinectEnabled() {
  const std::string mode = xe::utf8::lower_ascii(cvars::kinect_mode);
  if (mode == "off" || mode == "false" || mode == "0") {
    return false;
  }
  if (mode == "on" || mode == "true" || mode == "1" ||
      cvars::allow_nui_initialization) {
    return true;
  }
  // "auto" (default): enable automatically whenever a USB Kinect sensor is
  // connected, cached with a 2-second TTL so game-loop checks stay cheap.
  static std::mutex probe_mutex;
  static std::chrono::steady_clock::time_point last_probe{};
  static bool cached_connected = false;
  static bool has_probed = false;
  const auto now = std::chrono::steady_clock::now();
  std::lock_guard<std::mutex> lock(probe_mutex);
  if (!has_probed || (now - last_probe) >= std::chrono::seconds(2)) {
    cached_connected = nui::ProbeKinectHardware().connected();
    last_probe = now;
    has_probed = true;
  }
  return cached_connected;
}

bool NUIController::NuiInitialized() {
  if (IsKinectEnabled()) {
    return true;
  }
  const std::string mode = xe::utf8::lower_ascii(cvars::kinect_mode);
  if (mode == "off" || mode == "false" || mode == "0") {
    return false;
  }
  return (KernelState::shared()->xconfig()->ReadSetting<uint32_t>(
              X_CONFIG_CATEGORY::XCONFIG_USER_CATEGORY,
              XCONFIG_USER_RETAIL_FLAGS) &
          X_RETAIL_FLAGS::KinectInitialized) != 0;
}

uint32_t NUIController::GetNUIDataPtr() { return nui_data_ptr; }
char NUIController::GetUnknown2() { return nui_unknown_2; }
void NUIController::SetTiltCallback(uint32_t callback) {
  tilt_callback_ = callback;
}
void NUIController::SetEngagedTrackingId(uint32_t tracking_id) {
  engaged_tracking_id = tracking_id;
}
uint32_t NUIController::GetEngagedTrackingId() { return engaged_tracking_id; }
uint32_t NUIController::GetInitFlags() { return init_flags_; }
void NUIController::SetInitFlags(uint32_t flags) { init_flags_ = flags; }

uint64_t NUIController::GetNUIVersion(uint32_t index) {
  if (index > 1) {
    assert_always();
    return 0;
  }
  return nui_versions_[index];
}

void NUIController::SetNUIVersion(uint64_t version, uint32_t index) {
  if (index > 1) {
    assert_always();
    return;
  }
  nui_versions_[index] = version;
}

uint64_t NUIController::GetSessionId() { return session_id; }
void NUIController::SetSessionId(uint64_t id) { session_id = id; }

uint32_t NUIController::NuiHudCheck(uint64_t tracking_id) {
  if (!GetNUIDataPtr() || !GetUnknown2() || !NuiInitialized()) {
    return X_ERROR_ACCESS_DENIED;
  }
  if (tracking_id) {
    SetEngagedTrackingId(static_cast<uint32_t>(tracking_id));
  }
  return X_ERROR_SUCCESS;
}

}  // namespace kernel
}  // namespace xe
