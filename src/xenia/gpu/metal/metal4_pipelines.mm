/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/metal/metal4_pipelines.h"

#import <Metal/Metal.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <shared_mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

#include "third_party/fmt/include/fmt/format.h"
#include "third_party/xxhash/xxhash.h"

#include "xenia/base/cvar.h"
#include "xenia/base/logging.h"
#include "xenia/gpu/metal/metal_pipeline_storage.h"
#include "xenia/gpu/metal/metal_shader_build_census.h"
#include "xenia/gpu/xenos.h"
#include "xenia/ui/metal/metal4_queue.h"

DECLARE_bool(metal4);

namespace xe {
namespace gpu {
namespace metal {

namespace {

// An archive holds one file for each save that had new pipelines, NNNNNNNN.mtl4
// with their keys in NNNNNNNN.keys. A session that finds more than this many
// captures all it uses again, and replaces them.
constexpr size_t kMaxSegments = 16;
constexpr uint32_t kKeysMagic = 0x344B484D;  // 'MHK4'
constexpr size_t kMinPeriodicKeys = 16;
constexpr std::chrono::seconds kSaveInterval(300);

struct KeysHeader {
  uint32_t magic = kKeysMagic;
  uint32_t count = 0;
  uint64_t archive_hash = 0;
};

// Of the file's contents; 0 if it cannot be read.
uint64_t HashFile(const std::filesystem::path& path) {
  NSData* data = [NSData dataWithContentsOfFile:@(path.c_str())
                                        options:NSDataReadingMappedIfSafe
                                          error:nil];
  return data.length ? XXH3_64bits(data.bytes, data.length) : 0;
}

// The keys of an archive that is whole. Metal crashes on a damaged one.
std::vector<uint64_t> ReadKeys(const std::filesystem::path& keys_path,
                               const std::filesystem::path& archive_path) {
  std::vector<uint64_t> keys;
  if (FILE* f = std::fopen(keys_path.c_str(), "rb")) {
    KeysHeader header;
    if (std::fread(&header, sizeof(header), 1, f) == 1 &&
        header.magic == kKeysMagic && header.count <= (1u << 20)) {
      keys.resize(header.count);
      if (std::fread(keys.data(), sizeof(uint64_t), keys.size(), f) !=
              keys.size() ||
          !header.archive_hash ||
          HashFile(archive_path) != header.archive_hash) {
        keys.clear();
      }
    }
    std::fclose(f);
  }
  return keys;
}

NSURL* Url(const std::filesystem::path& path) {
  return [NSURL fileURLWithPath:@(path.c_str())];
}

const char* Message(NSError* error) {
  return error ? error.localizedDescription.UTF8String : "unknown";
}

class API_AVAILABLE(macos(26.0)) Metal4PipelinesImpl final
    : public Metal4Pipelines {
 public:
  Metal4PipelinesImpl(id<MTLDevice> device, id<MTL4Compiler> compiler)
      : device_(device), compiler_(compiler) {}

  ~Metal4PipelinesImpl() override { CloseArchive(); }

  void* NewState(void* descriptor, void* vertex_library, void* pixel_library,
                 uint64_t key) override {
    MTLRenderPipelineDescriptor* from =
        (__bridge MTLRenderPipelineDescriptor*)descriptor;
    uint32_t slots = 0;
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      slots |= uint32_t(from.colorAttachments[i].pixelFormat !=
                        MTLPixelFormatInvalid)
               << i;
    }
    MTL4RenderPipelineDescriptor* to =
        NewDescriptor(from, vertex_library, pixel_library);
    SetColors(to, from, slots);
    id<MTLRenderPipelineState> state = LoadOrCompile(to, key);
    return (__bridge_retained void*)state;
  }

