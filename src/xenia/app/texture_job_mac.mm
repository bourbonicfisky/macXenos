/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Native zero-dependency texture manager:
// - One-click HTTPS download, SHA-256 verification, and CoreML compilation
//   of curated 2x super-resolution models (zero Python/Homebrew required)
// - One-click .zip / folder community texture pack import
// - Persistent default cache under ~/Library/Application Support/macXenos
// - In-process Metal/MetalFX/CoreML batch upscaling & capture conversion
#include "xenia/app/texture_job_mac.h"

#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreML/CoreML.h>
#import <Foundation/Foundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <thread>
#include <unordered_set>
#include <vector>

#include <zlib.h>

#include "third_party/fmt/include/fmt/format.h"
#include "third_party/stb/stb_image.h"
#include "third_party/xxhash/xxhash.h"
#include "xenia/base/byte_order.h"
#include "xenia/base/cvar.h"
#include "xenia/base/logging.h"
#include "xenia/base/string.h"
#include "xenia/gpu/gpu_flags.h"
#include "xenia/kernel/util/xex2_info.h"
#include "xenia/vfs/devices/disc_image_device.h"
#include "xenia/vfs/devices/disc_zarchive_device.h"
#include "xenia/vfs/devices/host_path_device.h"
#include "xenia/vfs/devices/stfs_xbox.h"
#include "xenia/vfs/devices/xcontent_container_device.h"
#include "xenia/vfs/entry.h"
#include "xenia/vfs/file.h"
#if defined(XE_GPU_METAL)
#include "xenia/gpu/metal/metal_texture_pack.h"
#include "xenia/gpu/metal/metal_texture_store.h"
#include "xenia/gpu/metal/metal_texture_upscaler.h"
#endif

// Sync download helper with live byte-level progress and cancellation support.
@interface XeniaTextureDownloadDelegate : NSObject <NSURLSessionDownloadDelegate> {
 @public
  std::filesystem::path destination;
  std::function<void(int64_t, int64_t)> on_progress;
  dispatch_semaphore_t done_sem;
  std::string error_msg;
  bool succeeded;
}
@end

@implementation XeniaTextureDownloadDelegate
- (void)URLSession:(NSURLSession*)session
                 downloadTask:(NSURLSessionDownloadTask*)task
                 didWriteData:(int64_t)written
            totalBytesWritten:(int64_t)total_written
    totalBytesExpectedToWrite:(int64_t)expected {
  (void)session;
  (void)task;
  (void)written;
  if (on_progress) {
    on_progress(total_written, expected);
  }
}

- (void)URLSession:(NSURLSession*)session
                 downloadTask:(NSURLSessionDownloadTask*)task
    didFinishDownloadingToURL:(NSURL*)location {
  (void)session;
  NSInteger status = [task.response isKindOfClass:NSHTTPURLResponse.class]
                         ? ((NSHTTPURLResponse*)task.response).statusCode
                         : 0;
  if (status < 200 || status >= 300) {
    error_msg = fmt::format("HTTP {}", long(status));
    return;
  }
  std::error_code ec;
  std::filesystem::create_directories(destination.parent_path(), ec);
  std::filesystem::remove(destination, ec);
  NSError* err = nil;
  NSURL* dst_url = [NSURL
      fileURLWithPath:[NSString stringWithUTF8String:destination.c_str()]];
  if ([NSFileManager.defaultManager moveItemAtURL:location
                                            toURL:dst_url
                                            error:&err]) {
    succeeded = true;
  } else {
    error_msg = err ? err.localizedDescription.UTF8String
                    : "failed to save downloaded file";
  }
}

- (void)URLSession:(NSURLSession*)session
                    task:(NSURLSessionTask*)task
    didCompleteWithError:(NSError*)error {
  (void)session;
  (void)task;
  if (error) {
    error_msg = error.localizedDescription.UTF8String;
    succeeded = false;
  }
  if (done_sem) {
    dispatch_semaphore_signal(done_sem);
  }
}
@end

namespace xe::app {
namespace {

bool Pow2(uint32_t v) { return v && !(v & (v - 1)); }

std::string ContentId(const std::vector<uint8_t>& data) {
  auto hash = XXH3_128bits(data.data(), data.size());
  return fmt::format("{:016x}{:016x}", hash.high64, hash.low64);
}

std::string FileSha256Hex(const std::filesystem::path& path) {
  std::ifstream in(path, std::ios::binary);
  if (!in) return {};
  CC_SHA256_CTX ctx;
  CC_SHA256_Init(&ctx);
  char buf[65536];
  while (in.good()) {
    in.read(buf, sizeof(buf));
    const auto n = in.gcount();
    if (n > 0) CC_SHA256_Update(&ctx, buf, CC_LONG(n));
  }
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256_Final(digest, &ctx);
  std::string hex;
  hex.reserve(CC_SHA256_DIGEST_LENGTH * 2);
  static constexpr char kHex[] = "0123456789abcdef";
  for (unsigned char b : digest) {
    hex.push_back(kHex[b >> 4]);
    hex.push_back(kHex[b & 0xF]);
  }
  return hex;
}

std::string FormatBytes(uint64_t bytes) {
  if (bytes >= (1ull << 30)) {
    return fmt::format("{:.1f} GB", double(bytes) / double(1ull << 30));
  }
  if (bytes >= (1ull << 20)) {
    return fmt::format("{:.1f} MB", double(bytes) / double(1ull << 20));
  }
  if (bytes >= (1ull << 10)) {
    return fmt::format("{:.0f} KB", double(bytes) / double(1ull << 10));
  }
  return fmt::format("{} B", bytes);
}

struct ModelFileSpec {
  const char* rel_path;
  const char* url;
  const char* sha256;
  uint64_t size_bytes;
};

struct CuratedModelSpec {
  const char* id;
  const char* name;
  const char* description;
  const char* license;
  const char* dir_name;
  const char* compute_units;  // "all", "cpu_and_gpu", or "cpu_and_ne"
  uint64_t total_bytes;
  bool recommended;
  bool prescan_hq;
  std::array<ModelFileSpec, 3> files;
};

const std::array<CuratedModelSpec, 6>& ModelCatalog() {
  static const std::array<CuratedModelSpec, 6> kCatalog = {{
      {
          "pipersr-2x",
          "PiperSR 2×",
          "Fast Apple Neural Engine upscaler — ideal for live play (0.9 MB, ANE)",
          "CC-BY-4.0",
          "PiperSR_2x.mlmodelc",
          "all",
          928180,
          true,
          false,
          {{
              {"Manifest.json",
               "https://huggingface.co/ModelPiper/PiperSR-2x/resolve/main/"
               "PiperSR_2x.mlpackage/Manifest.json",
               "bb4d698b552f273ef0b2b3a1898f45c3be34ea60a6315c4f0d77ca8989746222",
               617},
              {"Data/com.apple.CoreML/model.mlmodel",
               "https://huggingface.co/ModelPiper/PiperSR-2x/resolve/main/"
               "PiperSR_2x.mlpackage/Data/com.apple.CoreML/model.mlmodel",
               "df7fcedd18b75f7e87a9d782e65efb00a946947f30a877ee5e6ba6e23d263a9f",
               22003},
              {"Data/com.apple.CoreML/weights/weight.bin",
               "https://huggingface.co/ModelPiper/PiperSR-2x/resolve/main/"
               "PiperSR_2x.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
               "470924d59790b031487863da4f0df0a394c05cb959455300e78484754841e060",
               905560},
          }},
      },
      {
          "span-2x",
          "SPAN 2×",
          "Balanced crisp texture and edge detail (0.9 MB, GPU)",
          "Apache-2.0",
          "2xLiveActionV1_SPAN.mlmodelc",
          "cpu_and_gpu",
          865018,
          false,
          false,
          {{
              {"Manifest.json",
               "https://huggingface.co/local-vision-models/"
               "2xliveactionv1-span-coreml/resolve/main/upscale.mlpackage/"
               "Manifest.json",
               "b131168a36399ae7add76876335cb4682cdfb81a1fd6e1a7378640af1033af07",
               617},
              {"Data/com.apple.CoreML/model.mlmodel",
               "https://huggingface.co/local-vision-models/"
               "2xliveactionv1-span-coreml/resolve/main/upscale.mlpackage/"
               "Data/com.apple.CoreML/model.mlmodel",
               "18f8c2a51833da7e4d33fa68b64856041aff2709a3c5523bac64be38e8d1e581",
               39417},
              {"Data/com.apple.CoreML/weights/weight.bin",
               "https://huggingface.co/local-vision-models/"
               "2xliveactionv1-span-coreml/resolve/main/upscale.mlpackage/"
               "Data/com.apple.CoreML/weights/weight.bin",
               "4c7b08ab8b6d1c379444b71bc81f5a4bcadd678cafae5b8a9f1a7ed835da9507",
               824984},
          }},
      },
      {
          "realplksr-2x",
          "RealPLKSR 2×",
          "High-detail faithful sharpening with zero hallucination — great for prescans (14.4 MB, GPU)",
          "MIT",
          "RealPLKSR_2x.mlmodelc",
          "cpu_and_gpu",
          15115941,
          false,
          true,
          {{
              {"Manifest.json",
               "https://huggingface.co/gumka/realplksr-coreml/resolve/main/"
               "RealPLKSR-2x.mlpackage/Manifest.json",
               "2eb4c013878a40e9491ed55a72e23c5c28d9964e706185f95755cc2412a01703",
               617},
              {"Data/com.apple.CoreML/model.mlmodel",
               "https://huggingface.co/gumka/realplksr-coreml/resolve/main/"
               "RealPLKSR-2x.mlpackage/Data/com.apple.CoreML/model.mlmodel",
               "efac2ad7e5249eb31f2ebcee6182e1a6eb17dd1f6694efef31e6f43d50e375bc",
               344036},
              {"Data/com.apple.CoreML/weights/weight.bin",
               "https://huggingface.co/gumka/realplksr-coreml/resolve/main/"
               "RealPLKSR-2x.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
               "929cfceaa7d06f78b2882f9e1a78266c6c72fca25426599da3440f1be4d8a1c2",
               14771288},
          }},
      },
      {
          "realplksr-4x",
          "RealPLKSR 4×→2×",
          "4× supersampled faithful sharpening downscaled cleanly to 2× — ideal for prescans (14.5 MB, GPU)",
          "MIT",
          "RealPLKSR_4x.mlmodelc",
          "cpu_and_gpu",
          15157485,
          false,
          true,
          {{
              {"Manifest.json",
               "https://huggingface.co/gumka/realplksr-coreml/resolve/main/"
               "RealPLKSR-4x.mlpackage/Manifest.json",
               "94073179de762b0f3e1d28c4615d263e838847d0e391e19b60e682df2423c575",
               617},
              {"Data/com.apple.CoreML/model.mlmodel",
               "https://huggingface.co/gumka/realplksr-coreml/resolve/main/"
               "RealPLKSR-4x.mlpackage/Data/com.apple.CoreML/model.mlmodel",
               "922cb5784713bb01a1f1fc80e0f8a0e210ca506aae6df88f5931c0e769540f45",
               344036},
              {"Data/com.apple.CoreML/weights/weight.bin",
               "https://huggingface.co/gumka/realplksr-coreml/resolve/main/"
               "RealPLKSR-4x.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
               "da081b4a3aad61e6533f6a900155b3b583bb0433c8f8a0e719c3c649dee4a4ec",
               14812832},
          }},
      },
      {
          "nomos2-esrgan-4x",
          "Nomos2 ESRGAN 4×→2×",
          "High-quality Real-ESRGAN trained to clean DXT compression artifacts — great for prescans (32.5 MB, ANE)",
          "CC-BY-4.0",
          "4xNomos2_otf_esrgan.mlmodelc",
          "cpu_and_ne",
          34112890,
          false,
          true,
          {{
              {"Manifest.json",
               "https://huggingface.co/local-vision-models/"
               "4xnomos2-otf-esrgan-coreml/resolve/main/upscale.mlpackage/"
               "Manifest.json",
               "506718f1d56c5299a14911f219c8ff436d687a7919ece41778abc8bc258f80c3",
               617},
              {"Data/com.apple.CoreML/model.mlmodel",
               "https://huggingface.co/local-vision-models/"
               "4xnomos2-otf-esrgan-coreml/resolve/main/upscale.mlpackage/"
               "Data/com.apple.CoreML/model.mlmodel",
               "19fa4530feadafb2692917474efc736560eb8f8ebba62b0558ff36c1b779a26b",
               671377},
              {"Data/com.apple.CoreML/weights/weight.bin",
               "https://huggingface.co/local-vision-models/"
               "4xnomos2-otf-esrgan-coreml/resolve/main/upscale.mlpackage/"
               "Data/com.apple.CoreML/weights/weight.bin",
               "971444ba35bcee5fc3d54b1a1b524d7e96f2d8e28e4a6093a93c4e973d3b7009",
               33440896},
          }},
      },
      {
          "nomos2-dat2-4x",
          "Nomos2 HQ DAT2 4×→2×",
          "Maximum-quality transformer super-resolution downscaled to 2× — slowest, best for overnight prescans (37.4 MB, GPU)",
          "CC-BY-4.0",
          "4xNomos2_hq_dat2.mlmodelc",
          "cpu_and_gpu",
          39200357,
          false,
          true,
          {{
              {"Manifest.json",
               "https://huggingface.co/local-vision-models/"
               "4xnomos2-hq-dat2-coreml/resolve/main/upscale.mlpackage/"
               "Manifest.json",
               "e9c590c98788a5c485e7f8efaf2a99cfe411b41bb531dcb748ceef05d2fc1285",
               617},
              {"Data/com.apple.CoreML/model.mlmodel",
               "https://huggingface.co/local-vision-models/"
               "4xnomos2-hq-dat2-coreml/resolve/main/upscale.mlpackage/"
               "Data/com.apple.CoreML/model.mlmodel",
               "a863cac20ff21d93d750fd70f0e0ceac530f5a8ff1a6b5bb89adca38fe26c188",
               2279868},
              {"Data/com.apple.CoreML/weights/weight.bin",
               "https://huggingface.co/local-vision-models/"
               "4xnomos2-hq-dat2-coreml/resolve/main/upscale.mlpackage/"
               "Data/com.apple.CoreML/weights/weight.bin",
               "7d587a98c320c3219253bf8ad01e4bfdd99da2a3bf9eff341748ac33f7c98a3a",
               36919872},
          }},
      },
  }};
  return kCatalog;
}

const CuratedModelSpec* FindModelSpec(const std::string& id) {
  for (const auto& m : ModelCatalog()) {
    if (id == m.id) return &m;
  }
  return nullptr;
}

std::filesystem::path ModelsRoot() {
#if defined(XE_GPU_METAL)
  return xe::gpu::metal::TextureUpscaler::DefaultModelsRoot();
#else
  return {};
#endif
}

struct PendingSettings {
  bool dirty = false;
  std::optional<std::filesystem::path> upscaler_model;
  std::optional<std::string> generated_filter;
  std::optional<bool> auto_upscale;
  std::optional<std::string> pack_name;
};

struct CachedInventory {
  std::chrono::steady_clock::time_point last_scan{};
  bool valid = false;
  uint64_t cache_bytes = 0;
  std::vector<std::string> installed_packs;
  std::vector<bool> model_installed;
#if defined(XE_GPU_METAL)
  std::vector<xe::gpu::metal::TextureSet> sets;
#endif
  // The folder the upscaler in use saves to; empty with upscaling off.
  std::string current_set;
  uint64_t free_bytes = 0;
};

struct JobController {
  std::mutex mutex;
  std::string state = "idle";
  std::string phase = "idle";
  std::string message =
      "Ready. Choose an upscaler above for automatic 2× textures with zero setup.";
  uint32_t completed = 0;
  uint32_t total = 0;
  double eta_seconds = 0.0;
  bool running = false;
  std::atomic<bool> cancel_requested{false};
  std::atomic<bool> inventory_dirty{true};
  bool inventory_scanning = false;
  CachedInventory inventory;
  PendingSettings pending;
  std::thread worker;

