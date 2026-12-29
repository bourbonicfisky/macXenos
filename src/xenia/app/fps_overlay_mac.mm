/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/app/fps_overlay_mac.h"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

#include <utility>

@interface XeniaFpsHudView : NSView
@end

@implementation XeniaFpsHudView
- (NSView*)hitTest:(NSPoint)point {
  (void)point;
  return nil;
}
@end

@interface XeniaFpsHudHost : NSObject {
 @public
  __weak NSView* container;
  XeniaFpsHudView* hud_view;
  NSTextField* label;
  NSTimer* timer;
  std::function<std::string()> sample_text;
}
- (void)tick:(NSTimer*)t;
- (void)layoutInContainer;
- (void)teardown;
@end

@implementation XeniaFpsHudHost

- (void)layoutInContainer {
  NSView* c = container;
  if (!c || !hud_view || !label) return;
  [label sizeToFit];
  const CGFloat pad_x = 9.0;
  const CGFloat pad_y = 4.0;
  const CGFloat inset = 12.0;
  NSSize text_sz = label.frame.size;
  CGFloat w = ceil(text_sz.width) + pad_x * 2.0;
  CGFloat h = ceil(text_sz.height) + pad_y * 2.0;
  NSRect cb = c.bounds;
  CGFloat x = cb.size.width - w - inset;
  CGFloat y = c.isFlipped ? inset : (cb.size.height - h - inset);
  hud_view.frame = NSMakeRect(x, y, w, h);
  label.frame = NSMakeRect(pad_x, pad_y, ceil(text_sz.width), ceil(text_sz.height));
}

- (void)tick:(NSTimer*)t {
  (void)t;
  if (!sample_text || !hud_view || !label) return;
  std::string text = sample_text();
  if (text.empty()) {
    hud_view.hidden = YES;
    return;
  }
  NSString* ns_text = [NSString stringWithUTF8String:text.c_str()];
  if (![label.stringValue isEqualToString:ns_text]) {
    label.stringValue = ns_text;
    [self layoutInContainer];
  } else if (hud_view.hidden) {
    [self layoutInContainer];
  }
  hud_view.hidden = NO;
}

- (void)teardown {
  if (timer) {
    [timer invalidate];
    timer = nil;
  }
  if (hud_view) {
    [hud_view removeFromSuperview];
    hud_view = nil;
  }
  label = nil;
  sample_text = nullptr;
}

@end

namespace xe {
namespace app {

FpsOverlayMac::FpsOverlayMac(void* container_view, void* game_view,
                             std::function<std::string()> sample_text) {
  @autoreleasepool {
    NSView* container = (__bridge NSView*)container_view;
    NSView* game = (__bridge NSView*)game_view;
    if (!container) {
      return;
    }

    XeniaFpsHudHost* host = [[XeniaFpsHudHost alloc] init];
    host->container = container;
    host->sample_text = std::move(sample_text);

    XeniaFpsHudView* hud =
        [[XeniaFpsHudView alloc] initWithFrame:NSMakeRect(0, 0, 80, 24)];
    hud.wantsLayer = YES;
    hud.layer.backgroundColor =
        [[NSColor colorWithWhite:0.0 alpha:0.62] CGColor];
    hud.layer.cornerRadius = 6.0;
    hud.autoresizingMask = NSViewMinXMargin |
                           (container.isFlipped ? NSViewMaxYMargin
                                                : NSViewMinYMargin);
    hud.hidden = YES;

    NSTextField* label = [NSTextField labelWithString:@""];
    label.font = [NSFont monospacedDigitSystemFontOfSize:13.0
                                                  weight:NSFontWeightSemibold];
    label.textColor = [NSColor whiteColor];
    label.backgroundColor = [NSColor clearColor];
    label.drawsBackground = NO;
    label.bordered = NO;
    label.editable = NO;
    label.selectable = NO;
    label.alignment = NSTextAlignmentRight;
    [hud addSubview:label];

    // Place right above the Metal game view, staying underneath BladesOverlay.
    if (game && game.superview == container) {
      [container addSubview:hud positioned:NSWindowAbove relativeTo:game];
    } else {
      [container addSubview:hud];
    }

    host->hud_view = hud;
    host->label = label;
    [host layoutInContainer];

    host->timer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                   target:host
                                                 selector:@selector(tick:)
                                                 userInfo:nil
                                                  repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:host->timer
                              forMode:NSRunLoopCommonModes];

    impl_ = (__bridge_retained void*)host;
  }
}

FpsOverlayMac::~FpsOverlayMac() {
  if (!impl_) return;
  @autoreleasepool {
    XeniaFpsHudHost* host = (__bridge_transfer XeniaFpsHudHost*)impl_;
    impl_ = nullptr;
    [host teardown];
  }
}

void FpsOverlayMac::RefreshNow() {
  if (!impl_) return;
  @autoreleasepool {
    XeniaFpsHudHost* host = (__bridge XeniaFpsHudHost*)impl_;
    [host tick:nil];
  }
}

}  // namespace app
}  // namespace xe