  void OpenArchive(const std::filesystem::path& dir, bool add) override {
    CloseArchive();
    std::error_code ec;
    std::filesystem::create_directories(dir, ec);
    std::vector<std::pair<unsigned long, std::filesystem::path>> files;
    for (const auto& entry : std::filesystem::directory_iterator(dir, ec)) {
      if (entry.path().extension() == ".mtl4") {
        files.emplace_back(
            std::strtoul(entry.path().stem().c_str(), nullptr, 10),
            entry.path());
      } else if (entry.path().extension() == ".tmp") {
        std::filesystem::remove(entry.path(), ec);
      }
    }
    std::sort(files.begin(), files.end());
    for (const auto& [number, path] : files) {
      next_segment_ = uint32_t(number) + 1;
      // Written after the archive, so one without them was cut short.
      std::vector<uint64_t> keys = ReadKeys(KeysPath(path), path);
      NSError* error = nil;
      id<MTL4Archive> archive =
          keys.empty() ? nil : [device_ newArchiveWithURL:Url(path)
                                                    error:&error];
      if (!archive) {
        XELOGW("Metal4Pipelines: archive {} dropped: {}",
               path.filename().string(),
               keys.empty() ? "incomplete or damaged" : Message(error));
        RemoveSegment(path);
        continue;
      }
      for (uint64_t key : keys) {
        archived_[key] = archive;
      }
      segments_.push_back(path);
    }
    dir_ = dir;
    XELOGI("Metal4Pipelines: archive of {} files, {} pipelines{}",
           segments_.size(), archived_.size(), add ? "" : ", full");
    GetMetalShaderBuildCensus().archive_enabled = true;
    if (!add) {
      return;
    }
    replacing_ = segments_.size() > kMaxSegments;

    capture_ = NewCapture();
    replacing_ = replacing_ && capture_;
    last_save_ = std::chrono::steady_clock::now();
  }

  void SaveArchive(bool wait) override {
    if (!wait) {
      if (std::chrono::steady_clock::now() - last_save_ < kSaveInterval) {
        return;
      }
      last_save_ = std::chrono::steady_clock::now();
    }
    bool save = false;
    {
      std::lock_guard<std::mutex> lock(capture_mutex_);
      save = capture_ && capture_->keys.size() >= (wait ? 1 : kMinPeriodicKeys);
    }
    if (save) {
      const std::filesystem::path path =
          dir_ / fmt::format("{:08}.mtl4", next_segment_++);
      dispatch_async(save_queue_, ^{
        std::shared_ptr<Capture> capture = TakeCapture();
        // Empty if a save queued before this one took them all.
        if (capture && !capture->keys.empty() && !SaveSegment(*capture, path)) {
          save_failed_ = true;
        }
      });
    }
    if (wait) {
      dispatch_sync(save_queue_, ^{
                    });
      RemoveReplaced();
    }
  }

  void CloseArchive() override {
    SaveArchive(true);
    segments_.clear();
    archived_.clear();
    saved_.clear();
    capture_ = nullptr;
    next_segment_ = 0;
    replacing_ = false;
    save_failed_ = false;
  }

 private:
  // What the pipelines compiled since the last save are written from.
  struct Capture {
    // Compiles into `serializer`.
    id<MTL4Compiler> compiler;
    id<MTL4PipelineDataSetSerializer> serializer;
    // Held shared by each compile. Metal crashes if one runs during the save.
    std::shared_mutex compiling;
    // Guarded by capture_mutex_ until the capture is taken.
    std::vector<uint64_t> keys;
  };

  // Null if Metal cannot; then nothing more is archived.
  std::shared_ptr<Capture> NewCapture() {
    MTL4PipelineDataSetSerializerDescriptor* serializer =
        [[MTL4PipelineDataSetSerializerDescriptor alloc] init];
    serializer.configuration =
        MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
    auto capture = std::make_shared<Capture>();
    capture->serializer =
        [device_ newPipelineDataSetSerializerWithDescriptor:serializer];
    MTL4CompilerDescriptor* compiler = [[MTL4CompilerDescriptor alloc] init];
    compiler.pipelineDataSetSerializer = capture->serializer;
    NSError* error = nil;
    capture->compiler = capture->serializer
                            ? [device_ newCompilerWithDescriptor:compiler
                                                           error:&error]
                            : nil;
    if (!capture->compiler) {
      XELOGW("Metal4Pipelines: nothing will be archived: {}", Message(error));
      return nullptr;
    }
    return capture;
  }

  // Compiles go on in a new capture; those begun in this one have ended.
  std::shared_ptr<Capture> TakeCapture() {
    std::shared_ptr<Capture> capture = NewCapture();
    {
      std::lock_guard<std::mutex> lock(capture_mutex_);
      capture.swap(capture_);
    }
    if (capture) {
      std::lock_guard<std::shared_mutex> ended(capture->compiling);
    }
    return capture;
  }

  static std::filesystem::path KeysPath(std::filesystem::path path) {
    return path.replace_extension(".keys");
  }

  static void RemoveSegment(const std::filesystem::path& path) {
    std::error_code ec;
    std::filesystem::remove(KeysPath(path), ec);
    std::filesystem::remove(path, ec);
  }

