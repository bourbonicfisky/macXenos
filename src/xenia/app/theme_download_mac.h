// Copyright 2026 Xenia Canary. Released under the BSD license (see LICENSE).
#pragma once

#import <Foundation/Foundation.h>

#include <cstdint>
#include <vector>

// Downloads for the theme cache (theme_cache.h). One way out for all of them:
// HTTPS only, from the one host the caller names even after a redirect, with a
// size limit, and with no cookies or cache kept.

namespace xe {
namespace app {

enum class ThemeFetch { kOk, kMissing, kFailed };

// `done` is called on a background queue. The file is deleted when it returns.
// kMissing is the server saying there is no such file (404); any other trouble
// is kFailed and worth another try later.
// The task, to cancel it with; nil if the address was refused.
NSURLSessionTask* FetchThemeFile(
    NSURL* url, NSString* host, unsigned long long max_bytes,
    void (^done)(ThemeFetch result, NSString* path));

// Decodes a picture, shrinks it to `max_pixels` on its longer side and writes
// it as a new plain JPEG, so only pixels are ever kept. Empty if it is not one.
std::vector<uint8_t> PlainJpeg(NSString* path, int max_pixels);

// The two together, waiting for the answer. Not for the main thread.
ThemeFetch FetchThemePicture(NSURL* url, NSString* host, int max_pixels,
                             std::vector<uint8_t>* jpeg);

}  // namespace app
}  // namespace xe
