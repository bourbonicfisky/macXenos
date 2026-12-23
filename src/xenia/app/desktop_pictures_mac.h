// Copyright 2026 Xenia Canary. Released under the BSD license (see LICENSE).
#pragma once

#import <WebKit/WebKit.h>

// Desktop pictures a dashboard theme can show but may not carry. Each is
// downloaded when a player picks it, from the 5K restorations on
// blog.greggant.com, and kept in the theme cache (theme_cache.h).
//
// The theme names the picture and the archive it is in; the host is fixed, and
// only a .zip under its /media can be asked for. A download is decoded and
// written again as a plain JPEG, so only pixels are ever kept.
@interface XeniaDesktopPictures : NSObject <WKScriptMessageHandlerWithReply>
- (instancetype)initWithStorageRoot:(NSString*)root;

// Installs the pictures of `id` found in the zip at `path`. Exposed for
// blades_ui/tests/desktop-pictures-mac.mm.
- (BOOL)installPicture:(NSString*)picture fromZip:(NSString*)path;
- (NSArray<NSString*>*)installed;
@end
