// Copyright 2026 Xenia Canary. Released under the BSD license (see LICENSE).
#pragma once

#import <WebKit/WebKit.h>

// File operations are restricted to single theme files under the emulator's
// storage root. Only the local dashboard can issue requests. No path supplied
// by a theme or a remote catalog is used as a directory.
@interface XeniaThemeFiles : NSObject <WKScriptMessageHandlerWithReply>
- (instancetype)initWithStorageRoot:(NSString*)root;
@end

@implementation XeniaThemeFiles {
  NSString* directory_;
  dispatch_queue_t queue_;
}

- (instancetype)initWithStorageRoot:(NSString*)root {
  if ((self = [super init])) {
    if (root.length) directory_ = [root stringByAppendingPathComponent:@"themes"];
    queue_ = dispatch_queue_create("macxenos.theme-files", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}

static BOOL ValidThemeFile(NSString* file) {
  return [file isKindOfClass:NSString.class] &&
         [file rangeOfString:@"\\A[\\p{L}\\p{N} _.-]{1,100}\\.macxenostheme\\z"
                     options:NSRegularExpressionSearch].location != NSNotFound;
}

- (id)performRequest:(NSDictionary*)request {
  if (!directory_) return nil;
  NSFileManager* fm = NSFileManager.defaultManager;
  NSString* action = request[@"action"];
  if (![action isKindOfClass:NSString.class]) return nil;
  BOOL create = [action isEqualToString:@"create"];
  if (create) {
    [fm createDirectoryAtPath:directory_ withIntermediateDirectories:YES
                   attributes:nil error:nil];
  }
  NSDictionary* dir = [fm attributesOfItemAtPath:directory_ error:nil];
  if (![dir.fileType isEqual:NSFileTypeDirectory]) {
    return [action isEqualToString:@"list"] && !dir ? @[] : nil;
  }
  if ([action isEqualToString:@"list"]) {
    NSMutableArray* files = [NSMutableArray array];
    for (NSString* file in [fm contentsOfDirectoryAtPath:directory_ error:nil]) {
      if (ValidThemeFile(file)) [files addObject:file];
    }
    return files;
  }
  NSString* file = request[@"file"];
  if (!ValidThemeFile(file)) return nil;
  NSString* path = [directory_ stringByAppendingPathComponent:file];
  NSDictionary* attrs = [fm attributesOfItemAtPath:path error:nil];
  constexpr NSUInteger limit = 2000000;
  if (create) {
    if (attrs) return nil;
  } else {
    if (![attrs.fileType isEqual:NSFileTypeRegular] || attrs.fileSize > limit)
      return nil;
    NSData* data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length > limit) return nil;
    if ([action isEqualToString:@"read"]) {
      return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    }
    // Don't replace or delete a different release put there since discovery.
    id old = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![old isKindOfClass:NSDictionary.class] ||
        ![old[@"name"] isEqual:request[@"name"]] ||
        ![(old[@"release"] ?: @"1.0.0") isEqual:request[@"release"]]) return nil;
    if ([action isEqualToString:@"remove"]) {
      return [fm removeItemAtPath:path error:nil] ? @YES : nil;
    }
    if (![action isEqualToString:@"replace"]) return nil;
  }
  NSString* text = request[@"text"];
  if (![text isKindOfClass:NSString.class]) return nil;
  NSData* data = [text dataUsingEncoding:NSUTF8StringEncoding];
  if (!data.length || data.length > limit) return nil;
  id pack = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (![pack isKindOfClass:NSDictionary.class] ||
      ![pack[@"name"] isEqual:request[@"name"]] ||
      ![pack[@"version"] isEqual:@1]) return nil;
  if (!create) {
    return [data writeToFile:path options:NSDataWritingAtomic error:nil] ? @YES : nil;
  }
  // Atomic and WithoutOverwriting cannot be combined on macOS. Publish a
  // completed sibling file with a move that refuses an existing destination.
  NSString* temp = [directory_ stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
  if (![data writeToFile:temp options:NSDataWritingWithoutOverwriting error:nil])
    return nil;
  if ([fm moveItemAtPath:temp toPath:path error:nil]) return @YES;
  [fm removeItemAtPath:temp error:nil];
  return nil;
}

- (void)userContentController:(WKUserContentController*)controller
      didReceiveScriptMessage:(WKScriptMessage*)message
                 replyHandler:(void (^)(id, NSString*))reply {
  NSURL* url = message.frameInfo.request.URL;
  if (!message.frameInfo.isMainFrame || ![url.scheme isEqual:@"xenia-blades"] ||
      ![url.host isEqual:@"app"] || ![message.body isKindOfClass:NSDictionary.class]) {
    reply(nil, @"Invalid theme request");
    return;
  }
  NSDictionary* request = message.body;
  dispatch_async(queue_, ^{
    id result = [self performRequest:request];
    dispatch_async(dispatch_get_main_queue(), ^{
      reply(result, result ? nil : @"Theme file unavailable");
    });
  });
}
@end