  ~JobController() {
    cancel_requested.store(true);
    if (worker.joinable()) {
      worker.join();
    }
  }
};

JobController& Controller() {
  static JobController* controller = new JobController();
  return *controller;
}

bool Ready() {
#if defined(XE_GPU_METAL)
  return !EffectiveTexturePackRoot().empty();
#else
  return false;
#endif
}

// The folder under generated/ that `filter` with `model` saves to.
std::string SetNameFor(const std::string& filter,
                       const std::filesystem::path& model) {
#if defined(XE_GPU_METAL)
  using namespace xe::gpu::metal;
  const UpscalerFilter parsed = TextureUpscaler::ParseFilter(filter);
  return GeneratedSetName(TextureUpscaler::CanonicalFilterName(parsed),
                          parsed == UpscalerFilter::kCoreML2x
                              ? TextureUpscaler::ResolveModelPath(model)
                              : std::filesystem::path{});
#else
  return filter;
#endif
}

CachedInventory ScanInventory(const std::filesystem::path& root,
                              const std::filesystem::path& models_dir,
                              const std::string& filter,
                              const std::filesystem::path& model) {
  CachedInventory inventory;
  inventory.valid = true;
  inventory.current_set = SetNameFor(filter, model);

  // Scan installed curated CoreML models.
  inventory.model_installed.assign(ModelCatalog().size(), false);
  std::error_code ec;
  for (size_t i = 0; i < ModelCatalog().size(); ++i) {
    const auto p = models_dir / ModelCatalog()[i].dir_name;
    inventory.model_installed[i] =
        !models_dir.empty() && std::filesystem::is_directory(p, ec);
  }

  // Scan installed custom packs.
  std::set<std::string> packs;
  if (!root.empty() && std::filesystem::is_directory(root, ec)) {
    for (std::filesystem::directory_iterator tit(root, ec), tend;
         !ec && tit != tend; tit.increment(ec)) {
      if (!tit->is_directory(ec)) continue;
      const std::string folder_name = tit->path().filename().string();
      if (folder_name.empty() || folder_name[0] == '.') continue;
      const auto packs_dir = tit->path() / "packs";
      if (std::filesystem::is_directory(packs_dir, ec)) {
        for (std::filesystem::directory_iterator pit(packs_dir, ec), pend;
             !ec && pit != pend; pit.increment(ec)) {
          if (pit->is_directory(ec)) {
            const auto name = pit->path().filename().string();
            if (!name.empty() && name[0] != '.') {
              packs.insert(name);
            }
          }
        }
      }
    }
  }
  inventory.installed_packs.assign(packs.begin(), packs.end());
#if defined(XE_GPU_METAL)
  inventory.sets = xe::gpu::metal::ScanTextureSets(root);
  for (const auto& set : inventory.sets) {
    inventory.cache_bytes += set.bytes;
  }
#endif
  // The textures folder may not exist yet: ask of the folder it will be in.
  for (auto at = root; !at.empty() && !inventory.free_bytes;
       at = at.parent_path()) {
    const auto space = std::filesystem::space(at, ec);
    if (!ec) {
      inventory.free_bytes = space.available;
    }
    if (at == at.parent_path()) {
      break;
    }
  }
  return inventory;
}

// There can be tens of thousands of textures, on a slow disk at that, and this
// is asked for on the main thread: they are counted elsewhere, and the
// dashboard hears of a change with its next poll.
void RefreshInventoryLocked(JobController& c) {
  if (c.inventory_scanning ||
      (c.inventory.valid && !c.inventory_dirty.load() &&
       std::chrono::steady_clock::now() - c.inventory.last_scan <
           std::chrono::seconds(5))) {
    return;
  }
  if (!c.inventory.valid) {
    c.inventory.model_installed.assign(ModelCatalog().size(), false);
  }
  c.inventory_dirty.store(false);
  c.inventory_scanning = true;
  auto root = EffectiveTexturePackRoot();
  auto models_dir = ModelsRoot();
  auto filter = cvars::texture_generated_filter;
  auto model = cvars::texture_upscaler_model;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    CachedInventory found = ScanInventory(root, models_dir, filter, model);
    auto& controller = Controller();
    std::lock_guard lock(controller.mutex);
    found.last_scan = std::chrono::steady_clock::now();
    controller.inventory = std::move(found);
    controller.inventory_scanning = false;
  });
}

void SetJobStatus(const std::string& st, const std::string& ph,
                  const std::string& msg, uint32_t done, uint32_t tot,
                  double eta, bool run) {
  auto& c = Controller();
  std::lock_guard lock(c.mutex);
  c.state = st;
  c.phase = ph;
  c.message = msg;
  c.completed = done;
  c.total = tot;
  c.eta_seconds = eta;
  c.running = run;
}