  // Once a session has saved what it used of the old files again. Not if that
  // was little: then it was a short one, and a later session does it.
  void RemoveReplaced() {
    if (!replacing_ || save_failed_) {
      return;
    }
    size_t kept = 0;
    {
      std::lock_guard<std::mutex> lock(capture_mutex_);
      for (const auto& [key, archive] : archived_) {
        kept += saved_.count(key);
      }
    }
    if (segments_.empty() || kept * 5 < archived_.size() * 4) {
      return;
    }
    for (const std::filesystem::path& segment : segments_) {
      RemoveSegment(segment);
    }
    XELOGI("Metal4Pipelines: {} archive files replaced, {} of {} pipelines kept",
           segments_.size(), kept, archived_.size());
    segments_.clear();
  }

  static bool SaveSegment(const Capture& capture,
                          const std::filesystem::path& path) {
    const std::vector<uint64_t>& keys = capture.keys;
    MetalShaderBuildCensus& census = GetMetalShaderBuildCensus();
    const auto start = std::chrono::steady_clock::now();
    std::filesystem::path temporary = path;
    temporary += ".tmp";
    std::error_code ec;
    NSError* error = nil;
    if ([capture.serializer serializeAsArchiveAndFlushToURL:Url(temporary)
                                                      error:&error]) {
      std::filesystem::rename(temporary, path, ec);
    }
    if (error || ec) {
      XELOGW("Metal4Pipelines: archive not saved: {}",
             error ? Message(error) : ec.message());
      std::filesystem::remove(temporary, ec);
      census.archive_save_failed.fetch_add(1, std::memory_order_relaxed);
      return false;
    }
    KeysHeader header;
    header.count = uint32_t(keys.size());
    header.archive_hash = HashFile(path);
    std::vector<uint8_t> blob(sizeof(header) + keys.size() * sizeof(uint64_t));
    std::memcpy(blob.data(), &header, sizeof(header));
    std::memcpy(blob.data() + sizeof(header), keys.data(),
                keys.size() * sizeof(uint64_t));
    MetalPipelineStorage::WriteFileAtomic(KeysPath(path), blob.data(),
                                          blob.size());
    const uint64_t bytes = std::filesystem::file_size(path, ec);
    const auto elapsed = std::chrono::steady_clock::now() - start;
    census.archive_save.Add(
        uint64_t(std::chrono::nanoseconds(elapsed).count()), ec ? 0 : bytes);
    XELOGI("Metal4Pipelines: {} pipelines archived, {} KiB in {} ms",
           keys.size(), bytes >> 10,
           std::chrono::duration_cast<std::chrono::milliseconds>(elapsed)
               .count());
    return true;
  }

  // Read without a lock: changed by OpenArchive and CloseArchive only.
  id<MTLRenderPipelineState> LoadOrCompile(
      MTL4RenderPipelineDescriptor* descriptor, uint64_t key) {
    MetalShaderBuildCensus& census = GetMetalShaderBuildCensus();
    id<MTLRenderPipelineState> state = nil;
    auto archived = archived_.find(key);
    if (archived != archived_.end()) {
      if (!replacing_) {
        state = [archived->second newRenderPipelineStateWithDescriptor:descriptor
                                                                 error:nil];
        (state ? census.archive_hits : census.archive_stale)
            .fetch_add(1, std::memory_order_relaxed);
        if (state) {
          return state;
        }
      }
    }
    MTL4CompilerTaskOptions* options = nil;
    if (archived != archived_.end()) {
      options = [[MTL4CompilerTaskOptions alloc] init];
      options.lookupArchives = @[ archived->second ];
    }
    std::shared_ptr<Capture> capture;
    std::shared_lock<std::shared_mutex> compiling;
    {
      std::lock_guard<std::mutex> lock(capture_mutex_);
      capture = capture_;
      if (capture) {
        // Never waits: only a capture that was taken is locked for the save.
        compiling = std::shared_lock<std::shared_mutex>(capture->compiling);
      }
    }
    state =
        Compile(capture ? capture->compiler : compiler_, descriptor, options);
    if (state && capture) {
      std::lock_guard<std::mutex> lock(capture_mutex_);
      capture->keys.push_back(key);
      if (replacing_) {
        saved_.insert(key);
      }
    }
    return state;
  }

