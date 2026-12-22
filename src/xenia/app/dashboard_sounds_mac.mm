/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/app/dashboard_sounds_mac.h"

#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstring>
#include <system_error>

#include "xenia/base/logging.h"
#include "xenia/base/filesystem.h"

namespace xe {
namespace app {
namespace dashboard_sounds {

const char* const kPackName = "Xbox 360 Blades";
const char* const kPackAuthor = "squabbled";
const char* const kPackSite = "DeckThemes";

namespace {

// The pack's v1.0 zip (theme c88e382d-a2cc-4f38-b963-403c0fac4b47). A changed
// file is refused rather than trusted: the mapping below is by ear.
constexpr const char* kPackUrl =
    "https://api.deckthemes.com/blobs/02d9cba0-64ce-4b16-81cd-01bdb300b5e1";
constexpr const char* kPackSha256 =
    "8c095eec48e51f68789d2b450d00e84910598432a94f2a2be27a75eab08947c1";
constexpr const char* kPackFolder = "Xbox 360 Blades";

// The pack holds eight distinct sounds under Steam Deck names; these are the
// ones the dashboard uses, renamed for what they do here (sound.ts FILES).
struct Mapping {
  const char* pack_file;
  const char* name;
};
constexpr Mapping kMappings[] = {
    {"deck_ui_navigation.wav", "focus.wav"},
    {"deck_ui_default_activation.wav", "select.wav"},
    {"deck_ui_bumper_end_02.wav", "back.wav"},
    {"deck_ui_tab_transition_01.wav", "blade.wav"},
    {"deck_ui_toast.wav", "notify.wav"},
    {"deck_ui_side_menu_fly_in.wav", "toggle.wav"},
};

// Optional extra files copied during Install() without breaking Present() for
// existing installs (PlayAchievementSound falls back from achievement.wav to
// notify.wav, which is byte-identical in the DeckThemes pack).
constexpr Mapping kOptionalMappings[] = {
    {"deck_ui_achievement_toast.wav", "achievement.wav"},
};

inline uint16_t ReadLE16(const uint8_t* p) {
  return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

inline uint32_t ReadLE32(const uint8_t* p) {
  return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

inline void WriteLE16(uint8_t* p, uint16_t v) {
  p[0] = static_cast<uint8_t>(v & 0xFF);
  p[1] = static_cast<uint8_t>((v >> 8) & 0xFF);
}

inline void WriteLE32(uint8_t* p, uint32_t v) {
  p[0] = static_cast<uint8_t>(v & 0xFF);
  p[1] = static_cast<uint8_t>((v >> 8) & 0xFF);
  p[2] = static_cast<uint8_t>((v >> 16) & 0xFF);
  p[3] = static_cast<uint8_t>((v >> 24) & 0xFF);
}

bool IsSilenceToken(const std::string& value) {
  std::string lower;
  lower.reserve(value.size());
  for (unsigned char c : value) {
    if (!std::isspace(c)) {
      lower.push_back(static_cast<char>(std::tolower(c)));
    }
  }
  return lower == "none" || lower == "off";
}

std::string Sha256Hex(NSData* data) {
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(data.bytes, CC_LONG(data.length), digest);
  static const char kHex[] = "0123456789abcdef";
  std::string out;
  for (unsigned char byte : digest) {
    out.push_back(kHex[byte >> 4]);
    out.push_back(kHex[byte & 15]);
  }
  return out;
}

NSString* ToNS(const std::filesystem::path& path) {
  return [NSString stringWithUTF8String:xe::path_to_utf8(path).c_str()];
}

// Unpacks `zip` and installs the mapped sounds into `folder`, replacing what
// was there only once every file is in place.
std::string Install(NSData* zip, const std::filesystem::path& folder) {
  std::error_code ec;
  const std::filesystem::path parent = folder.parent_path();
  const std::filesystem::path work =
      parent / (folder.filename().string() + ".download");
  std::filesystem::remove_all(work, ec);
  std::filesystem::create_directories(work / "unpacked", ec);
  if (ec) {
    return "could not create " + xe::path_to_utf8(work);
  }
  const std::filesystem::path zip_path = work / "pack.zip";
  if (![zip writeToFile:ToNS(zip_path) atomically:YES]) {
    return "could not save the download";
  }

  NSTask* task = [[NSTask alloc] init];
  task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
  task.arguments = @[ @"-x", @"-k", ToNS(zip_path), ToNS(work / "unpacked") ];
  NSError* error = nil;
  if (![task launchAndReturnError:&error]) {
    return "could not unpack the download";
  }
  [task waitUntilExit];
  if (task.terminationStatus != 0) {
    return "the download is not a readable zip";
  }

  const std::filesystem::path staged = work / "sounds";
  std::filesystem::create_directories(staged, ec);
  for (const Mapping& mapping : kMappings) {
    std::filesystem::copy_file(
        work / "unpacked" / kPackFolder / mapping.pack_file,
        staged / mapping.name,
        std::filesystem::copy_options::overwrite_existing, ec);
    if (ec) {
      return std::string("the pack has no ") + mapping.pack_file;
    }
  }
  for (const Mapping& mapping : kOptionalMappings) {
    std::error_code opt_ec;
    std::filesystem::copy_file(
        work / "unpacked" / kPackFolder / mapping.pack_file,
        staged / mapping.name,
        std::filesystem::copy_options::overwrite_existing, opt_ec);
  }

  std::filesystem::remove_all(folder, ec);
  std::filesystem::rename(staged, folder, ec);
  if (ec) {
    return "could not install into " + xe::path_to_utf8(folder);
  }
  std::filesystem::remove_all(work, ec);
  return std::string();
}

}  // namespace

bool Present(const std::filesystem::path& folder) {
  std::error_code ec;
  for (const Mapping& mapping : kMappings) {
    if (!std::filesystem::is_regular_file(folder / mapping.name, ec)) {
      return false;
    }
  }
  return true;
}

void Download(const std::filesystem::path& folder,
              std::function<void(std::string error)> done) {
  NSURL* url = [NSURL URLWithString:@(kPackUrl)];
  XELOGI("Dashboard sounds: downloading {}", kPackUrl);
  auto callback =
      std::make_shared<std::function<void(std::string)>>(std::move(done));
  // A block captures a C++ reference as a reference; take a copy for it.
  const std::filesystem::path target = folder;
  NSURLSessionDataTask* task = [NSURLSession.sharedSession
        dataTaskWithURL:url
      completionHandler:^(NSData* data, NSURLResponse* response,
                          NSError* error) {
        std::string failure;
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
                               ? ((NSHTTPURLResponse*)response).statusCode
                               : 0;
        if (error) {
          failure = error.localizedDescription.UTF8String;
        } else if (status != 200 || !data) {
          failure = "the server answered " + std::to_string(status);
        } else if (Sha256Hex(data) != kPackSha256) {
          failure = "the download is not the expected pack";
        } else {
          failure = Install(data, target);
        }
        if (failure.empty()) {
          XELOGI("Dashboard sounds: installed in {}", xe::path_to_utf8(target));
        } else {
          XELOGW("Dashboard sounds: download failed: {}", failure);
        }
        (*callback)(failure);
      }];
  [task resume];
}

std::vector<uint8_t> ResamplePcmWavHeader(const uint8_t* data, size_t size,
                                          double rate) {
  if (!data || size < 44 || std::memcmp(data, "RIFF", 4) != 0 ||
      std::memcmp(data + 8, "WAVE", 4) != 0) {
    return {};
  }
  const double clamped = std::clamp(rate, 0.5, 2.0);
  size_t offset = 12;
  while (offset + 8 <= size) {
    const uint32_t chunk_size = ReadLE32(data + offset + 4);
    const size_t body = offset + 8;
    if (body + chunk_size > size) {
      break;
    }
    if (std::memcmp(data + offset, "fmt ", 4) == 0 && chunk_size >= 16) {
      const uint16_t audio_format = ReadLE16(data + body + 0);
      if (audio_format != 1 && audio_format != 3) {
        return {};
      }
      const uint32_t orig_rate = ReadLE32(data + body + 4);
      const uint16_t block_align = ReadLE16(data + body + 12);
      if (orig_rate == 0 || block_align == 0) {
        return {};
      }
      const uint32_t new_rate = std::clamp<uint32_t>(
          static_cast<uint32_t>(std::llround(double(orig_rate) * clamped)),
          8000u, 192000u);
      const uint32_t new_byte_rate = new_rate * uint32_t(block_align);
      std::vector<uint8_t> out(data, data + size);
      WriteLE32(out.data() + body + 4, new_rate);
      WriteLE32(out.data() + body + 8, new_byte_rate);
      return out;
    }
    offset = body + chunk_size + (chunk_size & 1u);
  }
  return {};
}

std::vector<uint8_t> BuildFallbackAchievementChimeWav() {
  // Clean, original 2-note crystalline bell chime (F#5 -> C#6, 48 kHz mono
  // 16-bit PCM, ~0.58 s) used only when the DeckThemes pack is not installed.
  constexpr uint32_t kSampleRate = 48000;
  constexpr uint32_t kNumSamples = 27840;  // 0.58 s
  constexpr uint32_t kDataBytes = kNumSamples * sizeof(int16_t);
  constexpr double kTwoPi = 6.28318530717958647692;

  std::vector<uint8_t> wav(44 + kDataBytes, 0);
  std::memcpy(wav.data() + 0, "RIFF", 4);
  WriteLE32(wav.data() + 4, 36 + kDataBytes);
  std::memcpy(wav.data() + 8, "WAVE", 4);
  std::memcpy(wav.data() + 12, "fmt ", 4);
  WriteLE32(wav.data() + 16, 16);
  WriteLE16(wav.data() + 20, 1);  // PCM
  WriteLE16(wav.data() + 22, 1);  // mono
  WriteLE32(wav.data() + 24, kSampleRate);
  WriteLE32(wav.data() + 28, kSampleRate * 2);
  WriteLE16(wav.data() + 32, 2);
  WriteLE16(wav.data() + 34, 16);
  std::memcpy(wav.data() + 36, "data", 4);
  WriteLE32(wav.data() + 40, kDataBytes);

  auto bell_note = [&](double t, double f0, double decay) -> double {
    if (t < 0.0) {
      return 0.0;
    }
    const double attack = std::min(1.0, t / 0.005);
    const double env = attack * std::exp(-t * decay);
    return env * (0.65 * std::sin(kTwoPi * f0 * t) +
                  0.24 * std::sin(kTwoPi * (f0 * 2.0) * t) * std::exp(-t * 4.0) +
                  0.11 * std::sin(kTwoPi * (f0 * 3.0) * t) * std::exp(-t * 9.0));
  };

  for (uint32_t i = 0; i < kNumSamples; ++i) {
    const double t = double(i) / double(kSampleRate);
    // Warm rising fifth chime: note 1 at t=0, bright chime at t=0.095s.
    double sample = 0.55 * bell_note(t, 739.99, 10.5) +
                    0.75 * bell_note(t - 0.095, 1108.73, 6.2);
    // Gentle fade-out at the very end to avoid any click.
    if (i > kNumSamples - 480) {
      sample *= double(kNumSamples - 1 - i) / 480.0;
    }
    const int32_t pcm = static_cast<int32_t>(
        std::llround(std::clamp(sample, -0.95, 0.95) * 32767.0));
    WriteLE16(wav.data() + 44 + size_t(i) * 2, static_cast<uint16_t>(pcm));
  }
  return wav;
}

void PlayAchievementSound(const std::filesystem::path& sounds_folder,
                          const std::string& custom_path, float gain) {
  if (gain <= 0.0f || IsSilenceToken(custom_path)) {
    return;
  }

  std::error_code ec;
  std::filesystem::path resolved;
  if (!custom_path.empty() && std::filesystem::is_regular_file(custom_path, ec)) {
    resolved = custom_path;
  } else if (!sounds_folder.empty() &&
             std::filesystem::is_regular_file(sounds_folder / "achievement.wav",
                                              ec)) {
    resolved = sounds_folder / "achievement.wav";
  } else if (!sounds_folder.empty() &&
             std::filesystem::is_regular_file(sounds_folder / "notify.wav",
                                              ec)) {
    resolved = sounds_folder / "notify.wav";
  }

  const float clamped_gain = std::clamp(gain, 0.0f, 1.0f);
  const std::string path_utf8 =
      resolved.empty() ? std::string() : xe::path_to_utf8(resolved);

  auto play_on_main = ^{
    @autoreleasepool {
      // Keep a small ring of retained NSSound voices so rapid back-to-back
      // achievement unlocks never cut each other off or deallocate mid-play.
      static NSMutableArray<NSSound*>* active_voices = nil;
      if (!active_voices) {
        active_voices = [[NSMutableArray alloc] initWithCapacity:4];
      }
      // Reap finished voices.
      for (NSInteger i = NSInteger(active_voices.count) - 1; i >= 0; --i) {
        if (!active_voices[NSUInteger(i)].isPlaying) {
          [active_voices removeObjectAtIndex:NSUInteger(i)];
        }
      }
      if (active_voices.count >= 4) {
        [active_voices.firstObject stop];
        [active_voices removeObjectAtIndex:0];
      }

      NSSound* sound = nil;
      if (!path_utf8.empty()) {
        NSString* ns_path = [NSString stringWithUTF8String:path_utf8.c_str()];
        if (ns_path) {
          sound = [[NSSound alloc] initWithContentsOfFile:ns_path
                                              byReference:YES];
        }
      }
      if (!sound) {
        static NSData* fallback_wav = nil;
        if (!fallback_wav) {
          const std::vector<uint8_t> bytes = BuildFallbackAchievementChimeWav();
          fallback_wav = [[NSData alloc] initWithBytes:bytes.data()
                                                length:bytes.size()];
        }
        sound = [[NSSound alloc] initWithData:fallback_wav];
      }
      if (!sound) {
        return;
      }
      sound.volume = clamped_gain;
      [active_voices addObject:sound];
      [sound play];
    }
  };

  if ([NSThread isMainThread]) {
    play_on_main();
  } else {
    dispatch_async(dispatch_get_main_queue(), play_on_main);
  }
}

}  // namespace dashboard_sounds
}  // namespace app
}  // namespace xe