bool DownloadFileSync(const std::string& url_str,
                      const std::filesystem::path& dest,
                      std::atomic<bool>& cancel_flag,
                      const std::function<void(int64_t, int64_t)>& on_progress,
                      std::string& error_out) {
  @autoreleasepool {
    NSURL* url =
        [NSURL URLWithString:[NSString stringWithUTF8String:url_str.c_str()]];
    if (!url) {
      error_out = "invalid model URL";
      return false;
    }
    XeniaTextureDownloadDelegate* delegate =
        [[XeniaTextureDownloadDelegate alloc] init];
    delegate->destination = dest;
    delegate->on_progress = on_progress;
    delegate->done_sem = dispatch_semaphore_create(0);
    delegate->succeeded = false;

    NSURLSessionConfiguration* cfg =
        NSURLSessionConfiguration.ephemeralSessionConfiguration;
    cfg.timeoutIntervalForRequest = 30;
    cfg.timeoutIntervalForResource = 600;
    NSURLSession* session = [NSURLSession sessionWithConfiguration:cfg
                                                          delegate:delegate
                                                     delegateQueue:nil];
    NSURLSessionDownloadTask* task = [session downloadTaskWithURL:url];
    [task resume];
    [session finishTasksAndInvalidate];

    while (dispatch_semaphore_wait(
               delegate->done_sem,
               dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) != 0) {
      if (cancel_flag.load()) {
        [task cancel];
        dispatch_semaphore_wait(
            delegate->done_sem,
            dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        error_out = "cancelled";
        return false;
      }
    }
    if (!delegate->succeeded) {
      error_out = delegate->error_msg.empty() ? "download failed"
                                              : delegate->error_msg;
      return false;
    }
    return true;
  }
}

void RunModelInstall(const CuratedModelSpec& spec) {
  auto& c = Controller();
  const auto models_dir = ModelsRoot();
  if (models_dir.empty()) {
    SetJobStatus("failed", "idle", "Unable to locate macXenos models folder.", 0,
                 0, 0.0, false);
    return;
  }

  std::error_code ec;
  const auto staging = models_dir / (std::string(".install-") + spec.id);
  std::filesystem::remove_all(staging, ec);
  const auto pkg_dir = staging / (std::string(spec.id) + ".mlpackage");
  std::filesystem::create_directories(pkg_dir, ec);
  if (ec) {
    SetJobStatus("failed", "idle", "Could not create model staging folder.", 0,
                 0, 0.0, false);
    return;
  }

  const uint32_t total_kb =
      uint32_t(std::max<uint64_t>(1, spec.total_bytes / 1024));
  uint64_t prior_bytes = 0;
  SetJobStatus("running", "downloading",
               fmt::format("Downloading {} ({})…", spec.name,
                           FormatBytes(spec.total_bytes)),
               0, total_kb, 0.0, true);

  for (const auto& f : spec.files) {
    if (c.cancel_requested.load()) {
      std::filesystem::remove_all(staging, ec);
      SetJobStatus("cancelled", "idle",
                   fmt::format("{} installation cancelled.", spec.name), 0, 0,
                   0.0, false);
      return;
    }
    const auto dst = pkg_dir / f.rel_path;
    std::string err;
    const bool ok = DownloadFileSync(
        f.url, dst, c.cancel_requested,
        [&](int64_t written, int64_t expected) {
          (void)expected;
          const uint64_t cur = prior_bytes + uint64_t(std::max<int64_t>(0, written));
          const uint32_t done_kb =
              uint32_t(std::min<uint64_t>(total_kb, cur / 1024));
          SetJobStatus("running", "downloading",
                       fmt::format("Downloading {} ({} / {})…", spec.name,
                                   FormatBytes(cur),
                                   FormatBytes(spec.total_bytes)),
                       done_kb, total_kb, 0.0, true);
        },
        err);
    if (!ok) {
      std::filesystem::remove_all(staging, ec);
      if (c.cancel_requested.load()) {
        SetJobStatus("cancelled", "idle",
                     fmt::format("{} installation cancelled.", spec.name), 0, 0,
                     0.0, false);
      } else {
        SetJobStatus("failed", "idle",
                     fmt::format("Failed to download {}: {}.", spec.name, err),
                     0, 0, 0.0, false);
      }
      return;
    }

    const auto actual_sha = FileSha256Hex(dst);
    if (actual_sha != f.sha256) {
      XELOGE("TextureJob: SHA-256 mismatch for {}: expected {}, got {}",
             f.rel_path, f.sha256, actual_sha);
      std::filesystem::remove_all(staging, ec);
      SetJobStatus(
          "failed", "idle",
          fmt::format("Integrity check failed for {} (SHA-256 mismatch).",
                      spec.name),
          0, 0, 0.0, false);
      return;
    }
    prior_bytes += f.size_bytes;
  }

  // Compile .mlpackage -> .mlmodelc natively with Apple CoreML.
  SetJobStatus("running", "compiling",
               fmt::format("Compiling {} for Apple Silicon…", spec.name),
               total_kb, total_kb, 0.0, true);

  std::filesystem::path final_dir = models_dir / spec.dir_name;
  std::string compile_err;
  bool compiled = false;
  @autoreleasepool {
    NSURL* pkg_url = [NSURL
        fileURLWithPath:[NSString stringWithUTF8String:pkg_dir.c_str()]];
    NSError* err = nil;
    NSURL* compiled_url = [MLModel compileModelAtURL:pkg_url error:&err];
    if (!compiled_url || err) {
      compile_err = err ? err.localizedDescription.UTF8String : "compile failed";
    } else {
      std::filesystem::path tmp_compiled(compiled_url.fileSystemRepresentation);
      std::filesystem::path backup = final_dir;
      backup += ".old";
      std::filesystem::remove_all(backup, ec);
      if (std::filesystem::exists(final_dir, ec)) {
        std::filesystem::rename(final_dir, backup, ec);
      }
      std::filesystem::create_directories(final_dir.parent_path(), ec);
      NSError* move_err = nil;
      NSURL* dst_url = [NSURL
          fileURLWithPath:[NSString stringWithUTF8String:final_dir.c_str()]];
      if ([NSFileManager.defaultManager copyItemAtURL:compiled_url
                                                toURL:dst_url
                                                error:&move_err]) {
        compiled = true;
        std::filesystem::remove_all(backup, ec);
      } else {
        compile_err = move_err ? move_err.localizedDescription.UTF8String
                               : "failed to install compiled model";
        if (std::filesystem::exists(backup, ec)) {
          std::filesystem::rename(backup, final_dir, ec);
        }
      }
      std::filesystem::remove_all(tmp_compiled, ec);
    }
  }
  std::filesystem::remove_all(staging, ec);

  if (!compiled) {
    SetJobStatus("failed", "idle",
                 fmt::format("Failed to compile {}: {}.", spec.name, compile_err),
                 0, 0, 0.0, false);
    return;
  }

  // Record recommended compute units sidecar so TextureUpscaler picks ANE vs GPU.
  {
    std::ofstream out(final_dir / "compute_units.txt", std::ios::trunc);
    out << spec.compute_units << "\n";
  }

  {
    std::lock_guard lock(c.mutex);
    c.pending.dirty = true;
    c.pending.upscaler_model = final_dir;
    c.pending.generated_filter = "coreml-2x";
    c.pending.auto_upscale = true;
    c.inventory_dirty.store(true);
  }

  XELOGI("TextureJob: installed CoreML model {} at {}", spec.name,
         final_dir.string());
  SetJobStatus(
      "completed", "idle",
      fmt::format("{} installed and enabled for AI 2× upscaling.", spec.name),
      total_kb, total_kb, 0.0, false);
}

bool ExtractZipWithDitto(const std::filesystem::path& zip_path,
                         const std::filesystem::path& dest_dir,
                         std::string& error_out) {
  @autoreleasepool {
    NSTask* task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
    task.arguments = @[
      @"-x",
      @"-k",
      [NSString stringWithUTF8String:zip_path.c_str()],
      [NSString stringWithUTF8String:dest_dir.c_str()],
    ];
    NSPipe* err_pipe = [NSPipe pipe];
    task.standardError = err_pipe;
    NSError* err = nil;
    if (![task launchAndReturnError:&err]) {
      error_out = err ? err.localizedDescription.UTF8String : "ditto failed";
      return false;
    }
    [task waitUntilExit];
    if (task.terminationStatus != 0) {
      NSData* data = [err_pipe.fileHandleForReading readDataToEndOfFile];
      NSString* msg = [[NSString alloc] initWithData:data
                                            encoding:NSUTF8StringEncoding];
      error_out = msg.length ? msg.UTF8String : "archive extraction failed";
      return false;
    }
    return true;
  }
}

uint32_t CopyPngTree(const std::filesystem::path& src_dir,
                     const std::filesystem::path& dst_dir) {
  std::error_code ec;
  std::filesystem::create_directories(dst_dir, ec);
  uint32_t copied = 0;
  for (std::filesystem::directory_iterator it(src_dir, ec), end;
       !ec && it != end; it.increment(ec)) {
    if (!it->is_regular_file(ec)) continue;
    auto ext = it->path().extension().string();
    std::transform(ext.begin(), ext.end(), ext.begin(),
                   [](unsigned char ch) { return char(std::tolower(ch)); });
    if (ext != ".png") continue;
    std::filesystem::copy_file(
        it->path(), dst_dir / it->path().filename(),
        std::filesystem::copy_options::overwrite_existing, ec);
    if (!ec) ++copied;
  }
  return copied;
}

void RunImportPack(const std::filesystem::path& source_path) {
  auto& c = Controller();
  const auto root = EffectiveTexturePackRoot();
  if (root.empty()) {
    SetJobStatus("failed", "idle", "Unable to locate macXenos textures folder.",
                 0, 0, 0.0, false);
    return;
  }

  std::error_code ec;
  std::filesystem::path work_dir;
  std::filesystem::path inspect_root = source_path;
  std::string default_pack_name = source_path.stem().string();
  if (default_pack_name.empty()) default_pack_name = "imported-pack";

  if (std::filesystem::is_regular_file(source_path, ec)) {
    auto ext = source_path.extension().string();
    std::transform(ext.begin(), ext.end(), ext.begin(),
                   [](unsigned char ch) { return char(std::tolower(ch)); });
    if (ext != ".zip") {
      SetJobStatus("failed", "idle",
                   "Choose a .zip texture pack archive or a folder.", 0, 0, 0.0,
                   false);
      return;
    }
    SetJobStatus("running", "importing",
                 fmt::format("Extracting {}…", source_path.filename().string()),
                 0, 0, 0.0, true);
    work_dir = root / ".import-staging";
    std::filesystem::remove_all(work_dir, ec);
    std::filesystem::create_directories(work_dir, ec);
    std::string err;
    if (!ExtractZipWithDitto(source_path, work_dir, err)) {
      std::filesystem::remove_all(work_dir, ec);
      SetJobStatus("failed", "idle",
                   fmt::format("Could not extract archive: {}.", err), 0, 0,
                   0.0, false);
      return;
    }
    inspect_root = work_dir;
  } else if (!std::filesystem::is_directory(source_path, ec)) {
    SetJobStatus("failed", "idle", "Selected pack file or folder not found.", 0,
                 0, 0.0, false);
    return;
  }

  SetJobStatus("running", "importing", "Installing texture pack…", 0, 0, 0.0,
               true);

  // Unwrap single wrapper folder (ignoring __MACOSX and dot-entries) unless
  // that wrapper itself already carries a [TITLE_ID].
  for (int depth = 0; depth < 3; ++depth) {
#if defined(XE_GPU_METAL)
    if (xe::gpu::metal::PackTitle(inspect_root.filename().string()) != 0) break;
#endif
    std::vector<std::filesystem::path> entries;
    for (std::filesystem::directory_iterator it(inspect_root, ec), end;
         !ec && it != end; it.increment(ec)) {
      const auto fn = it->path().filename().string();
      if (fn.empty() || fn[0] == '.' || fn == "__MACOSX") continue;
      entries.push_back(it->path());
    }
    if (entries.size() == 1 && std::filesystem::is_directory(entries[0], ec)) {
      inspect_root = entries[0];
    } else {
      break;
    }
  }

  uint32_t imported_pngs = 0;
  uint32_t imported_titles = 0;
  std::string first_pack_name;

  auto install_title_dir = [&](const std::filesystem::path& src_title_dir) {
#if defined(XE_GPU_METAL)
    const std::string src_folder_name = src_title_dir.filename().string();
    const uint32_t tid = xe::gpu::metal::PackTitle(src_folder_name);
    if (!tid) return;
    std::string src_title_name;
    if (auto bracket = src_folder_name.find('[');
        bracket != std::string::npos && bracket > 0) {
      src_title_name = src_folder_name.substr(0, bracket);
    }
    std::filesystem::path dst_title_dir =
        xe::gpu::metal::ResolveOrUpgradePackTitleFolder(root, tid,
                                                        src_title_name);
    if (dst_title_dir.empty()) {
      dst_title_dir = root / src_title_dir.filename();
    }
    uint32_t title_pngs = 0;
    const auto src_packs = src_title_dir / "packs";
    if (std::filesystem::is_directory(src_packs, ec)) {
      for (std::filesystem::directory_iterator pit(src_packs, ec), pend;
           !ec && pit != pend; pit.increment(ec)) {
        if (!pit->is_directory(ec)) continue;
        const auto pname = pit->path().filename().string();
        if (!xe::gpu::metal::PackComponent(pname)) continue;
        const uint32_t n =
            CopyPngTree(pit->path(), dst_title_dir / "packs" / pname);
        if (n > 0) {
          title_pngs += n;
          if (first_pack_name.empty()) first_pack_name = pname;
        }
      }
    }
    // Also accept PNGs directly inside the [TITLE_ID] folder as a pack.
    const uint32_t direct = CopyPngTree(
        src_title_dir, dst_title_dir / "packs" / default_pack_name);
    if (direct > 0) {
      title_pngs += direct;
      if (first_pack_name.empty()) first_pack_name = default_pack_name;
    }
    if (title_pngs > 0) {
      imported_pngs += title_pngs;
      ++imported_titles;
    }
#else
    (void)src_title_dir;
#endif
  };

#if defined(XE_GPU_METAL)
  if (xe::gpu::metal::PackTitle(inspect_root.filename().string()) != 0) {
    install_title_dir(inspect_root);
  } else {
    for (std::filesystem::directory_iterator it(inspect_root, ec), end;
         !ec && it != end; it.increment(ec)) {
      if (it->is_directory(ec) &&
          xe::gpu::metal::PackTitle(it->path().filename().string()) != 0) {
        install_title_dir(it->path());
      }
    }
  }
#endif

  if (!work_dir.empty()) {
    std::filesystem::remove_all(work_dir, ec);
  }

  if (imported_pngs == 0) {
    SetJobStatus(
        "failed", "idle",
        "No matching PNG textures found. Pack folders should include the "
        "game's 8-digit Title ID in brackets, e.g. Game Name [434307FC].",
        0, 0, 0.0, false);
    return;
  }

  {
    std::lock_guard lock(c.mutex);
    c.inventory_dirty.store(true);
    if (!first_pack_name.empty()) {
      c.pending.dirty = true;
      c.pending.pack_name = first_pack_name;
    }
  }
  SetJobStatus("completed", "idle",
               fmt::format("Imported {} textures across {} game(s) into pack '{}'.",
                           imported_pngs, imported_titles, first_pack_name),
               imported_pngs, imported_pngs, 0.0, false);
}

#if defined(XE_GPU_METAL)
struct WorkItem {
  std::filesystem::path input_path;
  std::filesystem::path output_path;
  bool is_xet1 = false;
};

// Reads a .xet1 capture, decodes mip 0 to RGBA8, and writes its canonical PNG
// to dumps/<canonical_id>.png (or returns the decoded RGBA8 for upscaling).
bool DecodeXet1Mip0(const std::filesystem::path& path, uint32_t& out_w,
                    uint32_t& out_h, bool& out_wrap,
                    std::string& out_canonical_id,
                    std::vector<uint8_t>& out_rgba) {
  std::error_code ec;
  auto size = std::filesystem::file_size(path, ec);
  if (ec || size < 32 || size > (64u << 20)) return false;
  std::vector<uint8_t> data(size);
  std::ifstream in(path, std::ios::binary);
  in.read(reinterpret_cast<char*>(data.data()), size);
  if (!in) return false;

  auto canonical = xe::gpu::metal::PackCanonicalBytes(data);
  if (canonical.empty()) return false;

  auto word = [&](size_t offset) {
    uint32_t v = 0;
    for (unsigned b = 0; b < 4; ++b) {
      v |= uint32_t(data[offset + b]) << (8 * b);
    }
    return v;
  };
  out_w = word(8);
  out_h = word(12);
  const uint32_t levels = word(16);
  const uint32_t format = word(20);
  out_wrap = levels > 1;
  out_canonical_id = "bcv1-" + ContentId(canonical);

  out_rgba.resize(size_t(out_w) * out_h * 4);
  xe::gpu::metal::PackDecodeBCFormat(data.data() + 32, out_w, out_h, format,
                                     out_rgba.data());
  return true;
}

bool LoadPngRgba(const std::filesystem::path& path, uint32_t& out_w,
                 uint32_t& out_h, std::vector<uint8_t>& out_rgba) {
  std::error_code ec;
  auto size = std::filesystem::file_size(path, ec);
  if (ec || size < 8 || size > (64u << 20)) return false;
  std::vector<uint8_t> encoded(size);
  std::ifstream in(path, std::ios::binary);
  in.read(reinterpret_cast<char*>(encoded.data()), size);
  if (!in) return false;
  const uint8_t signature[] = {137, 80, 78, 71, 13, 10, 26, 10};
  if (std::memcmp(encoded.data(), signature, 8) != 0) return false;

  int w = 0, h = 0, channels = 0;
  if (!stbi_info_from_memory(encoded.data(), int(size), &w, &h, &channels) ||
      w < 64 || h < 64 || w > 2048 || h > 2048 ||
      stbi_is_16_bit_from_memory(encoded.data(), int(size))) {
    return false;
  }
  std::unique_ptr<stbi_uc, decltype(&stbi_image_free)> pixels(
      stbi_load_from_memory(encoded.data(), int(size), &w, &h, &channels, 4),
      stbi_image_free);
  if (!pixels) return false;
  out_w = uint32_t(w);
  out_h = uint32_t(h);
  out_rgba.assign(pixels.get(), pixels.get() + size_t(out_w) * out_h * 4);
  return true;
}

void RunNativeJob(const std::string& mode, const std::filesystem::path& root,
                  const std::string& configured_filter,
                  const std::filesystem::path& coreml_model) {
  auto& c = Controller();
  using xe::gpu::metal::TextureUpscaler;
  using xe::gpu::metal::UpscalerFilter;

  const bool do_upscale = (mode == "prepare" || mode == "dump_scale");
  UpscalerFilter filter = TextureUpscaler::ParseFilter(configured_filter);
  if (filter == UpscalerFilter::kNone) {
    filter = UpscalerFilter::kMetalFX2x;
  }
  const std::string filter_name = TextureUpscaler::CanonicalFilterName(filter);

  SetJobStatus("running", "scanning", "Scanning texture folder…", 0, 0, 0.0,
               true);

  std::vector<std::filesystem::path> title_dirs;
  std::error_code ec;
  for (std::filesystem::directory_iterator it(root, ec), end; !ec && it != end;
       it.increment(ec)) {
    if (!it->is_directory(ec)) continue;
    const auto name = it->path().filename().string();
    if (xe::gpu::metal::PackTitle(name) != 0 ||
        std::filesystem::is_directory(it->path() / "dumps", ec) ||
        std::filesystem::is_directory(it->path() / "captures", ec)) {
      title_dirs.push_back(it->path());
    }
  }
  if (title_dirs.empty() &&
      (std::filesystem::is_directory(root / "dumps", ec) ||
       std::filesystem::is_directory(root / "captures", ec))) {
    title_dirs.push_back(root);
  }

  // Step 1: Convert any .xet1 captures into dumps/*.png.
  uint32_t converted_captures = 0;
  for (const auto& dir : title_dirs) {
    if (c.cancel_requested.load()) {
      SetJobStatus("cancelled", "idle", "Texture job cancelled.", 0, 0, 0.0,
                   false);
      return;
    }
    const auto captures_dir = dir / "captures";
    if (!std::filesystem::is_directory(captures_dir, ec)) continue;
    for (std::filesystem::directory_iterator it(captures_dir, ec), end;
         !ec && it != end; it.increment(ec)) {
      if (c.cancel_requested.load()) {
        SetJobStatus("cancelled", "idle", "Texture job cancelled.", 0, 0, 0.0,
                     false);
        return;
      }
      if (!it->is_regular_file(ec) || it->path().extension() != ".xet1") {
        continue;
      }
      uint32_t w = 0, h = 0;
      bool wrap = false;
      std::string canonical_id;
      std::vector<uint8_t> rgba;
      if (!DecodeXet1Mip0(it->path(), w, h, wrap, canonical_id, rgba)) continue;
      const auto dump_path = dir / "dumps" / (canonical_id + ".png");
      if (!std::filesystem::exists(dump_path, ec)) {
        if (TextureUpscaler::WritePngAtomic(dump_path, rgba.data(), w, h)) {
          ++converted_captures;
        }
      }
    }
  }

  // Step 2: Gather dumps/*.png items.
  const std::string set_name = SetNameFor(filter_name, coreml_model);
  std::vector<WorkItem> items;
  uint32_t already_cached = 0;
  for (const auto& dir : title_dirs) {
    const auto dumps_dir = dir / "dumps";
    if (!std::filesystem::is_directory(dumps_dir, ec)) continue;
    if (do_upscale) {
      xe::gpu::metal::AdoptSharedModelSet(dir, set_name);
    }
    const auto out_dir = dir / "generated" / set_name;
    for (std::filesystem::directory_iterator it(dumps_dir, ec), end;
         !ec && it != end; it.increment(ec)) {
      if (!it->is_regular_file(ec) || it->path().extension() != ".png") {
        continue;
      }
      const auto out_path = out_dir / it->path().filename();
      if (do_upscale && std::filesystem::exists(out_path, ec)) {
        ++already_cached;
        continue;
      }
      items.push_back({it->path(), out_path, false});
    }
  }

  if (!do_upscale) {
    const auto summary = fmt::format(
        "Found {} dumped PNG textures ({} newly converted from captures).",
        items.size() + already_cached, converted_captures);
    SetJobStatus("completed", "idle", summary, uint32_t(items.size()),
                 uint32_t(items.size()), 0.0, false);
    return;
  }

  if (items.empty()) {
    const auto summary =
        already_cached > 0
            ? fmt::format("All {} dumped textures are already upscaled for {}.",
                          already_cached, filter_name)
            : "No dumped textures found yet. Turn on a built-in upscaler to "
              "enhance textures automatically during gameplay, or enable "
              "'Dump textures as PNG' to export them.";
    SetJobStatus("completed", "idle", summary, already_cached, already_cached,
                 0.0, false);
    return;
  }

  TextureUpscaler upscaler;
  if (!upscaler.Initialize(nullptr, coreml_model)) {
    SetJobStatus("failed", "idle",
                 "Failed to initialize native Metal texture upscaler.", 0,
                 uint32_t(items.size()), 0.0, false);
    return;
  }

  if (filter == UpscalerFilter::kCoreML2x && !upscaler.HasCoreMLModel()) {
    SetJobStatus("failed", "idle",
                 "AI 2× (CoreML) is selected, but no AI model is installed yet. "
                 "Click Install on a model above.",
                 0, uint32_t(items.size()), 0.0, false);
    return;
  }

  const uint32_t total = uint32_t(items.size());
  uint32_t done = 0;
  uint32_t succeeded = 0;
  uint32_t failed = 0;
  const auto started = std::chrono::steady_clock::now();

  SetJobStatus("running", "upscaling",
               fmt::format("Upscaling {} textures with {}…", total, filter_name),
               0, total, 0.0, true);

  for (const auto& item : items) {
    if (c.cancel_requested.load()) {
      c.inventory_dirty.store(true);
      SetJobStatus("cancelled", "idle",
                   fmt::format("Cancelled after {} / {} textures.", done, total),
                   done, total, 0.0, false);
      return;
    }

    uint32_t w = 0, h = 0;
    std::vector<uint8_t> src_rgba;
    std::vector<uint8_t> dst_rgba;
    bool ok = false;
    if (LoadPngRgba(item.input_path, w, h, src_rgba)) {
      const bool wrap = Pow2(w) && Pow2(h);
      if (upscaler.Upscale2x(src_rgba.data(), w, h, wrap, filter, dst_rgba)) {
        ok = TextureUpscaler::WritePngAtomic(item.output_path, dst_rgba.data(),
                                             w * 2, h * 2);
      }
    }
    ++done;
    if (ok) {
      ++succeeded;
    } else {
      ++failed;
      XELOGW("TextureJob: failed to upscale {}", item.input_path.string());
    }

    const double elapsed =
        std::chrono::duration<double>(std::chrono::steady_clock::now() - started)
            .count();
    const double eta =
        done > 0 ? (elapsed / double(done)) * double(total - done) : 0.0;
    SetJobStatus("running", "upscaling",
                 fmt::format("Upscaling with {} ({} / {})…", filter_name, done,
                             total),
                 done, total, eta, true);
  }

  c.inventory_dirty.store(true);
  const auto summary =
      failed == 0
          ? fmt::format("Upscaled {} textures with {} ({} already cached).",
                        succeeded, filter_name, already_cached)
          : fmt::format("Upscaled {} textures with {} ({} skipped/failed, {} "
                        "already cached).",
                        succeeded, filter_name, failed, already_cached);
  SetJobStatus("completed", "idle", summary, done, total, 0.0, false);
}

// ============================================================================
// Native zero-dependency ahead-of-time Game Texture Scanner & Batch Upscaler
// Supports .iso (GDFX), .zar (ZArchive), STFS/GOD packages, and extracted game
// folders/.xex. Extracts BC1/BC2/BC3 color/UI textures from Capcom #EAF/#EMB/
// #EMZ, Criterion bnd2, Valve VTFX v8, Bethesda BSA v104, and standalone DDS,
// then upscales directly into <Game Name> [<TITLEID>]/generated/<filter>/.
// ============================================================================

constexpr size_t kMaxArchiveBytes = 128u << 20;
constexpr size_t kMaxGameFiles = 100000;

std::string LowerAscii(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(),
                 [](unsigned char ch) { return char(std::tolower(ch)); });
  return s;
}

