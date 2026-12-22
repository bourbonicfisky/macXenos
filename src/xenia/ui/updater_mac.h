/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_UI_UPDATER_MAC_H_
#define XENIA_UI_UPDATER_MAC_H_

#ifdef __OBJC__
@class NSString;
// The latest Sparkle check can precede creation of the preferences web view.
extern NSString* const XeMacUpdateCheck;
#endif

namespace xe {
namespace ui {

// App updates through Sparkle (macOS). Sparkle.framework is loaded at run time
// from the bundle's Frameworks folder, so a bare development binary, or a
// bundle packaged without it, has no updater and nothing here does anything.
// Main thread only.

// Loads Sparkle and starts the updater if the bundle carries it and names a
// feed (SUFeedURL). Safe to call more than once. True when it is running.
bool StartMacUpdater();

// Whether StartMacUpdater found and started Sparkle.
bool IsMacUpdaterAvailable();

// The user asked to check now: Sparkle shows its own progress and result.
void CheckForMacUpdates();

// A quiet check: shows nothing unless an update is found.
void CheckForMacUpdatesInBackground();

// Applies check_for_updates (launch, weekly, monthly, never) to Sparkle's
// scheduled checks, after a change.
void ApplyMacUpdaterSettings();

// Marks that portable storage lives inside the running .app bundle (legacy
// Contents/MacOS/portable.txt). Because Sparkle replaces the whole .app bundle
// on update, automatic checks are suppressed and manual checks warn the user
// to move portable.txt and their config next to macXenos.app first.
void SetMacUpdaterPortableInsideBundle(bool inside_bundle);

}  // namespace ui
}  // namespace xe

#endif  // XENIA_UI_UPDATER_MAC_H_