  static MTL4RenderPipelineDescriptor* NewDescriptor(
      MTLRenderPipelineDescriptor* from, void* vertex_library,
      void* pixel_library) {
    MTL4RenderPipelineDescriptor* to =
        [[MTL4RenderPipelineDescriptor alloc] init];
    to.label = from.label;
    to.rasterSampleCount = from.rasterSampleCount;
    MTL4LibraryFunctionDescriptor* vertex =
        [[MTL4LibraryFunctionDescriptor alloc] init];
    vertex.library = (__bridge id<MTLLibrary>)vertex_library;
    vertex.name = from.vertexFunction.name;
    to.vertexFunctionDescriptor = vertex;
    if (pixel_library) {
      MTL4LibraryFunctionDescriptor* pixel =
          [[MTL4LibraryFunctionDescriptor alloc] init];
      pixel.library = (__bridge id<MTLLibrary>)pixel_library;
      pixel.name = from.fragmentFunction.name;
      to.fragmentFunctionDescriptor = pixel;
    }
    if (from.shaderValidation != MTLShaderValidationDefault) {
      to.options = [[MTL4PipelineOptions alloc] init];
      to.options.shaderValidation = from.shaderValidation;
    }
    return to;
  }

  static void SetColors(MTL4RenderPipelineDescriptor* to,
                        MTLRenderPipelineDescriptor* from, uint32_t slots) {
    for (uint32_t i = 0; i < xenos::kMaxColorRenderTargets; ++i) {
      if (!(slots & (1u << i))) {
        continue;
      }
      MTLRenderPipelineColorAttachmentDescriptor* a = from.colorAttachments[i];
      MTL4RenderPipelineColorAttachmentDescriptor* b = to.colorAttachments[i];
      b.pixelFormat = a.pixelFormat;
      b.writeMask = a.writeMask;
      b.blendingState =
          a.blendingEnabled ? MTL4BlendStateEnabled : MTL4BlendStateDisabled;
      b.sourceRGBBlendFactor = a.sourceRGBBlendFactor;
      b.destinationRGBBlendFactor = a.destinationRGBBlendFactor;
      b.rgbBlendOperation = a.rgbBlendOperation;
      b.sourceAlphaBlendFactor = a.sourceAlphaBlendFactor;
      b.destinationAlphaBlendFactor = a.destinationAlphaBlendFactor;
      b.alphaBlendOperation = a.alphaBlendOperation;
    }
  }

  static id<MTLRenderPipelineState> Compile(
      id<MTL4Compiler> compiler, MTL4RenderPipelineDescriptor* descriptor,
      MTL4CompilerTaskOptions* options) {
    NSError* error = nil;
    id<MTLRenderPipelineState> state =
        [compiler newRenderPipelineStateWithDescriptor:descriptor
                                   compilerTaskOptions:options
                                                 error:&error];
    if (!state) {
      XELOGE("Metal4Pipelines: compile failed: {}", Message(error));
    }
    return state;
  }

  id<MTLDevice> device_;
  id<MTL4Compiler> compiler_;

  std::filesystem::path dir_;
  std::vector<std::filesystem::path> segments_;
  std::unordered_map<uint64_t, id<MTL4Archive>> archived_;
  // Guards capture_, its keys, and saved_.
  std::mutex capture_mutex_;
  std::shared_ptr<Capture> capture_;
  std::unordered_set<uint64_t> saved_;
  uint32_t next_segment_ = 0;
  bool replacing_ = false;
  std::atomic<bool> save_failed_{false};
  std::chrono::steady_clock::time_point last_save_;
  dispatch_queue_t save_queue_ =
      dispatch_queue_create("xe.metal4.archive", DISPATCH_QUEUE_SERIAL);
};

}  // namespace

std::unique_ptr<Metal4Pipelines> Metal4Pipelines::Create(void* device_ptr) {
  id<MTLDevice> device = (__bridge id<MTLDevice>)device_ptr;
  if (@available(macOS 26.0, *)) {
    if (!cvars::metal4 || !ui::metal::Metal4Supported(device)) {
      return nullptr;
    }
    NSError* error = nil;
    id<MTL4Compiler> compiler =
        [device newCompilerWithDescriptor:[[MTL4CompilerDescriptor alloc] init]
                                    error:&error];
    if (!compiler) {
      XELOGE("Metal4Pipelines: no compiler: {}", Message(error));
      return nullptr;
    }
    XELOGI("Metal4Pipelines: compiling with Metal 4");
    return std::make_unique<Metal4PipelinesImpl>(device, compiler);
  }
  return nullptr;
}

}  // namespace metal
}  // namespace gpu
}  // namespace xe