bool EndsWithAscii(const std::string& s, const char* suffix) {
  const size_t slen = std::strlen(suffix);
  return s.size() >= slen &&
         std::memcmp(s.data() + s.size() - slen, suffix, slen) == 0;
}

uint32_t ReadBe32(const uint8_t* p) {
  return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) |
         (uint32_t(p[2]) << 8) | uint32_t(p[3]);
}

uint16_t ReadBe16(const uint8_t* p) {
  return uint16_t((uint16_t(p[0]) << 8) | uint16_t(p[1]));
}

uint32_t ReadLe32(const uint8_t* p) {
  return uint32_t(p[0]) | (uint32_t(p[1]) << 8) | (uint32_t(p[2]) << 16) |
         (uint32_t(p[3]) << 24);
}

uint32_t FullMipLevels(uint32_t w, uint32_t h) {
  uint32_t levels = 0;
  for (uint32_t n = std::max(w, h); n; n >>= 1) ++levels;
  return levels;
}

// Clean region/language/disc tags from a disc image filename:
// "Ultra Street Fighter IV (World) (En,Ja,...)" -> "Ultra Street Fighter IV".
std::string CleanGameFilename(std::string name) {
  for (;;) {
    while (!name.empty() &&
           std::isspace(static_cast<unsigned char>(name.back()))) {
      name.pop_back();
    }
    if (name.empty() || (name.back() != ')' && name.back() != ']')) break;
    const char open = name.back() == ')' ? '(' : '[';
    const size_t start = name.rfind(open);
    if (start == std::string::npos || start == 0) break;
    name.erase(start);
  }
  while (!name.empty() &&
         std::isspace(static_cast<unsigned char>(name.back()))) {
    name.pop_back();
  }
  return name;
}

uint32_t ParseXexTitleId(const std::vector<uint8_t>& data) {
  if (data.size() < 0x18 || std::memcmp(data.data(), "XEX2", 4) != 0) return 0;
  const uint32_t count = std::min<uint32_t>(ReadBe32(data.data() + 0x14), 256);
  for (uint32_t i = 0; i < count; ++i) {
    const size_t entry = 0x18 + size_t(i) * 8;
    if (entry + 8 > data.size()) break;
    if (ReadBe32(data.data() + entry) ==
        xex2_header_keys::XEX_HEADER_EXECUTION_INFO) {
      const size_t info = ReadBe32(data.data() + entry + 4);
      const size_t tid_off = info + offsetof(xex2_opt_execution_info, title_id);
      if (tid_off + 4 <= data.size()) {
        return ReadBe32(data.data() + tid_off);
      }
    }
  }
  return 0;
}

bool InflateBuffer(const uint8_t* src, size_t src_len, size_t expected_out,
                   bool raw_deflate, std::vector<uint8_t>& out) {
  if (expected_out == 0 || expected_out > kMaxArchiveBytes) return false;
  out.resize(expected_out);
  z_stream zs{};
  zs.next_in = const_cast<Bytef*>(reinterpret_cast<const Bytef*>(src));
  zs.avail_in = uInt(std::min<size_t>(src_len, UINT32_MAX));
  zs.next_out = reinterpret_cast<Bytef*>(out.data());
  zs.avail_out = uInt(expected_out);
  if (inflateInit2(&zs, raw_deflate ? -MAX_WBITS : MAX_WBITS) != Z_OK) {
    return false;
  }
  const int ret = inflate(&zs, Z_FINISH);
  const size_t total_out = zs.total_out;
  inflateEnd(&zs);
  return ret == Z_STREAM_END && total_out == expected_out;
}

bool IsExcludedNonColorPath(const std::string& raw_path) {
  std::string p = LowerAscii(raw_path);
  std::replace(p.begin(), p.end(), '\\', '/');
  // Capcom SF4 normal maps and VFX containers.
  if (p.find(".nml.emb") != std::string::npos ||
      p.find("/vfx/") != std::string::npos ||
      p.find(".vfx.") != std::string::npos) {
    return true;
  }
  // Common non-color texture suffixes on named DDS assets (normal/bump/spec/mask).
  if (EndsWithAscii(p, "_n.dds") || EndsWithAscii(p, "_nrm.dds") ||
      EndsWithAscii(p, "_norm.dds") || EndsWithAscii(p, "_normal.dds") ||
      EndsWithAscii(p, "_bump.dds") || EndsWithAscii(p, "_s.dds") ||
      EndsWithAscii(p, "_spec.dds") || EndsWithAscii(p, "_m.dds") ||
      EndsWithAscii(p, "_mask.dds") || EndsWithAscii(p, "_g.dds") ||
      EndsWithAscii(p, "_sk.dds")) {
    return true;
  }
  return false;
}

bool ShouldSkipFileByExtension(const std::string& lower_name) {
  static constexpr const char* kSkipExts[] = {
      ".xma", ".wma", ".wav", ".mp3", ".ogg", ".bik", ".xmv", ".wmv",
      ".mp4", ".avi", ".txt", ".xml", ".json", ".ini", ".cfg", ".xex",
      ".pdb", ".csv", ".log", ".html", ".lua", ".ttf", ".otf",
  };
  for (const char* ext : kSkipExts) {
    if (EndsWithAscii(lower_name, ext)) return true;
  }
  return false;
}

struct ExtractedTexture {
  std::string canonical_id;  // "bcv1-<hex>" or "bctop1-<hex>"
  uint32_t width = 0;
  uint32_t height = 0;
  uint32_t format = 0;  // 18=DXT1, 19=DXT3, 20=DXT5
  bool wrap = false;
  std::vector<uint8_t> bc_mip0;
};

using TextureEmitFn = std::function<void(ExtractedTexture&&)>;

