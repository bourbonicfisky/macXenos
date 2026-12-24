// Copyright 2026 Xenia Canary. Released under the BSD license (see LICENSE).
#import "xenia/app/theme_download_mac.h"

#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

namespace xe {
namespace app {

NSURLSessionTask* FetchThemeFile(
    NSURL* url, NSString* host, unsigned long long max_bytes,
    void (^done)(ThemeFetch result, NSString* path)) {
  static NSURLSession* session = [] {
    NSURLSessionConfiguration* config =
        NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest = 20;
    config.HTTPShouldSetCookies = NO;
    return [NSURLSession sessionWithConfiguration:config];
  }();
  if (![url.scheme isEqual:@"https"] || ![url.host isEqual:host]) {
    done(ThemeFetch::kFailed, nil);
    return nil;
  }
  NSURLSessionDownloadTask* task = [session
      downloadTaskWithURL:url
        completionHandler:^(NSURL* file, NSURLResponse* response, NSError* error) {
          NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
                                 ? ((NSHTTPURLResponse*)response).statusCode
                                 : 0;
          NSNumber* size = nil;
          [file getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
          const bool from_host = [response.URL.scheme isEqual:@"https"] &&
                                 [response.URL.host isEqual:host];
          if (error || !file || !from_host || status != 200 ||
              size.unsignedLongLongValue > max_bytes) {
            done(from_host && status == 404 ? ThemeFetch::kMissing
                                            : ThemeFetch::kFailed,
                 nil);
            return;
          }
          done(ThemeFetch::kOk, file.path);
        }];
  [task resume];
  return task;
}

std::vector<uint8_t> PlainJpeg(NSString* path, int max_pixels) {
  CGImageSourceRef input = CGImageSourceCreateWithURL(
      (__bridge CFURLRef)[NSURL fileURLWithPath:path], nullptr);
  if (!input) {
    return {};
  }
  NSDictionary* options = @{
    (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
    (__bridge id)kCGImageSourceCreateThumbnailWithTransform : @YES,
    (__bridge id)kCGImageSourceThumbnailMaxPixelSize : @(max_pixels),
  };
  CGImageRef image = CGImageSourceCreateThumbnailAtIndex(
      input, 0, (__bridge CFDictionaryRef)options);
  CFRelease(input);
  if (!image) {
    return {};
  }
  std::vector<uint8_t> jpeg;
  NSMutableData* data = [NSMutableData data];
  CGImageDestinationRef output = CGImageDestinationCreateWithData(
      (__bridge CFMutableDataRef)data,
      (__bridge CFStringRef)UTTypeJPEG.identifier, 1, nullptr);
  if (output) {
    CGImageDestinationAddImage(output, image, (__bridge CFDictionaryRef) @{
      (__bridge id)kCGImageDestinationLossyCompressionQuality : @0.9
    });
    if (CGImageDestinationFinalize(output)) {
      const uint8_t* bytes = static_cast<const uint8_t*>(data.bytes);
      jpeg.assign(bytes, bytes + data.length);
    }
    CFRelease(output);
  }
  CGImageRelease(image);
  return jpeg;
}

ThemeFetch FetchThemePicture(NSURL* url, NSString* host, int max_pixels,
                             std::vector<uint8_t>* jpeg) {
  constexpr unsigned long long kMaxPicture = 16ull << 20;
  __block ThemeFetch outcome = ThemeFetch::kFailed;
  __block std::vector<uint8_t> picture;
  dispatch_semaphore_t finished = dispatch_semaphore_create(0);
  NSURLSessionTask* task = FetchThemeFile(url, host, kMaxPicture, ^(ThemeFetch result, NSString* path) {
    @autoreleasepool {
      if (result == ThemeFetch::kOk) {
        picture = PlainJpeg(path, max_pixels);
        // Not a picture at all: no better on another try.
        result = picture.empty() ? ThemeFetch::kMissing : ThemeFetch::kOk;
      }
      outcome = result;
    }
    dispatch_semaphore_signal(finished);
  });
  // The session gives up by itself after 20 seconds without an answer.
  if (dispatch_semaphore_wait(
          finished, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC))) {
    [task cancel];
    return ThemeFetch::kFailed;
  }
  *jpeg = std::move(picture);
  return outcome;
}

}  // namespace app
}  // namespace xe
