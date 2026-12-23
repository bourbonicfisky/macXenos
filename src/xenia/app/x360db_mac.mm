// Copyright 2026 Xenia Canary. Released under the BSD license (see LICENSE).
#include "xenia/app/x360db_mac.h"

#import "xenia/app/theme_download_mac.h"

namespace xe {
namespace app {

GameArt::Result DownloadGameArt(uint32_t title_id, const char* kind,
                                std::vector<uint8_t>* jpeg) {
  @autoreleasepool {
    NSString* const host = @"raw.githubusercontent.com";
    // Nearly all are .jpg. Either way a JPEG is what is kept.
    ThemeFetch result = ThemeFetch::kMissing;
    for (NSString* type in @[ @"jpg", @"png" ]) {
      NSURL* url = [NSURL
          URLWithString:[NSString
                            stringWithFormat:@"https://%@/xenia-manager/x360db/"
                                             @"main/titles/%08X/artwork/%s.%@",
                                             host, title_id, kind, type]];
      result = FetchThemePicture(url, host, 1920, jpeg);
      if (result != ThemeFetch::kMissing) {
        break;
      }
    }
    switch (result) {
      case ThemeFetch::kOk:
        return GameArt::Result::kKept;
      case ThemeFetch::kMissing:
        return GameArt::Result::kNone;
      default:
        return GameArt::Result::kFailed;
    }
  }
}

}  // namespace app
}  // namespace xe