bool ParseDdsTexture(const uint8_t* data, size_t len, ExtractedTexture& out) {
  if (len < 128 || std::memcmp(data, "DDS ", 4) != 0) return false;
  if (ReadLe32(data + 4) != 124) return false;
  const uint32_t h = ReadLe32(data + 12);
  const uint32_t w = ReadLe32(data + 16);
  const uint32_t levels = std::max(1u, ReadLe32(data + 28));
  uint32_t fmt = 0;
  if (std::memcmp(data + 84, "DXT1", 4) == 0) {
    fmt = 18;
  } else if (std::memcmp(data + 84, "DXT3", 4) == 0) {
    fmt = 19;
  } else if (std::memcmp(data + 84, "DXT5", 4) == 0) {
    fmt = 20;
  } else {
    return false;
  }
  if (w < 64 || w > 2048 || h < 64 || h > 2048) return false;
  if (levels != 1 && (!Pow2(w) || !Pow2(h) || levels > FullMipLevels(w, h))) {
    return false;
  }
  if (ReadLe32(data + 112) != 0) return false;  // Cube/volume unsupported.
  const uint32_t bpb = (fmt == 18) ? 8u : 16u;
  size_t total_payload = 0;
  size_t mip0_bytes = 0;
  for (uint32_t l = 0; l < levels; ++l) {
    const uint32_t mw = std::max(1u, w >> l);
    const uint32_t mh = std::max(1u, h >> l);
    const size_t bytes = size_t((mw + 3) / 4) * ((mh + 3) / 4) * bpb;
    if (l == 0) mip0_bytes = bytes;
    total_payload += bytes;
  }
  if (len != 128 + total_payload) return false;

  std::vector<uint8_t> xet(32 + total_payload);
  const std::array<uint32_t, 8> hdr = {0x31544558u, 1u, w,     h,
                                       levels,      fmt, 0x688u, 0u};
  std::memcpy(xet.data(), hdr.data(), 32);
  std::memcpy(xet.data() + 32, data + 128, total_payload);
  const auto canonical = xe::gpu::metal::PackCanonicalBytes(xet);
  if (canonical.empty()) return false;

  out.canonical_id = "bcv1-" + ContentId(canonical);
  out.width = w;
  out.height = h;
  out.format = fmt;
  out.wrap = levels > 1;
  out.bc_mip0.assign(data + 128, data + 128 + mip0_bytes);
  return true;
}

void WalkCapcomBlob(const uint8_t* data, size_t len, const std::string& path,
                    int depth, const std::atomic<bool>& cancel,
                    const TextureEmitFn& emit) {
  if (cancel.load() || depth > 8 || len < 16) return;
  if (IsExcludedNonColorPath(path)) return;

  if (std::memcmp(data, "#EMZ", 4) == 0) {
    const uint32_t raw_size = ReadLe32(data + 8);
    const uint32_t offset = ReadLe32(data + 12);
    if (raw_size == 0 || raw_size > kMaxArchiveBytes || offset < 16 ||
        offset >= len) {
      return;
    }
    std::vector<uint8_t> inflated;
    if (!InflateBuffer(data + offset, len - offset, raw_size,
                       /*raw_deflate=*/true, inflated)) {
      return;
    }
    WalkCapcomBlob(inflated.data(), inflated.size(), path, depth + 1, cancel,
                   emit);
    return;
  }

  if (std::memcmp(data, "#EMB", 4) == 0) {
    if (len < 32) return;
    bool be = false;
    if (data[4] == 0xFF && data[5] == 0xFE) {
      be = true;
    } else if (data[4] == 0xFE && data[5] == 0xFF) {
      be = false;
    } else {
      return;
    }
    auto rd32 = [&](size_t off) {
      return be ? ReadBe32(data + off) : ReadLe32(data + off);
    };
    const uint32_t count = rd32(12);
    const uint32_t table = rd32(24);
    if (count > 8192 || table < 32 ||
        uint64_t(table) + uint64_t(count) * 8 > len) {
      return;
    }
    const size_t table_end = size_t(table) + size_t(count) * 8;
    for (uint32_t i = 0; i < count; ++i) {
      if (cancel.load()) return;
      const size_t pos = size_t(table) + size_t(i) * 8;
      const uint32_t rel = rd32(pos);
      const uint32_t sz = rd32(pos + 4);
      if (rel == 0 && sz == 0) continue;
      const uint64_t start = uint64_t(pos) + uint64_t(rel);
      if (start < table_end || start + sz > len) continue;
      WalkCapcomBlob(data + start, sz, fmt::format("{}::{}", path, i),
                     depth + 1, cancel, emit);
    }
    return;
  }

  if (std::memcmp(data, "DDS ", 4) == 0) {
    ExtractedTexture tex;
    if (ParseDdsTexture(data, len, tex)) {
      emit(std::move(tex));
    }
  }
}

bool ReadVfsRange(vfs::File* file, size_t offset, size_t size,
                  std::vector<uint8_t>& out) {
  if (size == 0 || size > kMaxArchiveBytes) return false;
  out.resize(size);
  size_t read = 0;
  if (file->ReadSync(out, offset, &read) != 0 || read != size) {
    return false;
  }
  return true;
}

void ScanCapcomEaf(vfs::File* file, size_t file_size, const std::string& path,
                   const std::atomic<bool>& cancel,
                   const TextureEmitFn& emit) {
  if (file_size < 128) return;
  std::vector<uint8_t> head;
  if (!ReadVfsRange(file, 0, 128, head)) return;
  if (std::memcmp(head.data(), "#EAF", 4) != 0) return;
  const uint32_t count = ReadBe32(head.data() + 16);
  const uint64_t table_end = 128ull + uint64_t(count) * 288ull;
  if (count == 0 || count > 100000 || table_end > file_size) return;
  std::vector<uint8_t> table;
  if (!ReadVfsRange(file, 128, size_t(count) * 288, table)) return;

  for (uint32_t i = 0; i < count; ++i) {
    if (cancel.load()) return;
    const uint8_t* e = table.data() + size_t(i) * 288;
    const size_t name_len = strnlen(reinterpret_cast<const char*>(e), 256);
    std::string member_name(reinterpret_cast<const char*>(e), name_len);
    const std::string lower_member = LowerAscii(member_name);
    if (!EndsWithAscii(lower_member, ".emb") &&
        !EndsWithAscii(lower_member, ".emz") &&
        !EndsWithAscii(lower_member, ".dds")) {
      continue;
    }
    const std::string full_member = path + "::" + member_name;
    if (IsExcludedNonColorPath(full_member)) continue;
    const uint32_t off = ReadBe32(e + 260);
    const uint32_t sz = ReadBe32(e + 264);
    if (off < table_end || uint64_t(off) + uint64_t(sz) > file_size ||
        sz > kMaxArchiveBytes) {
      continue;
    }
    std::vector<uint8_t> blob;
    if (!ReadVfsRange(file, off, sz, blob)) continue;
    WalkCapcomBlob(blob.data(), blob.size(), full_member, 0, cancel, emit);
  }
}

size_t XboxTiledOffset2D(uint32_t x, uint32_t y, uint32_t pitch_blocks,
                         uint32_t bpb) {
  const uint64_t outer =
      ((uint64_t(y >> 5) * (pitch_blocks >> 5)) + (x >> 5)) << 6;
  const uint64_t inner = (uint64_t((y >> 1) & 7u) << 3) | (x & 7u);
  const uint64_t v = (outer | inner) * bpb;
  const uint64_t bank = (y >> 4) & 1u;
  const uint64_t pipe = ((x >> 3) & 3u) ^ (((y >> 3) & 1u) << 1);
  return size_t(((uint64_t(y & 1u) << 4) | (pipe << 6) | (bank << 11) |
                 (v & 15u) | (((v >> 4) & 1u) << 5) | (((v >> 5) & 7u) << 8) |
                 ((v >> 8) << 12)));
}

bool DecodeCriterionRasterBase(const std::vector<uint8_t>& hdr_blob,
                               const std::vector<uint8_t>& payload,
                               ExtractedTexture& out) {
  if (hdr_blob.size() != 64) return false;
  const uint32_t a = ReadBe32(hdr_blob.data() + 28);
  const uint32_t b = ReadBe32(hdr_blob.data() + 32);
  const uint32_t c = ReadBe32(hdr_blob.data() + 36);
  const uint32_t d = ReadBe32(hdr_blob.data() + 40);
  const uint32_t f = ReadBe32(hdr_blob.data() + 48);
  const uint32_t w = (c & 8191u) + 1u;
  const uint32_t h = ((c >> 13) & 8191u) + 1u;
  const uint32_t fmt = b & 63u;
  const uint32_t endian = (b >> 6) & 3u;
  if ((a & 3u) != 2u || ((a >> 2) & 255u) != 0 || ((f >> 9) & 3u) != 1u ||
      (b & (1u << 10)) != 0 || (c >> 26) != 0) {
    return false;
  }
  if (((d >> 1) & 4095u) != 0x688u || (d & 1u) != 0 || ((d >> 13) & 63u) != 0) {
    return false;
  }
  if ((fmt != 18u && fmt != 19u && fmt != 20u) || w < 64 || w > 2048 ||
      h < 64 || h > 2048) {
    return false;
  }
  if ((b >> 12) != 0) return false;
  const uint32_t pitch = ((a >> 22) & 511u) * 32u;
  if (pitch < w || (pitch % 4u) != 0) return false;

  const uint32_t bw = (w + 3u) / 4u;
  const uint32_t bh = (h + 3u) / 4u;
  const uint32_t bpb = (fmt == 18u) ? 8u : 16u;
  const bool tiled = (a >> 31) != 0;
  const uint32_t pitch_blocks = tiled ? ((pitch / 4u + 31u) & ~31u) : (pitch / 4u);
  if (!tiled && ((pitch_blocks * bpb) % 256u) != 0) return false;

  static constexpr uint8_t kPerm[4][4] = {
      {0, 1, 2, 3}, {1, 0, 3, 2}, {3, 2, 1, 0}, {2, 3, 0, 1}};
  const uint8_t* perm = kPerm[endian];
  std::vector<uint8_t> linear(size_t(bw) * bh * bpb);
  for (uint32_t by = 0; by < bh; ++by) {
    for (uint32_t bx = 0; bx < bw; ++bx) {
      const size_t src_off =
          tiled ? XboxTiledOffset2D(bx, by, pitch_blocks, bpb)
                : (size_t(by) * pitch_blocks + bx) * bpb;
      if (src_off + bpb > payload.size()) return false;
      uint8_t* dst_blk = linear.data() + (size_t(by) * bw + bx) * bpb;
      const uint8_t* src_blk = payload.data() + src_off;
      for (uint32_t q = 0; q < bpb; q += 4) {
        dst_blk[q + 0] = src_blk[q + perm[0]];
        dst_blk[q + 1] = src_blk[q + perm[1]];
        dst_blk[q + 2] = src_blk[q + perm[2]];
        dst_blk[q + 3] = src_blk[q + perm[3]];
      }
    }
  }

  std::vector<uint8_t> xet(32 + linear.size());
  const std::array<uint32_t, 8> hdr = {0x31544558u, 1u, w, h, 1u, fmt, 0x688u, 0u};
  std::memcpy(xet.data(), hdr.data(), 32);
  std::memcpy(xet.data() + 32, linear.data(), linear.size());
  const auto top = xe::gpu::metal::PackTopBytes(xet);
  if (top.empty()) return false;

  out.canonical_id = "bctop1-" + ContentId(top);
  out.width = w;
  out.height = h;
  out.format = fmt;
  out.wrap = Pow2(w) && Pow2(h);
  out.bc_mip0 = std::move(linear);
  return true;
}

void ScanCriterionBnd2(vfs::File* file, size_t file_size,
                       const std::atomic<bool>& cancel,
                       const TextureEmitFn& emit) {
  if (file_size < 48) return;
  std::vector<uint8_t> h;
  if (!ReadVfsRange(file, 0, 48, h)) return;
  if (std::memcmp(h.data(), "bnd2", 4) != 0) return;
  const uint32_t revision = ReadBe32(h.data() + 4);
  const uint32_t platform = ReadBe32(h.data() + 8);
  const uint32_t count = ReadBe32(h.data() + 16);
  const uint32_t table = ReadBe32(h.data() + 20);
  const uint32_t base[3] = {ReadBe32(h.data() + 24), ReadBe32(h.data() + 28),
                            ReadBe32(h.data() + 32)};
  const uint32_t flags = ReadBe32(h.data() + 36);
  if (revision != 2 || platform != 2 || (flags & ~15u) != 0 || count == 0 ||
      count > 100000 || table < 48 ||
      uint64_t(table) + uint64_t(count) * 64ull > file_size) {
    return;
  }
  const size_t table_end = size_t(table) + size_t(count) * 64;
  std::vector<uint8_t> raw_table;
  if (!ReadVfsRange(file, table, size_t(count) * 64, raw_table)) return;
  const bool compressed = (flags & 1u) != 0;

  for (uint32_t i = 0; i < count; ++i) {
    if (cancel.load()) return;
    const uint8_t* e = raw_table.data() + size_t(i) * 64;
    const uint32_t kind = ReadBe32(e + 56);
    if (kind != 0) continue;  // Only Raster resources.

    std::vector<uint8_t> blocks[2];
    bool ok = true;
    for (int j = 0; j < 2; ++j) {
      const uint32_t exp_size = ReadBe32(e + 16 + j * 4) & 0x0FFFFFFFu;
      const uint32_t stored = compressed ? ReadBe32(e + 28 + j * 4) : exp_size;
      const uint64_t off = uint64_t(base[j]) + uint64_t(ReadBe32(e + 40 + j * 4));
      if (exp_size == 0 || stored == 0 || exp_size > kMaxArchiveBytes ||
          stored > kMaxArchiveBytes || off < table_end ||
          off + stored > file_size) {
        ok = false;
        break;
      }
      std::vector<uint8_t> raw;
      if (!ReadVfsRange(file, size_t(off), stored, raw)) {
        ok = false;
        break;
      }
      if (compressed) {
        if (!InflateBuffer(raw.data(), raw.size(), exp_size,
                           /*raw_deflate=*/false, blocks[j])) {
          ok = false;
          break;
        }
      } else {
        blocks[j] = std::move(raw);
      }
    }
    if (!ok) continue;
    ExtractedTexture tex;
    if (DecodeCriterionRasterBase(blocks[0], blocks[1], tex)) {
      emit(std::move(tex));
    }
  }
}

