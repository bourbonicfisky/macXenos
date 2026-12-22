// Copyright 2026 Xenia Canary. Released under the BSD license (see LICENSE).
#pragma once

#import <WebKit/WebKit.h>

// File operations are restricted to single theme files under the emulator's
// storage root. Only the local dashboard can issue requests. No path supplied
// by a theme or a remote catalog is used as a directory.
@interface XeniaThemeFiles : NSObject <WKScriptMessageHandlerWithReply>
- (instancetype)initWithStorageRoot:(NSString*)root;
- (id)performRequest:(NSDictionary*)request;
@end
