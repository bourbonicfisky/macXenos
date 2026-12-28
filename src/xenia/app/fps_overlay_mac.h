/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_APP_FPS_OVERLAY_MAC_H_
#define XENIA_APP_FPS_OVERLAY_MAC_H_

#include <functional>
#include <string>

namespace xe {
namespace app {

// Click-through native Cocoa FPS badge overlaid above the Metal game view.
//
// Unlike an ImGuiDialog, this does not register a Presenter::UIDrawer, so the
// Metal presenter stays on its direct guest-output path (avoiding UI-thread
// paint stalls while show_fps is on).
class FpsOverlayMac {
 public:
  // `container_view` is MacWindow::native_container_view() (NSView*),
  // `game_view` is MacWindow::native_game_view() (NSView*).
  // `sample_text` is polled on the main thread every ~0.5 s; returning an empty
  // string hides the badge (e.g. while no title is running or Blades is open).
  FpsOverlayMac(void* container_view, void* game_view,
                std::function<std::string()> sample_text);
  ~FpsOverlayMac();

  FpsOverlayMac(const FpsOverlayMac&) = delete;
  FpsOverlayMac& operator=(const FpsOverlayMac&) = delete;

  // Immediately polls `sample_text` (e.g. when the dashboard opens or closes).
  void RefreshNow();

 private:
  void* impl_ = nullptr;  // XeniaFpsHudHost*
};

}  // namespace app
}  // namespace xe

#endif  // XENIA_APP_FPS_OVERLAY_MAC_H_