bool ParseVtfxTexture(const uint8_t* data, size_t len, ExtractedTexture& out) {
  if (len < 60 || std::memcmp(data, "VTFX", 4) != 0) return false;
  const uint32_t platform = ReadBe32(data + 4);
  const uint32_t version = ReadBe32(data + 8);
  const uint32_t hdr_size = ReadBe32(data + 12);
  const uint32_t flags = ReadBe32(data + 16);
  const uint32_t w = ReadBe16(data + 20);
  const uint32_t h = ReadBe16(data + 22);
  const uint32_t depth = ReadBe16(data + 24);
  const uint32_t frames = ReadBe16(data + 26);
  const uint32_t resources = data[31];
  const uint32_t fmt_vtf = ReadBe32(data + 48);
  if (platform != 0x360u || version != 8u || hdr_size != 60u + resources * 8u ||
      hdr_size > len || depth != 1u || frames != 1u || (flags & 0x4000u) != 0) {
    return false;
  }
  uint32_t bc = 0;
  if (fmt_vtf == 13u || fmt_vtf == 20u) {
    bc = 18u;
  } else if (fmt_vtf == 14u) {
    bc = 19u;
  } else if (fmt_vtf == 15u) {
    bc = 20u;
  } else {
    return false;
  }
  if (w < 64 || w > 2048 || h < 64 || h > 2048) return false;

  std::vector<std::pair<uint32_t, uint32_t>> offsets;
  for (uint32_t i = 0; i < resources; ++i) {
    const uint8_t* p = data + 60 + size_t(i) * 8;
    const uint32_t kind = uint32_t(p[0]) | (uint32_t(p[1]) << 8) |
                          (uint32_t(p[2]) << 16);
    if (p[3] & 2u) continue;
    const uint32_t off = ReadBe32(p + 4);
    if (off < hdr_size || off > len) return false;
    offsets.push_back({off, kind});
  }
  std::sort(offsets.begin(), offsets.end());
  size_t img_start = 0, img_end = 0;
  int img_count = 0;
  for (size_t i = 0; i < offsets.size(); ++i) {
    if (offsets[i].second == 0x30u) {
      img_start = offsets[i].first;
      img_end = (i + 1 < offsets.size()) ? offsets[i + 1].first : len;
      ++img_count;
    }
  }
  if (img_count != 1 || img_end <= img_start) return false;
  const uint8_t* payload = data + img_start;
  const size_t payload_len = img_end - img_start;
  if (payload_len >= 4 && std::memcmp(payload, "LZMA", 4) == 0) return false;

  const uint32_t bpb = (bc == 18u) ? 8u : 16u;
  const uint32_t levels = (flags & 0x100u) ? 1u : FullMipLevels(w, h);
  size_t expected = 0;
  size_t mip0_bytes = 0;
  for (uint32_t l = 0; l < levels; ++l) {
    const uint32_t mw = std::max(1u, w >> l);
    const uint32_t mh = std::max(1u, h >> l);
    const size_t sz = size_t((mw + 3) / 4) * ((mh + 3) / 4) * bpb;
    if (l == 0) mip0_bytes = sz;
    expected += sz;
  }
  if (expected != payload_len || mip0_bytes > payload_len) return false;

  // Valve stores smallest mip first; Xbox 360 BC words are 16-bit big-endian.
  std::vector<uint8_t> base(payload + payload_len - mip0_bytes,
                            payload + payload_len);
  for (size_t i = 0; i + 1 < base.size(); i += 2) {
    std::swap(base[i], base[i + 1]);
  }
  std::vector<uint8_t> xet(32 + base.size());
  const std::array<uint32_t, 8> hdr = {0x31544558u, 1u, w, h, 1u, bc, 0x688u, 0u};
  std::memcpy(xet.data(), hdr.data(), 32);
  std::memcpy(xet.data() + 32, base.data(), base.size());
  const auto top = xe::gpu::metal::PackTopBytes(xet);
  if (top.empty()) return false;

  out.canonical_id = "bctop1-" + ContentId(top);
  out.width = w;
  out.height = h;
  out.format = bc;
  out.wrap = Pow2(w) && Pow2(h);
  out.bc_mip0 = std::move(base);
  return true;
}

void ScanBethesdaBsa(vfs::File* file, size_t file_size,
                     const std::atomic<bool>& cancel,
                     const TextureEmitFn& emit) {
  if (file_size < 36) return;
  std::vector<uint8_t> h;
  if (!ReadVfsRange(file, 0, 36, h)) return;
  if (std::memcmp(h.data(), "BSA\0", 4) != 0) return;
  const uint32_t version = ReadLe32(h.data() + 4);
  const uint32_t table = ReadLe32(h.data() + 8);
  const uint32_t flags = ReadLe32(h.data() + 12);
  const uint32_t folders = ReadLe32(h.data() + 16);
  const uint32_t files = ReadLe32(h.data() + 20);
  const uint32_t folder_bytes = ReadLe32(h.data() + 24);
  const uint32_t name_bytes = ReadLe32(h.data() + 28);
  if (version != 104 || table != 36 || (flags & 3u) != 3u || folders == 0 ||
      folders > 100000 || files == 0 || files > 1000000) {
    return;
  }
  const uint64_t folder_rec_end = 36ull + uint64_t(folders) * 16ull;
  const uint64_t names_start =
      folder_rec_end + uint64_t(folders) + uint64_t(folder_bytes) +
      uint64_t(files) * 16ull;
  if (names_start + name_bytes > file_size ||
      (names_start - 36ull) > kMaxArchiveBytes ||
      name_bytes > kMaxArchiveBytes) {
    return;
  }
  std::vector<uint8_t> meta, names_buf;
  if (!ReadVfsRange(file, 36, size_t(names_start - 36), meta)) return;
  if (!ReadVfsRange(file, size_t(names_start), name_bytes, names_buf)) return;

  std::vector<std::string> filenames;
  filenames.reserve(files);
  size_t npos = 0;
  while (npos < names_buf.size() && filenames.size() < files) {
    const size_t end =
        std::find(names_buf.begin() + npos, names_buf.end(), 0) -
        names_buf.begin();
    filenames.emplace_back(reinterpret_cast<const char*>(names_buf.data() + npos),
                           end - npos);
    npos = end + 1;
  }
  if (filenames.size() != files) return;

  const bool default_compressed = (flags & 4u) != 0;
  size_t pos = size_t(folders) * 16;
  size_t file_idx = 0;
  for (uint32_t i = 0; i < folders && file_idx < files; ++i) {
    if (cancel.load()) return;
    const uint32_t count = ReadLe32(meta.data() + size_t(i) * 16 + 8);
    if (pos >= meta.size()) break;
    const uint8_t dlen = meta[pos++];
    if (pos + dlen + uint64_t(count) * 16ull > meta.size()) break;
    std::string dirname(reinterpret_cast<const char*>(meta.data() + pos),
                        dlen > 0 ? dlen - 1 : 0);
    pos += dlen;
    for (uint32_t j = 0; j < count && file_idx < files; ++j, ++file_idx) {
      if (cancel.load()) return;
      const uint8_t* rec = meta.data() + pos + size_t(j) * 16;
      const uint32_t raw_sz = ReadLe32(rec + 8);
      const uint32_t off = ReadLe32(rec + 12);
      const uint32_t stored = raw_sz & 0x3FFFFFFFu;
      const bool compressed = default_compressed ^ ((raw_sz & (1u << 30)) != 0);
      const std::string full = dirname + "/" + filenames[file_idx];
      if (!EndsWithAscii(LowerAscii(full), ".dds") ||
          IsExcludedNonColorPath(full) || stored < 16 ||
          stored > kMaxArchiveBytes ||
          uint64_t(off) + uint64_t(stored) > file_size) {
        continue;
      }
      std::vector<uint8_t> raw;
      if (!ReadVfsRange(file, off, stored, raw)) continue;
      std::vector<uint8_t> dds_data;
      if (compressed) {
        if (raw.size() < 4) continue;
        const uint32_t exp_sz = ReadLe32(raw.data());
        if (!InflateBuffer(raw.data() + 4, raw.size() - 4, exp_sz,
                           /*raw_deflate=*/false, dds_data)) {
          continue;
        }
      } else {
        dds_data = std::move(raw);
      }
      ExtractedTexture tex;
      if (ParseDdsTexture(dds_data.data(), dds_data.size(), tex)) {
        emit(std::move(tex));
      }
    }
    pos += size_t(count) * 16;
  }
}

void CollectVfsFiles(vfs::Entry* entry, const std::string& prefix,
                     std::vector<std::pair<std::string, vfs::Entry*>>& out,
                     int depth = 0) {
  if (!entry || depth > 32 || out.size() >= kMaxGameFiles) return;
  for (const auto& child : entry->children()) {
    if (!child || out.size() >= kMaxGameFiles) break;
    const std::string child_path =
        prefix.empty() ? child->name() : (prefix + "/" + child->name());
    if (child->attributes() & vfs::kFileAttributeDirectory) {
      CollectVfsFiles(child.get(), child_path, out, depth + 1);
    } else {
      out.emplace_back(child_path, child.get());
    }
  }
}

