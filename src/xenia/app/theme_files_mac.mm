// Copyright 2026 Xenia Canary. Released under the BSD license (see LICENSE).
#import "xenia/app/theme_files_mac.h"

#import <Security/Security.h>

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
         [file rangeOfString:@"\\A[\\p{L}\\p{N}_][\\p{L}\\p{N} _.-]{0,99}\\.macxenostheme\\z"
                     options:NSRegularExpressionSearch].location != NSNotFound;
}

// Whether macXenos made this theme, and so whether its code may run. The key's
// private half is in no repository (blades_ui/tools/build-theme.mjs).
static BOOL Signed(NSString* text, NSString* signature) {
  if (![text isKindOfClass:NSString.class] || ![signature isKindOfClass:NSString.class]) return NO;
  NSData* point = [[NSData alloc]
      initWithBase64EncodedString:@"BAZTVP208ACIjoS8JwEWnNDm7Uef1BdHqqBO2TlGWVXC/"
                                  @"WrS7BrKYFhP7ttVGFn6PCfKjrDyPfwHX0D77YSDMzY="
                          options:0];
  NSData* raw = [[NSData alloc] initWithBase64EncodedString:signature options:0];
  if (raw.length != 64) return NO;
  // Two 32-byte numbers, which Security wants as a DER sequence of integers.
  const auto* bytes = static_cast<const uint8_t*>(raw.bytes);
  NSMutableData* body = [NSMutableData data];
  for (int half = 0; half < 2; ++half) {
    const uint8_t* number = bytes + half * 32;
    size_t length = 32;
    while (length > 1 && !*number) ++number, --length;
    const bool pad = *number & 0x80;
    const uint8_t head[] = {0x02, static_cast<uint8_t>(length + pad), 0x00};
    [body appendBytes:head length:pad ? 3 : 2];
    [body appendBytes:number length:length];
  }
  const uint8_t head[] = {0x30, static_cast<uint8_t>(body.length)};
  NSMutableData* der = [NSMutableData dataWithBytes:head length:2];
  [der appendData:body];
  NSDictionary* kind = @{
    (id)kSecAttrKeyType : (id)kSecAttrKeyTypeECSECPrimeRandom,
    (id)kSecAttrKeyClass : (id)kSecAttrKeyClassPublic
  };
  SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)point, (__bridge CFDictionaryRef)kind, nullptr);
  if (!key) return NO;
  NSData* data = [text dataUsingEncoding:NSUTF8StringEncoding];
  const BOOL good = data && SecKeyVerifySignature(key, kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
                                                  (__bridge CFDataRef)data, (__bridge CFDataRef)der, nullptr);
  CFRelease(key);
  return good;
}

- (id)performRequest:(NSDictionary*)request {
  if ([request[@"action"] isEqual:@"verify"]) return @(Signed(request[@"text"], request[@"signature"]));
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
  // The page holds packs without code to 2 MB (theme-pack.ts).
  constexpr NSUInteger limit = 64000000;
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
    NSString* oldRelease =
        [old isKindOfClass:NSDictionary.class] && [old[@"release"] isKindOfClass:NSString.class]
            ? old[@"release"]
            : @"1.0.0";
    if (![old isKindOfClass:NSDictionary.class] ||
        ![old[@"name"] isEqual:request[@"name"]] ||
        ![oldRelease isEqual:request[@"release"]]) return nil;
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
      !([pack[@"version"] isEqual:@1] || [pack[@"version"] isEqual:@2])) return nil;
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
