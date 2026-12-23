// Copyright 2026 Xenia Canary. Released under the BSD license (see LICENSE).
#import "xenia/app/desktop_pictures_mac.h"

#include "xenia/app/theme_cache.h"
#import "xenia/app/theme_download_mac.h"

using xe::app::ThemeCache;
using xe::app::ThemeFetch;

namespace {

NSString* const kHost = @"blog.greggant.com";
// The largest archive is 28 MB.
constexpr unsigned long long kMaxDownload = 64ull << 20;
// Sharp on a 5K display behind the dashboard's windows, at a third of the
// memory of the originals.
constexpr int kMaxPixels = 3840;

BOOL Matches(NSString* text, NSString* pattern) {
  return [text isKindOfClass:NSString.class] &&
         [text rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}

// What a picture is kept as.
BOOL ValidName(NSString* picture) {
  return Matches(picture, @"\\A[a-z0-9][a-z0-9-]{0,39}\\z");
}

// Only an archive among the site's own files.
BOOL ValidPath(NSString* path) {
  return Matches(path, @"\\A/media/[A-Za-z0-9-]{1,64}/[A-Za-z0-9-]{1,64}\\.zip\\z");
}

// "set-1" is one of a numbered set, which comes in one archive as "Set 1.jpg",
// "Set 2.jpg" and so on. nil for a picture on its own.
NSString* SetOf(NSString* picture) {
  NSRange number = [picture rangeOfString:@"-[0-9]{1,2}\\z" options:NSRegularExpressionSearch];
  return number.location == NSNotFound || !number.location ? nil : [picture substringToIndex:number.location];
}

}  // namespace

@implementation XeniaDesktopPictures {
  std::unique_ptr<ThemeCache> cache_;
  dispatch_queue_t queue_;
}

- (instancetype)initWithStorageRoot:(NSString*)root {
  if ((self = [super init])) {
    if (root.length) {
      cache_ = std::make_unique<ThemeCache>(root.fileSystemRepresentation);
    }
    queue_ = dispatch_queue_create("macxenos.desktop-pictures", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}

- (NSArray<NSString*>*)installed {
  NSMutableArray<NSString*>* ids = [NSMutableArray array];
  for (const std::string& name : cache_->Names(ThemeCache::kDesktopPictures)) {
    if (ValidName(@(name.c_str()))) {
      [ids addObject:@(name.c_str())];
    }
  }
  return ids;
}

- (BOOL)installPicture:(NSString*)picture fromZip:(NSString*)path {
  if (!cache_ || !ValidName(picture)) {
    return NO;
  }
  NSFileManager* fm = NSFileManager.defaultManager;
  NSString* work = [NSTemporaryDirectory()
      stringByAppendingPathComponent:[@"macxenos-desktop-"
                                         stringByAppendingString:NSUUID.UUID.UUIDString]];
  if (![fm createDirectoryAtPath:work withIntermediateDirectories:YES attributes:nil error:nil]) {
    return NO;
  }
  NSTask* unzip = [[NSTask alloc] init];
  unzip.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
  unzip.arguments = @[ @"-x", @"-k", path, work ];
  unzip.standardError = NSFileHandle.fileHandleWithNullDevice;
  BOOL done = NO;
  if ([unzip launchAndReturnError:nil]) {
    [unzip waitUntilExit];
    if (unzip.terminationStatus == 0) {
      for (NSString* item in [fm enumeratorAtPath:work]) {
        NSString* file = [work stringByAppendingPathComponent:item];
        if (![item.pathExtension.lowercaseString isEqualToString:@"jpg"] ||
            [item hasPrefix:@"__MACOSX"] || [item.lastPathComponent hasPrefix:@"."] ||
            ![[fm attributesOfItemAtPath:file error:nil].fileType isEqual:NSFileTypeRegular]) {
          continue;
        }
        NSString* target = picture;
        if (SetOf(picture)) {
          target = [[item.lastPathComponent.stringByDeletingPathExtension lowercaseString]
              stringByReplacingOccurrencesOfString:@" " withString:@"-"];
          if (!ValidName(target) || ![SetOf(target) isEqual:SetOf(picture)]) {
            continue;
          }
        }
        const BOOL converted = cache_->Store(
            ThemeCache::kDesktopPictures, target.UTF8String,
            xe::app::PlainJpeg(file, kMaxPixels));
        done = done || (converted && [target isEqualToString:picture]);
        if (!SetOf(picture)) {
          break;
        }
      }
    }
  }
  [fm removeItemAtPath:work error:nil];
  return done;
}

- (void)download:(NSString*)picture from:(NSString*)path reply:(void (^)(BOOL))reply {
  xe::app::FetchThemeFile(
      [NSURL URLWithString:[NSString stringWithFormat:@"https://%@%@", kHost, path]], kHost, kMaxDownload,
      ^(ThemeFetch result, NSString* zip) {
        // The file is gone when this returns, so finish with it here.
        __block BOOL done = NO;
        if (result == ThemeFetch::kOk) {
          dispatch_sync(self->queue_, ^{
            done = [self installPicture:picture fromZip:zip];
          });
        }
        reply(done);
      });
}

- (void)userContentController:(WKUserContentController*)controller
      didReceiveScriptMessage:(WKScriptMessage*)message
                 replyHandler:(void (^)(id, NSString*))reply {
  NSURL* url = message.frameInfo.request.URL;
  NSDictionary* request = message.body;
  if (!cache_ || !message.frameInfo.isMainFrame || ![url.scheme isEqual:@"xenia-blades"] ||
      ![url.host isEqual:@"app"] || ![request isKindOfClass:NSDictionary.class]) {
    reply(nil, @"Invalid picture request");
    return;
  }
  void (^answer)(BOOL) = ^(BOOL ok) {
    dispatch_async(self->queue_, ^{
      NSArray* ids = ok ? [self installed] : nil;
      dispatch_async(dispatch_get_main_queue(), ^{
        reply(ids, ids ? nil : @"Picture unavailable");
      });
    });
  };
  NSString* action = request[@"action"];
  if ([action isEqual:@"list"]) {
    answer(YES);
  } else if ([action isEqual:@"clear"]) {
    dispatch_async(queue_, ^{ self->cache_->Clear(ThemeCache::kDesktopPictures); });
    answer(YES);
  } else if ([action isEqual:@"download"] && ValidName(request[@"id"]) &&
             ValidPath(request[@"path"])) {
    [self download:request[@"id"] from:request[@"path"] reply:answer];
  } else {
    reply(nil, @"Invalid picture request");
  }
}
@end