void RunGameScanJob(const std::filesystem::path& game_path, bool do_upscale,
                    const std::filesystem::path& root,
                    const std::string& configured_filter,
                    const std::filesystem::path& coreml_model) {
  auto& c = Controller();
  using xe::gpu::metal::TextureUpscaler;
  using xe::gpu::metal::UpscalerFilter;

  UpscalerFilter filter = TextureUpscaler::ParseFilter(configured_filter);
  if (filter == UpscalerFilter::kNone) {
    filter = UpscalerFilter::kMetalFX2x;
  }
  const std::string filter_name = TextureUpscaler::CanonicalFilterName(filter);

  SetJobStatus("running", "scanning",
               fmt::format("Opening {}…", game_path.filename().string()), 0, 0,
               0.0, true);

  std::error_code ec;
  std::unique_ptr<vfs::Device> device;
  uint32_t title_id = 0;
  std::string title_name;

  if (std::filesystem::is_directory(game_path, ec)) {
    title_name = CleanGameFilename(game_path.filename().string());
    device = std::make_unique<vfs::HostPathDevice>("\\Device\\Scan", game_path,
                                                   /*read_only=*/true);
  } else if (std::filesystem::is_regular_file(game_path, ec)) {
    const std::string ext = LowerAscii(game_path.extension().string());
    if (ext == ".xex") {
      const auto parent = game_path.parent_path();
      title_name = CleanGameFilename(parent.filename().string());
      device = std::make_unique<vfs::HostPathDevice>("\\Device\\Scan", parent,
                                                     /*read_only=*/true);
    } else if (ext == ".zar") {
      title_name = CleanGameFilename(game_path.stem().string());
      device =
          std::make_unique<vfs::DiscZarchiveDevice>("\\Device\\Scan", game_path);
    } else if (ext == ".iso") {
      title_name = CleanGameFilename(game_path.stem().string());
      device =
          std::make_unique<vfs::DiscImageDevice>("\\Device\\Scan", game_path);
    } else {
      // Check CON / LIVE / PIRS magic before attempting STFS/GOD mount;
      // otherwise fall back to DiscImageDevice (e.g. .xiso).
      bool is_xcontent = false;
      {
        std::ifstream f(game_path, std::ios::binary);
        uint8_t sig[4] = {};
        if (f.read(reinterpret_cast<char*>(sig), 4)) {
          const uint32_t m = ReadBe32(sig);
          is_xcontent =
              m == uint32_t(vfs::XContentPackageType::kCon) ||
              m == uint32_t(vfs::XContentPackageType::kLive) ||
              m == uint32_t(vfs::XContentPackageType::kPirs);
        }
      }
      if (is_xcontent) {
        if (auto hdr =
                vfs::XContentContainerDevice::ReadContainerHeader(game_path)) {
          title_id = hdr->content_metadata.execution_info.title_id;
          title_name = xe::to_utf8(
              hdr->content_metadata.display_name(XLanguage::kEnglish));
          if (title_name.empty()) {
            title_name = xe::to_utf8(xe::load_and_swap<std::u16string>(
                hdr->content_metadata.title_name_raw.uint));
          }
        }
        device = vfs::XContentContainerDevice::CreateContentDevice(
            "\\Device\\Scan", game_path);
      } else {
        title_name = CleanGameFilename(game_path.stem().string());
        device =
            std::make_unique<vfs::DiscImageDevice>("\\Device\\Scan", game_path);
      }
    }
  } else {
    SetJobStatus("failed", "idle", "Selected game file or folder was not found.",
                 0, 0, 0.0, false);
    return;
  }

  if (!device || !device->Initialize()) {
    SetJobStatus("failed", "idle",
                 "Could not open game archive. Choose an Xbox 360 .iso, .zar, "
                 "STFS/GOD package, .xex, or extracted game folder.",
                 0, 0, 0.0, false);
    return;
  }

  // Resolve Title ID from default.xex if not already obtained from STFS header.
  if (!title_id) {
    if (auto* xex = device->ResolvePath("default.xex")) {
      vfs::File* xex_file = nullptr;
      if (xex->Open(xe::filesystem::FileAccess::kGenericRead, &xex_file) == 0 &&
          xex_file) {
        std::vector<uint8_t> xex_bytes;
        const size_t to_read = std::min<size_t>(xex->size(), 65536);
        if (ReadVfsRange(xex_file, 0, to_read, xex_bytes)) {
          title_id = ParseXexTitleId(xex_bytes);
        }
        xex_file->Destroy();
      }
    }
  }
  if (!title_id) {
    SetJobStatus("failed", "idle",
                 "Could not read Xbox 360 Title ID (default.xex not found).", 0,
                 0, 0.0, false);
    return;
  }

  if (title_name.empty()) {
    title_name = CleanGameFilename(game_path.stem().string());
  }
  const std::string display_label =
      title_name.empty() ? fmt::format("{:08X}", title_id) : title_name;

  bool ambiguous = false;
  const std::filesystem::path title_dir =
      xe::gpu::metal::ResolveOrUpgradePackTitleFolder(root, title_id,
                                                      title_name, &ambiguous);
  if (ambiguous || title_dir.empty()) {
    SetJobStatus(
        "failed", "idle",
        fmt::format("Multiple texture folders match [{:08X}]; keep only one.",
                    title_id),
        0, 0, 0.0, false);
    return;
  }

  // Initialize upscaler upfront before scanning so failures surface immediately.
  std::unique_ptr<TextureUpscaler> upscaler;
  if (do_upscale) {
    upscaler = std::make_unique<TextureUpscaler>();
    if (!upscaler->Initialize(nullptr, coreml_model)) {
      SetJobStatus("failed", "idle",
                   "Failed to initialize native Metal texture upscaler.", 0, 0,
                   0.0, false);
      return;
    }
    if (filter == UpscalerFilter::kCoreML2x && !upscaler->HasCoreMLModel()) {
      SetJobStatus(
          "failed", "idle",
          "AI Neural 2× (CoreML) is selected, but no AI model is installed yet. "
          "Click Install on a model above.",
          0, 0, 0.0, false);
      return;
    }
  }

  vfs::Entry* root_entry = device->ResolvePath("");
  if (!root_entry) {
    SetJobStatus("failed", "idle", "Could not enumerate files in game archive.",
                 0, 0, 0.0, false);
    return;
  }

  SetJobStatus("running", "scanning",
               fmt::format("Indexing files in {}…", display_label), 0, 0, 0.0,
               true);

  std::vector<std::pair<std::string, vfs::Entry*>> all_files;
  CollectVfsFiles(root_entry, "", all_files);

  // Filter to candidate files and classify by 4-byte magic.
  enum class ContainerKind { kNone, kEaf, kEmb, kEmz, kDds, kBnd2, kVtfx, kBsa };
  struct ScanTarget {
    std::string path;
    vfs::Entry* entry;
    ContainerKind kind;
  };
  std::vector<ScanTarget> targets;
  for (const auto& [fpath, entry] : all_files) {
    if (c.cancel_requested.load()) {
      SetJobStatus("cancelled", "idle", "Game texture scan cancelled.", 0, 0,
                   0.0, false);
      return;
    }
    if (!entry || entry->size() < 64) continue;
    const std::string lower = LowerAscii(fpath);
    if (ShouldSkipFileByExtension(lower)) continue;
    if (IsExcludedNonColorPath(lower)) continue;

    vfs::File* f = nullptr;
    if (entry->Open(xe::filesystem::FileAccess::kGenericRead, &f) != 0 || !f) {
      continue;
    }
    std::array<uint8_t, 4> magic{};
    size_t got = 0;
    const bool read_ok =
        (f->ReadSync(magic, 0, &got) == 0 && got == 4);
    f->Destroy();
    if (!read_ok) continue;

    ContainerKind kind = ContainerKind::kNone;
    if (std::memcmp(magic.data(), "#EAF", 4) == 0) {
      kind = ContainerKind::kEaf;
    } else if (std::memcmp(magic.data(), "#EMB", 4) == 0) {
      kind = ContainerKind::kEmb;
    } else if (std::memcmp(magic.data(), "#EMZ", 4) == 0) {
      kind = ContainerKind::kEmz;
    } else if (std::memcmp(magic.data(), "DDS ", 4) == 0) {
      kind = ContainerKind::kDds;
    } else if (std::memcmp(magic.data(), "bnd2", 4) == 0) {
      kind = ContainerKind::kBnd2;
    } else if (std::memcmp(magic.data(), "VTFX", 4) == 0) {
      kind = ContainerKind::kVtfx;
    } else if (std::memcmp(magic.data(), "BSA\0", 4) == 0) {
      kind = ContainerKind::kBsa;
    }
    if (kind != ContainerKind::kNone) {
      targets.push_back({fpath, entry, kind});
    }
  }

  if (targets.empty()) {
    SetJobStatus(
        "completed", "idle",
        fmt::format(
            "Scanned {} [{}] ({} files): this game packs its textures in a way "
            "macXenos can't read ahead of time. With '2× texture upscaling' "
            "on, they are made larger as you play.",
            display_label, xe::gpu::metal::FormatPackTitleHex(title_id),
            all_files.size()),
        0, 0, 0.0, false);
    return;
  }

  const std::string set_name = SetNameFor(filter_name, coreml_model);
  if (do_upscale) {
    xe::gpu::metal::AdoptSharedModelSet(title_dir, set_name);
  }
  const std::filesystem::path out_dir =
      do_upscale ? (title_dir / "generated" / set_name) : (title_dir / "dumps");
  std::filesystem::create_directories(out_dir, ec);
  // Its time to make was asked for: never cleared by the storage limit.
  xe::gpu::metal::TextureStoreBudget store(root, title_dir.filename().string(),
                                           out_dir.filename().string(), 0);
  bool disk_full = false;

  const uint32_t total_archives = uint32_t(targets.size());
  uint32_t processed_archives = 0;
  uint32_t found_unique = 0;
  uint32_t written_new = 0;
  uint32_t already_cached = 0;
  uint32_t failed_count = 0;
  std::unordered_set<std::string> seen_ids;
  const auto started = std::chrono::steady_clock::now();
  auto last_status_update = started - std::chrono::seconds(1);

  const std::string active_upscaler_label = [&]() -> std::string {
    if (filter == UpscalerFilter::kMetalFX2x) return "Apple MetalFX 2×";
    if (filter == UpscalerFilter::kSharp2x) return "Sharp Lanczos + RCAS 2×";
    if (filter == UpscalerFilter::kCoreML2x) {
      for (const auto& m : ModelCatalog()) {
        if (!coreml_model.empty() &&
            coreml_model.filename().string() == m.dir_name) {
          return m.name;
        }
      }
      if (!coreml_model.empty()) return coreml_model.stem().string();
      return "AI Neural 2× (CoreML)";
    }
    return filter_name;
  }();

  auto publish_progress = [&](bool force) {
    const auto now = std::chrono::steady_clock::now();
    if (!force && (now - last_status_update) < std::chrono::milliseconds(200)) {
      return;
    }
    last_status_update = now;
    const uint32_t current_pkg =
        std::min(processed_archives + 1u, total_archives);
    const std::string msg =
        do_upscale
            ? fmt::format("{} — upscaling with {} ({} new, {} cached; game "
                          "package {} of {})…",
                          display_label, active_upscaler_label, written_new,
                          already_cached, current_pkg, total_archives)
            : fmt::format("{} — extracting textures ({} new, {} existing; game "
                          "package {} of {})…",
                          display_label, written_new, already_cached,
                          current_pkg, total_archives);
    SetJobStatus("running", do_upscale ? "upscaling" : "scanning", msg,
                 processed_archives, total_archives, 0.0, true);
  };

  publish_progress(true);

  TextureEmitFn handle_texture = [&](ExtractedTexture&& tex) {
    if (c.cancel_requested.load() || disk_full) {
      return;
    }
    if (!seen_ids.insert(tex.canonical_id).second) return;
    ++found_unique;

    const auto out_path = out_dir / (tex.canonical_id + ".png");
    std::error_code f_ec;
    if (std::filesystem::exists(out_path, f_ec)) {
      ++already_cached;
      publish_progress(false);
      return;
    }

    if (!store.MaySave()) {
      disk_full = true;
      return;
    }

    std::vector<uint8_t> mip0_rgba(size_t(tex.width) * tex.height * 4);
    xe::gpu::metal::PackDecodeBCFormat(tex.bc_mip0.data(), tex.width,
                                       tex.height, tex.format,
                                       mip0_rgba.data());
    bool ok = false;
    if (do_upscale) {
      std::vector<uint8_t> dst_rgba;
      if (upscaler->Upscale2x(mip0_rgba.data(), tex.width, tex.height, tex.wrap,
                              filter, dst_rgba)) {
        ok = TextureUpscaler::WritePngAtomic(out_path, dst_rgba.data(),
                                             tex.width * 2, tex.height * 2);
      }
    } else {
      ok = TextureUpscaler::WritePngAtomic(out_path, mip0_rgba.data(),
                                           tex.width, tex.height);
    }
    if (ok) {
      ++written_new;
    } else {
      ++failed_count;
    }
    publish_progress(false);
  };

  // Kept from the start: what a cancelled scan made was asked for too.
  if (do_upscale) {
    xe::gpu::metal::MarkTextureSetUsed(out_dir);
    xe::gpu::metal::SetTextureSetKeep(root, title_dir.filename().string(),
                                      set_name, true);
  }
  for (const auto& t : targets) {
    if (disk_full) {
      c.inventory_dirty.store(true);
      SetJobStatus("failed", "idle",
                   fmt::format("Stopped {} after {} textures: the disk is "
                               "almost full. Finished textures are kept.",
                               display_label, written_new),
                   processed_archives, total_archives, 0.0, false);
      return;
    }
    if (c.cancel_requested.load()) {
      c.inventory_dirty.store(true);
      SetJobStatus(
          "cancelled", "idle",
          fmt::format("Cancelled {} after {} textures ({} of {} game packages). "
                      "Completed textures are kept.",
                      display_label, written_new, processed_archives,
                      total_archives),
          processed_archives, total_archives, 0.0, false);
      return;
    }

    vfs::File* f = nullptr;
    if (t.entry->Open(xe::filesystem::FileAccess::kGenericRead, &f) == 0 && f) {
      const size_t fsize = t.entry->size();
      switch (t.kind) {
        case ContainerKind::kEaf:
          ScanCapcomEaf(f, fsize, t.path, c.cancel_requested, handle_texture);
          break;
        case ContainerKind::kEmb:
        case ContainerKind::kEmz:
        case ContainerKind::kDds:
          if (fsize <= kMaxArchiveBytes) {
            std::vector<uint8_t> blob;
            if (ReadVfsRange(f, 0, fsize, blob)) {
              WalkCapcomBlob(blob.data(), blob.size(), t.path, 0,
                             c.cancel_requested, handle_texture);
            }
          }
          break;
        case ContainerKind::kBnd2:
          ScanCriterionBnd2(f, fsize, c.cancel_requested, handle_texture);
          break;
        case ContainerKind::kVtfx:
          if (fsize <= kMaxArchiveBytes) {
            std::vector<uint8_t> blob;
            if (ReadVfsRange(f, 0, fsize, blob)) {
              ExtractedTexture tex;
              if (ParseVtfxTexture(blob.data(), blob.size(), tex)) {
                handle_texture(std::move(tex));
              }
            }
          }
          break;
        case ContainerKind::kBsa:
          ScanBethesdaBsa(f, fsize, c.cancel_requested, handle_texture);
          break;
        case ContainerKind::kNone:
          break;
      }
      f->Destroy();
    }
    ++processed_archives;
    publish_progress(false);
  }

  c.inventory_dirty.store(true);
  if (found_unique == 0) {
    SetJobStatus(
        "completed", "idle",
        fmt::format(
            "Scanned {} [{}] ({} archives): found no textures macXenos can "
            "make larger ahead of time. With '2× texture upscaling' on, that "
            "happens as you play.",
            display_label, xe::gpu::metal::FormatPackTitleHex(title_id),
            total_archives),
        total_archives, total_archives, 0.0, false);
    return;
  }

  const std::string summary =
      do_upscale
          ? fmt::format(
                "Ready for {}: {} textures upscaled with {} ({} already "
                "cached{}) in '{}'.",
                display_label, written_new, filter_name, already_cached,
                failed_count > 0 ? fmt::format(", {} skipped", failed_count)
                                 : "",
                title_dir.filename().string())
          : fmt::format(
                "Dumped {} textures for {} ({} already present) in '{}'.",
                written_new, display_label, already_cached,
                title_dir.filename().string());
  XELOGI("TextureJob: {}", summary);
  SetJobStatus("completed", "idle", summary, total_archives, total_archives,
               0.0, false);
}
#endif

}  // namespace

std::filesystem::path EffectiveTexturePackRoot() {
#if defined(XE_GPU_METAL)
  return xe::gpu::metal::TextureUpscaler::EffectiveTexturePackRoot(
      cvars::texture_pack_path);
#else
  return cvars::texture_pack_path;
#endif
}

template <typename T>
bool SetCvarByName(const char* name, const T& value) {
  if (!cvar::ConfigVars) return false;
  auto it = cvar::ConfigVars->find(name);
  if (it == cvar::ConfigVars->end()) return false;
  auto* typed = dynamic_cast<cvar::ConfigVar<T>*>(it->second);
  if (!typed) return false;
  typed->OverrideConfigValue(value);
  return true;
}

bool ApplyPendingTextureSettings() {
  auto& c = Controller();
  PendingSettings pending;
  {
    std::lock_guard lock(c.mutex);
    if (!c.pending.dirty) return false;
    pending = std::move(c.pending);
    c.pending = PendingSettings{};
  }
  bool changed = false;
  if (pending.upscaler_model.has_value() &&
      cvars::texture_upscaler_model != *pending.upscaler_model) {
    changed |= SetCvarByName<std::filesystem::path>("texture_upscaler_model",
                                                    *pending.upscaler_model);
  }
  if (pending.generated_filter.has_value() &&
      cvars::texture_generated_filter != *pending.generated_filter) {
    changed |= SetCvarByName<std::string>("texture_generated_filter",
                                          *pending.generated_filter);
  }
  if (pending.auto_upscale.has_value() &&
      cvars::texture_auto_upscale != *pending.auto_upscale) {
    changed |=
        SetCvarByName<bool>("texture_auto_upscale", *pending.auto_upscale);
  }
  if (pending.pack_name.has_value() &&
      cvars::texture_pack_name != *pending.pack_name) {
    changed |= SetCvarByName<std::string>("texture_pack_name",
                                          *pending.pack_name);
  }
  if (changed) {
    c.inventory_dirty.store(true);
  }
  return changed;
}

bool IsTextureJobRunning() {
  auto& c = Controller();
  std::lock_guard lock(c.mutex);
  return c.running;
}

std::string TextureJobState() {
  auto& c = Controller();
  std::string state, phase, message;
  uint32_t completed = 0, total = 0;
  double eta = 0.0;
  bool running = false;
  CachedInventory inventory;
  {
    std::lock_guard lock(c.mutex);
    RefreshInventoryLocked(c);
    state = c.state;
    phase = c.phase;
    message = c.message;
    completed = c.completed;
    total = c.total;
    eta = c.eta_seconds;
    running = c.running;
    inventory = c.inventory;
  }
  const auto& model_installed = inventory.model_installed;

  const auto effective_root = EffectiveTexturePackRoot();
  const auto models_dir = ModelsRoot();
  const auto active_model_path = cvars::texture_upscaler_model;

  NSMutableArray* models_arr = [NSMutableArray array];
  bool any_model_installed = false;
  for (size_t i = 0; i < ModelCatalog().size(); ++i) {
    const auto& m = ModelCatalog()[i];
    const bool installed = i < model_installed.size() && model_installed[i];
    if (installed) any_model_installed = true;
    const auto full_path = models_dir / m.dir_name;
    const bool active =
        installed &&
        (active_model_path == full_path ||
         (active_model_path.empty() && m.recommended));
    [models_arr addObject:@{
      @"id" : @(m.id),
      @"name" : @(m.name),
      @"description" : @(m.description),
      @"license" : @(m.license),
      @"sizeBytes" : @(m.total_bytes),
      @"recommended" : @(m.recommended),
      @"prescanHq" : @(m.prescan_hq),
      @"installed" : @(installed),
      @"active" : @(active),
      @"path" : [NSString stringWithUTF8String:full_path.c_str()],
    }];
  }

  NSMutableArray* packs_arr = [NSMutableArray array];
  for (const auto& p : inventory.installed_packs) {
    [packs_arr addObject:[NSString stringWithUTF8String:p.c_str()]];
  }

  NSMutableArray* cache_arr = [NSMutableArray array];
  const char* saving = "on";
#if defined(XE_GPU_METAL)
  auto text = [](const std::string& s) {
    return [NSString stringWithUTF8String:s.c_str()] ?: @"";
  };
  for (const auto& set : inventory.sets) {
    // An AI model's set reads as the model.
    std::string label;
    for (const auto& m : ModelCatalog()) {
      if (set.name == xe::gpu::metal::GeneratedSetName(
                          "coreml-2x", models_dir / m.dir_name)) {
        label = m.name;
      }
    }
    [cache_arr addObject:@{
      @"titleFolder" : text(set.title_folder),
      @"titleName" : text(set.title_name),
      @"titleId" : text(set.title_id),
      @"filter" : text(set.name),
      @"label" : text(label),
      @"generated" : @(set.generated),
      @"keep" : @(set.keep),
      @"lastUsed" : @(set.last_used),
      @"bytes" : @(set.bytes),
      @"fileCount" : @(set.files),
    }];
  }
  switch (xe::gpu::metal::CurrentTextureSaving()) {
    case xe::gpu::metal::TextureSaving::kOn:
      break;
    case xe::gpu::metal::TextureSaving::kStoppedAtLimit:
      saving = "limit";
      break;
    case xe::gpu::metal::TextureSaving::kStoppedLowDisk:
      saving = "disk";
      break;
  }
#endif

  NSDictionary* dict = @{
    @"state" : [NSString stringWithUTF8String:state.c_str()],
    @"phase" : [NSString stringWithUTF8String:phase.c_str()],
    @"message" : [NSString stringWithUTF8String:message.c_str()],
    @"completed" : @(completed),
    @"total" : @(total),
    @"eta_seconds" : @(eta),
    @"running" : @(running),
    @"available" : @(Ready()),
    @"effectivePath" : [NSString stringWithUTF8String:effective_root.c_str()],
    @"cacheBytes" : @(inventory.cache_bytes),
    @"freeBytes" : @(inventory.free_bytes),
    @"currentSet" :
        [NSString stringWithUTF8String:inventory.current_set.c_str()],
    @"saving" : @(saving),
    @"hasInstalledModel" : @(any_model_installed || !active_model_path.empty()),
    @"models" : models_arr,
    @"installedPacks" : packs_arr,
    @"cacheEntries" : cache_arr,
  };
  NSData* data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
  if (!data) return "{}";
  return std::string(static_cast<const char*>(data.bytes), data.length);
}

void StartTextureJob(const std::string& mode, const std::filesystem::path&) {
  auto& c = Controller();
  if (mode != "scan" && mode != "prepare" && mode != "dump_only" &&
      mode != "dump_scale") {
    return;
  }
  {
    std::lock_guard lock(c.mutex);
    if (c.running) return;
  }
  if (c.worker.joinable()) {
    c.worker.join();
  }
  if (!Ready()) {
    SetJobStatus("failed", "idle", "Native Metal texture upscaler unavailable.",
                 0, 0, 0.0, false);
    return;
  }
#if defined(XE_GPU_METAL)
  c.cancel_requested.store(false);
  SetJobStatus("running", "scanning", "Starting native texture upscaler…", 0, 0,
               0.0, true);
  const auto root = EffectiveTexturePackRoot();
  const auto filter = cvars::texture_generated_filter;
  const auto model = cvars::texture_upscaler_model;
  c.worker = std::thread(
      [mode, root, filter, model]() { RunNativeJob(mode, root, filter, model); });
#endif
}

void InstallUpscalerModel(const std::string& model_id) {
  const auto* spec = FindModelSpec(model_id);
  if (!spec) {
    SetJobStatus("failed", "idle", "Unknown AI upscaler model.", 0, 0, 0.0,
                 false);
    return;
  }
  auto& c = Controller();
  {
    std::lock_guard lock(c.mutex);
    if (c.running) return;
  }
  if (c.worker.joinable()) {
    c.worker.join();
  }
  c.cancel_requested.store(false);
  SetJobStatus("running", "downloading",
               fmt::format("Preparing {} download…", spec->name), 0, 0, 0.0,
               true);
  c.worker = std::thread([spec]() { RunModelInstall(*spec); });
}

void SelectUpscalerModel(const std::string& model_id) {
  const auto* spec = FindModelSpec(model_id);
  if (!spec) return;
  const auto full_path = ModelsRoot() / spec->dir_name;
  std::error_code ec;
  if (!std::filesystem::is_directory(full_path, ec)) {
    InstallUpscalerModel(model_id);
    return;
  }
  auto& c = Controller();
  {
    std::lock_guard lock(c.mutex);
    c.pending.dirty = true;
    c.pending.upscaler_model = full_path;
    c.pending.generated_filter = "coreml-2x";
    c.pending.auto_upscale = true;
    c.inventory_dirty.store(true);
    c.state = "completed";
    c.phase = "idle";
    c.message = fmt::format("Selected {} for AI 2× upscaling.", spec->name);
  }
}

void RemoveUpscalerModel(const std::string& model_id) {
  const auto* spec = FindModelSpec(model_id);
  if (!spec) return;
  auto& c = Controller();
  {
    std::lock_guard lock(c.mutex);
    if (c.running) return;
  }
  const auto full_path = ModelsRoot() / spec->dir_name;
  std::error_code ec;
  std::filesystem::remove_all(full_path, ec);
  {
    std::lock_guard lock(c.mutex);
    if (cvars::texture_upscaler_model == full_path) {
      c.pending.dirty = true;
      c.pending.upscaler_model = std::filesystem::path{};
    }
    c.inventory_dirty.store(true);
    c.state = "completed";
    c.phase = "idle";
    c.message = fmt::format("Removed {}.", spec->name);
  }
}

void PickAndImportTexturePack() {
  @autoreleasepool {
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    panel.title = @"Import Texture Pack (.zip or folder)";
    panel.prompt = @"Import";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    if (@available(macOS 11.0, *)) {
      panel.allowedContentTypes = @[ UTTypeZIP ];
    }
    if ([panel runModal] == NSModalResponseOK && panel.URL) {
      ImportTexturePack(
          std::filesystem::path(panel.URL.fileSystemRepresentation));
    }
  }
}

void ImportTexturePack(const std::filesystem::path& source_path) {
  auto& c = Controller();
  {
    std::lock_guard lock(c.mutex);
    if (c.running) return;
  }
  if (c.worker.joinable()) {
    c.worker.join();
  }
  c.cancel_requested.store(false);
  SetJobStatus("running", "importing", "Importing texture pack…", 0, 0, 0.0,
               true);
  c.worker = std::thread([source_path]() { RunImportPack(source_path); });
}

void PickAndScanGameForTextures(bool upscale) {
  @autoreleasepool {
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    panel.title = upscale ? @"Choose Game to Scan & Upscale (2×)"
                          : @"Choose Game to Scan & Dump Textures";
    panel.prompt = upscale ? @"Scan & Upscale" : @"Scan & Dump";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    if ([panel runModal] == NSModalResponseOK && panel.URL) {
      ScanGameForTextures(
          std::filesystem::path(panel.URL.fileSystemRepresentation), upscale);
    }
  }
}

void ScanGameForTextures(const std::filesystem::path& game_path, bool upscale) {
  auto& c = Controller();
  {
    std::lock_guard lock(c.mutex);
    if (c.running) return;
  }
  if (c.worker.joinable()) {
    c.worker.join();
  }
  if (!Ready()) {
    SetJobStatus("failed", "idle", "Native Metal texture upscaler unavailable.",
                 0, 0, 0.0, false);
    return;
  }
#if defined(XE_GPU_METAL)
  c.cancel_requested.store(false);
  SetJobStatus("running", "scanning", "Starting game texture scan…", 0, 0, 0.0,
               true);
  const auto root = EffectiveTexturePackRoot();
  const auto filter = cvars::texture_generated_filter;
  const auto model = cvars::texture_upscaler_model;
  c.worker = std::thread([game_path, upscale, root, filter, model]() {
    RunGameScanJob(game_path, upscale, root, filter, model);
  });
#else
  (void)game_path;
  (void)upscale;
#endif
}

void KeepTextureSet(const std::string& title_folder, const std::string& name,
                    bool keep) {
#if defined(XE_GPU_METAL)
  if (xe::gpu::metal::SetTextureSetKeep(EffectiveTexturePackRoot(),
                                        title_folder, name, keep)) {
    auto& c = Controller();
    std::lock_guard lock(c.mutex);
    // Shown at once; the next count confirms it.
    for (auto& set : c.inventory.sets) {
      if (set.title_folder == title_folder && set.name == name) {
        set.keep = keep;
      }
    }
    c.inventory_dirty.store(true);
  }
#endif
}

void DeleteTextureCacheEntries(
    const std::vector<std::pair<std::string, std::string>>& entries) {
#if defined(XE_GPU_METAL)
  auto& c = Controller();
  const auto root = EffectiveTexturePackRoot();
  {
    std::lock_guard lock(c.mutex);
    if (c.running || root.empty() || entries.empty()) {
      return;
    }
  }
  // Tens of thousands of files take a while to delete.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    uint64_t freed = 0;
    uint32_t left = 0;
    for (const auto& [title_folder, name] : entries) {
      bool ok = false;
      freed += xe::gpu::metal::RemoveTextureSet(root, title_folder, name, &ok);
      if (!ok) {
        ++left;
      }
    }
    XELOGI("TextureJob: deleted {} texture sets, {}; {} not deleted",
           entries.size() - left, FormatBytes(freed), left);
    auto& controller = Controller();
    std::lock_guard lock(controller.mutex);
    controller.inventory_dirty.store(true);
    if (left && !controller.running) {
      controller.state = "failed";
      controller.phase = "idle";
      controller.message =
          fmt::format("{} texture sets could not be deleted.", left);
    }
  });
#endif
}

void CancelTextureJob() {
  auto& c = Controller();
  std::lock_guard lock(c.mutex);
  if (c.running) {
    c.cancel_requested.store(true);
    c.message = "Cancelling…";
  }
}

}  // namespace xe::app
