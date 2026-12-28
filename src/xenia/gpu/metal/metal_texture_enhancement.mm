/** Experimental offline texture cache. BSD license; see LICENSE. */
#include "xenia/gpu/metal/metal_texture_enhancement.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <array>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include "third_party/stb/stb_image.h"
#include "third_party/xxhash/xxhash.h"
#include "xenia/base/logging.h"
#include "xenia/gpu/gpu_flags.h"
#include "xenia/gpu/metal/metal_texture_pack.h"
#include "xenia/gpu/metal/metal_texture_review.h"
#include "xenia/gpu/metal/metal_texture_store.h"
#include "xenia/gpu/metal/metal_texture_upscaler.h"
namespace xe::gpu::metal {
namespace {
// Scale the enhanced texture budget to host unified memory so 2x RGBA8 menu
// and character sheets (which can easily exceed 512 MiB on fighting games like
// USF4) don't silently stop upscaling mid-session.
uint64_t EnhancementBudgetBytes() {
  static const uint64_t budget = []() -> uint64_t {
    const uint64_t phys = [NSProcessInfo processInfo].physicalMemory;
    if (phys >= (24ull << 30)) return 2048ull << 20;
    if (phys >= (16ull << 30)) return 1024ull << 20;
    return 512ull << 20;
  }();
  return budget;
}
constexpr size_t kMaxCaptures = 512;
constexpr uint64_t kCaptureBudget = 256ull << 20;
constexpr size_t kQueueBudget = 16u << 20;
constexpr uint32_t kTitle = 0x454109C1;
// Portable little-endian wire header: magic, version, width, height, levels,
// guest format, swizzle, alpha policy (v2: 0; v3: 1; v4 pilot: 2). Payload is tightly packed mip data.
using Header = std::array<uint32_t, 8>;
constexpr uint32_t kCaptureMagic = 0x31544558;  // XET1
constexpr uint32_t kReplacementMagic = 0x32544558; // XET2
bool Pow2(uint32_t v) { return v && !(v & (v - 1)); }
uint32_t Levels(uint32_t w, uint32_t h) {
  uint32_t n = 0;
  for (uint32_t s = std::max(w, h); s; s >>= 1) ++n;
  return n;
}
size_t RgbaBytes(uint32_t w, uint32_t h, uint32_t levels) {
  size_t n = 0;
  for (uint32_t l = 0; l < levels; ++l)
    n += size_t(std::max(1u, w >> l)) * std::max(1u, h >> l) * 4;
  return n;
}
std::string ContentId(const std::vector<uint8_t>& data) {
  auto hash = XXH3_128bits(data.data(), data.size());
  return fmt::format("{:016x}{:016x}", hash.high64, hash.low64);
}
bool HexId(const std::string& s) {
  return s.size() == 32 && s.find_first_not_of("0123456789abcdef") == std::string::npos;
}
}
// A texture drawn this recently stays; the camera may only have turned away.
constexpr int64_t kKeepServedMs = 10'000;
// One prepared but not drawn yet (a level still loading, or a shader that
// can't take it) only holds memory.
constexpr int64_t kKeepWaitingMs = 30'000;
int64_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}
struct TextureEnhancement::Impl {
  std::filesystem::path root;
  uint32_t title = 0;
  uint32_t enabled_title = kTitle;
  std::string title_display_name;
  bool generic = false;
  bool pack_mode = false;
  std::string pack_name, generated_filter;
  UpscalerFilter auto_upscale_filter = UpscalerFilter::kNone;
  bool dump_png = false;
  std::filesystem::path coreml_model_path;
  std::filesystem::path title_folder;
  std::unordered_map<std::string, std::array<std::vector<std::filesystem::path>, 2>> pngs;
  std::unordered_set<std::string> attempted_pngs;
  std::unordered_set<std::string> dumped_pngs;
  bool capture = false;
  bool loaded = false;
  uint64_t captured_bytes = 0, loaded_bytes = 0, gpu_bytes = 0;
  std::unordered_set<std::string> seen;
  std::unordered_set<std::string> rejected_sampling;
  struct Replacement {
    Header header;
    std::vector<uint8_t> rgba;
    void* texture = nullptr;
    uint32_t slot = 0;
    bool failed = false;
    int64_t last_used_ms = 0;
  };
  std::unordered_map<std::string, Replacement> replacements;
  struct Source {
    std::string id;
    // The original in this slot, as long as the slot maps here.
    void* texture;
  };
  std::unordered_map<uint32_t, Source> source_slots;
  std::function<void(uint32_t, void*)> retire;
  // Released, or turned away, for lack of memory; prepared when a draw next
  // wants them.
  std::unordered_set<std::string> postponed;
  int64_t next_release_ms = 0, next_trim_ms = 0, next_retry_ms = 0;
  void Postpone(const std::string& id) {
    postponed.insert(id);
    next_retry_ms = NowMs() + 250;
  }

  void Release(const std::string& key) {
    auto it = replacements.find(key);
    if (it == replacements.end()) {
      return;
    }
    Replacement& r = it->second;
    if (r.texture) {
      const uint64_t size = ((__bridge id<MTLTexture>)r.texture).allocatedSize;
      gpu_bytes -= std::min(gpu_bytes, size);
      retire(r.slot, r.texture);
    }
    loaded_bytes -= std::min<uint64_t>(loaded_bytes, r.rgba.size());
    replacements.erase(it);
    attempted_pngs.erase(key);
    postponed.insert(key);
  }
  // Makes room for `bytes` among the served textures (on the GPU) or the
  // waiting ones (in RAM). False when what is there is in use.
  bool ReleaseUnused(uint64_t bytes, bool served, int64_t now) {
    if (!pack_mode || !retire) {
      return false;
    }
    std::vector<ReplacementUse> uses;
    for (const auto& [key, r] : replacements) {
      if ((r.texture != nullptr) != served) {
        continue;
      }
      uses.push_back({key,
                      served
                          ? ((__bridge id<MTLTexture>)r.texture).allocatedSize
                          : r.rgba.size(),
                      r.last_used_ms});
    }
    const auto ids = PlanReplacementRelease(
        std::move(uses), bytes, now, served ? kKeepServedMs : kKeepWaitingMs);
    for (const auto& id : ids) {
      Release(id);
    }
    if (!ids.empty()) {
      XELOGI("TexturePack: released {} unused {} textures, GPU_bytes={} "
             "CPU_bytes={}",
             ids.size(), served ? "served" : "waiting", gpu_bytes,
             loaded_bytes);
    }
    return !ids.empty();
  }
  void TrimWaiting() {
    const int64_t now = NowMs();
    if (!pack_mode || now < next_trim_ms) {
      return;
    }
    next_trim_ms = now + 5'000;
    std::vector<std::string> old;
    for (const auto& [id, r] : replacements) {
      if (!r.texture && now - r.last_used_ms >= kKeepWaitingMs) {
        old.push_back(id);
      }
    }
    for (const auto& id : old) {
      Release(id);
    }
  }
  struct Write { std::filesystem::path path; std::vector<uint8_t> bytes; };
  std::mutex mutex;
  std::condition_variable ready;
  std::deque<Write> writes;
  size_t queued_bytes = 0;
  bool stop = false;
  std::thread worker;
  struct DecodeJob {
    std::string id;
    Header source;
    std::vector<uint8_t> compressed;
    std::vector<std::filesystem::path> files;
    UpscalerFilter upscale_filter = UpscalerFilter::kNone;
    std::filesystem::path cache_png_path;
    std::filesystem::path dump_png_path;
    uint64_t generation = 0;
    size_t reserved_bytes = 0;
  };
  struct Decoded {
    std::string id;
    Replacement replacement;
    uint64_t generation;
    size_t reserved_bytes;
  };
  std::deque<DecodeJob> decode_jobs;
  std::deque<Decoded> decoded;
  std::condition_variable decode_ready;
  std::thread decode_worker;
  void* mtl_device = nullptr;
  TextureUpscaler upscaler;
  // Used by the decode worker only.
  std::unique_ptr<TextureStoreBudget> store;
  bool upscaler_init_attempted = false;
  bool logged_coreml_fallback = false;
  uint64_t generation = 0;
  size_t decode_input_bytes = 0;
  static constexpr size_t kDecodeInputBudget = 128u << 20;

  void DrainDecoded() {
    std::deque<Decoded> results;
    { std::lock_guard lock(mutex); results.swap(decoded); }
    for (auto& result : results) {
      if (result.generation != generation) continue;
      if (result.replacement.rgba.empty()) {
        loaded_bytes -= result.reserved_bytes;
        continue;
      }
      result.replacement.last_used_ms = NowMs();
      replacements.emplace(result.id, std::move(result.replacement));
      XELOGI("TexturePack: prepared {} asynchronously CPU_bytes={}", result.id, loaded_bytes);
    }
  }
  void StartDecodeWorker() {
    if (decode_worker.joinable()) return;
    decode_worker = std::thread([this] {
      for (;;) {
        DecodeJob job;
        { std::unique_lock lock(mutex);
          decode_ready.wait(lock, [&] { return stop || !decode_jobs.empty(); });
          if (stop) return;
          job = std::move(decode_jobs.front()); decode_jobs.pop_front();
        }
        const auto started = std::chrono::steady_clock::now();
        Replacement replacement{};
        try { replacement = ProcessDecodeJob(job); }
        catch (const std::exception& e) {
          XELOGW("TexturePack: preparation failed for {}: {}", job.id, e.what());
        }
        if (job.reserved_bytes > 0) {
          XELOGI("TexturePack: worker preparation {} took {} ms", job.id,
                 std::chrono::duration_cast<std::chrono::milliseconds>(
                     std::chrono::steady_clock::now() - started).count());
        }
        { std::lock_guard lock(mutex);
          if (stop) return;
          if (job.generation != generation) continue;
          decode_input_bytes -= job.compressed.size();
          decoded.push_back({job.id, std::move(replacement), job.generation, job.reserved_bytes});
        }
      }
    });
  }
  ~Impl() {
    { std::lock_guard lock(mutex); stop = true; }
    ready.notify_all();
    decode_ready.notify_all();
    if (worker.joinable()) worker.join();
    if (decode_worker.joinable()) decode_worker.join();
    for (auto& [name, r] : replacements) {
      if (r.texture) { id<MTLTexture> t = (__bridge_transfer id<MTLTexture>)r.texture; (void)t; }
    }
    if (mtl_device) {
      id<MTLDevice> d = (__bridge_transfer id<MTLDevice>)mtl_device;
      (void)d;
      mtl_device = nullptr;
    }
  }
  void StartWorker() {
    if (worker.joinable()) return;
    worker = std::thread([this] {
      for (;;) {
        Write job;
        { std::unique_lock lock(mutex);
          ready.wait(lock, [&] { return stop || !writes.empty(); });
          if (writes.empty()) return;
          job = std::move(writes.front()); writes.pop_front();
          queued_bytes -= job.bytes.size();
        }
        std::error_code ec;
        std::filesystem::create_directories(job.path.parent_path(), ec);
        if (ec || std::filesystem::exists(job.path, ec)) continue;
        auto tmp = job.path; tmp += ".tmp";
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        out.write(reinterpret_cast<const char*>(job.bytes.data()), job.bytes.size());
        out.close();
        if (out) std::filesystem::rename(tmp, job.path, ec);
        if (!out || ec) XELOGW("TextureML: capture write failed: {}", job.path.string());
      }
    });
  }
  void IndexPacks() {
    if (root.empty()) {
      XELOGI("TexturePack: live native upscaling active (filter={}, in-memory only; set texture_pack_path to cache PNGs)",
             generated_filter);
      return;
    }
    bool ambiguous = false;
    title_folder = ResolveOrUpgradePackTitleFolder(
        root, enabled_title, title_display_name, &ambiguous);
    if (ambiguous) {
      XELOGW("TexturePack: ambiguous title folder for {:08X} in {}", enabled_title, root.string());
      return;
    }
    if (auto_upscale_filter != UpscalerFilter::kNone &&
        PackComponent(generated_filter)) {
      AdoptSharedModelSet(title_folder, generated_filter);
      MarkTextureSetUsed(title_folder / "generated" / generated_filter);
    }
    std::error_code exists_ec;
    if (title_folder.empty() || !std::filesystem::is_directory(title_folder, exists_ec)) {
      if (!dump_png && auto_upscale_filter == UpscalerFilter::kNone) {
        XELOGW("TexturePack: missing title folder for {:08X} in {}", enabled_title, root.string());
        title_folder.clear();
        return;
      }
      XELOGI("TexturePack: will cache textures for {:08X} under {}", enabled_title, title_folder.string());
      return;
    }
    for (const auto& [selection, subdir] : {
             std::pair{pack_name, "packs"}, std::pair{generated_filter, "generated"}}) {
      if (!PackComponent(selection)) continue;
      std::error_code ec;
      std::filesystem::directory_iterator it(title_folder / subdir / selection, ec), end;
      for (; !ec && it != end && pngs.size() < 16384; it.increment(ec)) {
        const auto path = it->path();
        const auto id = path.stem().string();
        if (path.extension() == ".png" && (HexId(id) || (id.starts_with("bcv1-") && HexId(id.substr(5))) || (id.starts_with("bctop1-") && HexId(id.substr(7)))) && it->is_regular_file(ec))
          pngs[id][std::string(subdir) == "packs" ? 0 : 1].push_back(path);
      }
    }
    XELOGI("TexturePack: indexed {} identities in {} (auto_upscale={}, dump_png={})",
           pngs.size(), title_folder.string(),
           auto_upscale_filter != UpscalerFilter::kNone ? generated_filter : "off",
           dump_png);
  }
  void LoadPng(const std::string& id, const std::string& canonical, const std::string& top, const Header& source,
               const std::vector<uint8_t>& compressed) {
    std::vector<std::filesystem::path> files;
    for (size_t priority = 0; priority < 2; ++priority) {
      for (const auto& key : {canonical, id, top}) {
        auto found = pngs.find(key);
        if (found != pngs.end())
          files.insert(files.end(), found->second[priority].begin(), found->second[priority].end());
      }
    }
    const bool want_replace =
        (!files.empty() || auto_upscale_filter != UpscalerFilter::kNone) &&
        attempted_pngs.size() < 16384 && !attempted_pngs.count(id) &&
        !replacements.count(id);
    const bool want_dump =
        dump_png && !title_folder.empty() && dumped_pngs.size() < 16384 &&
        !dumped_pngs.count(canonical);
    if (!want_replace && !want_dump) return;

    const uint32_t w = source[2] * 2, h = source[3] * 2, levels = source[4] + 1;
    const uint32_t resident_levels = EnhancementResidentLevels(levels);
    const size_t bytes = want_replace ? RgbaBytes(w, h, resident_levels) : 0;
    const uint64_t budget = EnhancementBudgetBytes();
    if (bytes > budget - loaded_bytes &&
        !(bytes <= budget &&
          ReleaseUnused(bytes - (budget - loaded_bytes), false, NowMs()))) {
      if (want_replace) {
        Postpone(id);
      }
      if (!want_dump) return;
    }
    const bool do_replace = want_replace && bytes <= budget - loaded_bytes;
    const size_t reserve = do_replace ? bytes : 0;

    std::filesystem::path cache_png_path;
    if (do_replace && auto_upscale_filter != UpscalerFilter::kNone &&
        !title_folder.empty() && PackComponent(generated_filter)) {
      cache_png_path = title_folder / "generated" / generated_filter / (canonical + ".png");
    }
    std::filesystem::path dump_png_path;
    if (want_dump) {
      dump_png_path = title_folder / "dumps" / (canonical + ".png");
    }

    StartDecodeWorker();
    { std::lock_guard lock(mutex);
      if (compressed.size() > kDecodeInputBudget - decode_input_bytes) {
        if (want_replace) {
          Postpone(id);
        }
        return;
      }
      decode_jobs.push_back({id, source, compressed,
                             do_replace ? std::move(files) : std::vector<std::filesystem::path>{},
                             do_replace ? auto_upscale_filter : UpscalerFilter::kNone,
                             std::move(cache_png_path), std::move(dump_png_path),
                             generation, reserve});
      decode_input_bytes += compressed.size();
      loaded_bytes += reserve;
      if (do_replace) attempted_pngs.insert(id);
      if (want_dump) dumped_pngs.insert(canonical);
    }
    decode_ready.notify_one();
  }
  static bool TryLoadPngFile(const std::filesystem::path& path, uint32_t w, uint32_t h,
                             uint8_t* dst_rgba) {
    std::error_code ec;
    auto size = std::filesystem::file_size(path, ec);
    if (ec || size < 8 || size > (64u << 20)) return false;
    std::vector<uint8_t> encoded(size);
    std::ifstream in(path, std::ios::binary);
    in.read(reinterpret_cast<char*>(encoded.data()), size);
    const uint8_t signature[] = {137,80,78,71,13,10,26,10};
    int pw = 0, ph = 0, channels = 0;
    if (!in || std::memcmp(encoded.data(), signature, 8) ||
        !stbi_info_from_memory(encoded.data(), int(size), &pw, &ph, &channels) ||
        pw != int(w) || ph != int(h) ||
        stbi_is_16_bit_from_memory(encoded.data(), int(size))) return false;
    std::unique_ptr<stbi_uc, decltype(&stbi_image_free)> pixels(
        stbi_load_from_memory(encoded.data(), int(size), &pw, &ph, &channels, 4),
        stbi_image_free);
    if (!pixels) return false;
    std::memcpy(dst_rgba, pixels.get(), size_t(w) * h * 4);
    return true;
  }
  static void DecodeOriginalMips(const Header& source,
                                 const std::vector<uint8_t>& compressed,
                                 uint8_t* dst) {
    size_t src_offset = sizeof(Header), dst_offset = 0;
    const uint32_t bpb = source[5] == 18 ? 8u : 16u;
    for (uint32_t l = 0; l < source[4]; ++l) {
      uint32_t mw = std::max(1u, source[2] >> l), mh = std::max(1u, source[3] >> l);
      PackDecodeBCFormat(compressed.data() + src_offset, mw, mh, source[5],
                         dst + dst_offset);
      src_offset += size_t((mw + 3) / 4) * ((mh + 3) / 4) * bpb;
      dst_offset += size_t(mw) * mh * 4;
    }
  }
  Replacement ProcessDecodeJob(const DecodeJob& job) {
    const auto& source = job.source;
    const auto& compressed = job.compressed;
    const uint32_t orig_w = source[2], orig_h = source[3];
    const uint32_t w = orig_w * 2, h = orig_h * 2, levels = source[4] + 1;
    const size_t bytes = job.reserved_bytes;

    // Dump-only job (no replacement requested).
    if (bytes == 0) {
      if (!job.dump_png_path.empty()) {
        std::error_code ec;
        if (!std::filesystem::exists(job.dump_png_path, ec)) {
          std::vector<uint8_t> mip0(size_t(orig_w) * orig_h * 4);
          PackDecodeBCFormat(compressed.data() + sizeof(Header), orig_w, orig_h,
                             source[5], mip0.data());
          TextureUpscaler::WritePngAtomic(job.dump_png_path, mip0.data(), orig_w, orig_h);
        }
      }
      return {};
    }

    Replacement r{};
    r.header = {kReplacementMagic, 5, w, h, levels, source[5], 0x688, 1};
    r.rgba.resize(bytes);
    const size_t top_bytes = size_t(w) * h * 4;

    // 1) Try explicit pack / cached generated PNG files first (packs/ always win).
    bool have_top = false;
    std::filesystem::path loaded_from;
    for (const auto& path : job.files) {
      if (TryLoadPngFile(path, w, h, r.rgba.data())) {
        have_top = true;
        loaded_from = path;
        break;
      }
    }
    // Also check if a generated cache PNG was already written earlier in this session.
    if (!have_top && !job.cache_png_path.empty()) {
      std::error_code ec;
      if (std::filesystem::exists(job.cache_png_path, ec) &&
          TryLoadPngFile(job.cache_png_path, w, h, r.rgba.data())) {
        have_top = true;
        loaded_from = job.cache_png_path;
      }
    }

    // Decode authoritative original mips. Base-only textures only upload mip 0
    // (resident_levels == 1), so decode original mip 0 into a temporary scratch
    // buffer only when needed for dumping or live upscaling.
    const uint32_t resident_levels = EnhancementResidentLevels(levels);
    std::vector<uint8_t> scratch_orig_mip0;
    const uint8_t* orig_mip0 = nullptr;
    if (resident_levels > 1) {
      DecodeOriginalMips(source, compressed, r.rgba.data() + top_bytes);
      orig_mip0 = r.rgba.data() + top_bytes;
    } else if (!have_top || !job.dump_png_path.empty()) {
      scratch_orig_mip0.resize(size_t(orig_w) * orig_h * 4);
      PackDecodeBCFormat(compressed.data() + sizeof(Header), orig_w, orig_h,
                         source[5], scratch_orig_mip0.data());
      orig_mip0 = scratch_orig_mip0.data();
    }

    if (!job.dump_png_path.empty() && orig_mip0) {
      std::error_code ec;
      if (!std::filesystem::exists(job.dump_png_path, ec)) {
        TextureUpscaler::WritePngAtomic(job.dump_png_path, orig_mip0, orig_w, orig_h);
      }
    }

    if (have_top) {
      XELOGI("TexturePack: decoded {} from {} on worker", job.id, loaded_from.string());
      return r;
    }

    // 2) Live native 2x upscaling (zero external dependencies).
    if (job.upscale_filter == UpscalerFilter::kNone) {
      XELOGW("TexturePack: no valid PNG for {}; original retained", job.id);
      return {};
    }

    if (!upscaler_init_attempted) {
      upscaler_init_attempted = true;
      upscaler.Initialize(mtl_device, coreml_model_path);
    }
    if (!upscaler.IsInitialized()) {
      XELOGW("TexturePack: native upscaler unavailable for {}; original retained", job.id);
      return {};
    }

    std::vector<uint8_t> top_rgba;
    const bool wrap = source[4] > 1;
    if (!upscaler.Upscale2x(orig_mip0, orig_w, orig_h, wrap, job.upscale_filter, top_rgba) ||
        top_rgba.size() != top_bytes) {
      XELOGW("TexturePack: native upscale failed for {}; original retained", job.id);
      return {};
    }
    std::memcpy(r.rgba.data(), top_rgba.data(), top_bytes);

    if (job.upscale_filter == UpscalerFilter::kCoreML2x &&
        !upscaler.HasCoreMLModel() && !logged_coreml_fallback) {
      logged_coreml_fallback = true;
      XELOGW("TexturePack: coreml-2x selected without a loaded CoreML model; "
             "falling back to built-in Metal scaler in memory (not caching to coreml-2x)");
    }
    const bool can_cache = !job.cache_png_path.empty() &&
                           (job.upscale_filter != UpscalerFilter::kCoreML2x ||
                            (upscaler.HasCoreMLModel() &&
                             upscaler.ModelPath() == coreml_model_path));
    std::error_code ec;
    if (can_cache && !std::filesystem::exists(job.cache_png_path, ec)) {
      if (!store) {
        store = std::make_unique<TextureStoreBudget>(
            root, title_folder.filename().string(), generated_filter,
            uint64_t(std::max(cvars::texture_cache_limit_gb, 0)) << 30);
      }
      if (store->MaySave() && TextureUpscaler::WritePngAtomic(
                                  job.cache_png_path, top_rgba.data(), w, h)) {
        const auto saved = std::filesystem::file_size(job.cache_png_path, ec);
        if (!ec) {
          store->Saved(saved);
        }
      }
    }
    XELOGI("TexturePack: upscaled {} ({}x{} -> {}x{}, filter={}, cached={})",
           job.id, orig_w, orig_h, w, h,
           TextureUpscaler::CanonicalFilterName(job.upscale_filter),
           can_cache);
    return r;
  }
  void Load() {
    if (loaded) return;
    loaded = true;
    if (pack_mode) { IndexPacks(); return; }
    std::error_code ec;
    const auto title_name = fmt::format("{:08X}", enabled_title);
    std::unordered_map<std::string, TextureReviewEntry> reviews;
    if (generic) {
      const auto review_path = root / title_name / "approvals.txt";
      const auto size = std::filesystem::file_size(review_path, ec);
      std::ifstream review_file(review_path);
      if (ec || size > 16384 || !review_file || !ParseTextureReview(review_file, title_name, reviews)) {
        XELOGI("TextureML: no valid review manifest for {}; originals retained", title_name);
        return;
      }
    }
    auto dir = root / title_name / "replacements";
    std::filesystem::directory_iterator it(dir, ec), end;
    for (; !ec && it != end; it.increment(ec)) {
      const auto path = it->path();
      const std::string id = path.stem().string();
      if (path.extension() != ".xet2" || !HexId(id) || replacements.size() >= 128) continue;
      const auto size = it->file_size(ec);
      if (ec) break;
      if (size < sizeof(Header) + 64 || size > EnhancementBudgetBytes() - loaded_bytes) continue;
      std::ifstream in(path, std::ios::binary);
      Replacement r{};
      std::array<char,32> source_id{}, payload_id{};
      in.read(reinterpret_cast<char*>(r.header.data()), sizeof(Header));
      in.read(source_id.data(), source_id.size());
      in.read(payload_id.data(), payload_id.size());
      const auto& h = r.header;
      const auto review = reviews.find(id);
      const bool reviewed = generic && h[1] == 5 && review != reviews.end() &&
          h[7] == review->second.policy &&
          std::string(payload_id.data(), payload_id.size()) == review->second.payload &&
          (h[7] == 0 || h[5] == 20);
      const char* alpha_env = std::getenv("XE_MADDEN_TEXTURE_ALPHA");
      const bool independent_alpha = h[1] == 3 && h[7] == 1 && h[5] == 20 &&
          alpha_env && std::string(alpha_env) == "1";
      const char* joint_env = std::getenv("XE_MADDEN_TEXTURE_JOINT_ALPHA");
      const bool joint_alpha = h[1] == 4 && h[7] == 2 && h[5] == 20 &&
          h[2] == 512 && h[3] == 512 && h[4] == 2 &&
          id == "ae3a2390a224c139997a4f9f6e19c227" &&
          joint_env && std::string(joint_env) == "1";
      if (!in || h[0] != kReplacementMagic ||
          (generic ? !reviewed : (!(h[1] == 2 && h[7] == 0) && !independent_alpha && !joint_alpha)) ||
          !Pow2(h[2]) || !Pow2(h[3]) || h[2] < 128 || h[3] < 128 ||
          h[2] > (generic ? 4096u : 2048u) || h[3] > (generic ? 4096u : 2048u) || (h[4] < 2 || h[4] > Levels(h[2],h[3])) ||
          (h[5] != 18 && h[5] != 20) || h[6] != 0x688 ||
          std::string(source_id.data(),source_id.size()) != id) continue;
      const size_t bytes = RgbaBytes(h[2],h[3],h[4]);
      if (size != sizeof(Header) + 64 + bytes) continue;
      r.rgba.resize(bytes);
      in.read(reinterpret_cast<char*>(r.rgba.data()),bytes);
      if (!in || ContentId(r.rgba) != std::string(payload_id.data(), payload_id.size())) continue;
      bool opaque = true;
      for (size_t i=3;i<bytes;i+=4) if (r.rgba[i]!=255) { opaque=false; break; }
      if (!opaque && (generic ? (!reviewed || h[7] == 0) : (!independent_alpha && !joint_alpha))) continue;
      loaded_bytes += bytes;
      replacements.emplace(id, std::move(r));
    }
    XELOGI("TextureML: loaded {} approved replacements ({} bytes), capture={}",
           replacements.size(), loaded_bytes, capture);
  }
};
TextureEnhancement::TextureEnhancement() : impl_(std::make_unique<Impl>()) {
  const char* pack_root = std::getenv("XE_TEXTURE_PACK_ROOT");
  const char* cache_root = std::getenv("XE_TEXTURE_CACHE");
  if (const char* root = pack_root ? pack_root : cache_root) {
    impl_->pack_mode = pack_root != nullptr;
    impl_->generic = true;
    impl_->root = root;
    impl_->enabled_title = 0;
    if (const char* title = std::getenv("XE_TEXTURE_TITLE")) {
      std::string value(title);
      if (value.size() == 8 && value.find_first_not_of("0123456789abcdefABCDEF") == std::string::npos)
        impl_->enabled_title = uint32_t(std::stoul(value, nullptr, 16));
    }
  } else if (const char* root = std::getenv("XE_MADDEN_TEXTURE_CACHE")) impl_->root = root;
  const char* capture = std::getenv(impl_->generic ? "XE_TEXTURE_CAPTURE" : "XE_MADDEN_TEXTURE_CAPTURE");
  impl_->capture = capture && !std::strcmp(capture,"1");
}
TextureEnhancement::~TextureEnhancement() = default;
void TextureEnhancement::SetTitle(uint32_t title,
                                  const std::string& title_name) {
  impl_->title = title;
  if (!title_name.empty()) {
    impl_->title_display_name = title_name;
  }
  // Read saved/per-title settings after the title configuration has been applied.
  // Existing resources remain alive through the cache's quiescent Clear boundary.
  if (!impl_->loaded && title) {
    const char* pack = std::getenv("XE_TEXTURE_PACK");
    const char* filter = std::getenv("XE_TEXTURE_FILTER");
    const char* dump_png_env = std::getenv("XE_TEXTURE_DUMP_PNG");
    const char* auto_upscale_env = std::getenv("XE_TEXTURE_AUTO_UPSCALE");
    const char* model_env = std::getenv("XE_TEXTURE_UPSCALER_MODEL");

    const std::string configured_pack = pack ? pack : cvars::texture_pack_name;
    const std::string configured_filter =
        filter ? filter : cvars::texture_generated_filter;
    const bool configured_dump_png =
        (dump_png_env && !std::strcmp(dump_png_env, "1")) ||
        cvars::texture_dump_png;
    const bool configured_auto_upscale =
        auto_upscale_env ? !std::strcmp(auto_upscale_env, "1")
                         : cvars::texture_auto_upscale;
    const UpscalerFilter builtin =
        TextureUpscaler::ParseFilter(configured_filter);

    const bool any_pack_feature =
        !cvars::texture_pack_path.empty() || !configured_pack.empty() ||
        !configured_filter.empty() || configured_dump_png;
    if (impl_->root.empty() && any_pack_feature) {
      impl_->root =
          TextureUpscaler::EffectiveTexturePackRoot(cvars::texture_pack_path);
      impl_->generic = impl_->pack_mode = true;
      impl_->enabled_title = title;
    }
    if (impl_->pack_mode) {
      impl_->pack_name = configured_pack;
      impl_->generated_filter = configured_filter;
      impl_->dump_png = configured_dump_png && !impl_->root.empty();
      impl_->auto_upscale_filter =
          configured_auto_upscale ? builtin : UpscalerFilter::kNone;
      if (builtin == UpscalerFilter::kCoreML2x) {
        impl_->coreml_model_path = TextureUpscaler::ResolveModelPath(
            model_env ? std::filesystem::path(model_env)
                      : cvars::texture_upscaler_model);
      }
      if (builtin != UpscalerFilter::kNone) {
        impl_->generated_filter =
            GeneratedSetName(TextureUpscaler::CanonicalFilterName(builtin),
                             impl_->coreml_model_path);
      }
    }
  }
  const bool has_work =
      !impl_->root.empty() ||
      impl_->auto_upscale_filter != UpscalerFilter::kNone;
  if (impl_->enabled_title && title == impl_->enabled_title && has_work) {
    impl_->Load();
  }
}
bool TextureEnhancement::Candidate(const xenos::xe_gpu_texture_fetch_t& f, bool s) const {
  const auto& p=*impl_;
  const bool live_upscale = p.auto_upscale_filter != UpscalerFilter::kNone;
  const bool active = p.capture || p.dump_png || live_upscale ||
                      !p.replacements.empty() || !p.pngs.empty();
  if (!p.enabled_title || p.title != p.enabled_title || !active) return false;
  if (!live_upscale && p.root.empty()) return false;
  static std::unordered_set<std::string> census;
  static uint32_t census_attempts = 0;
  if (census_attempts < 512 && census.size() < 48) {
    ++census_attempts;
    const auto census_key = fmt::format("{}:{}:{}:{}:{}:{}:{}", f.size_2d.width+1, f.size_2d.height+1, uint32_t(f.format), uint32_t(f.swizzle), uint32_t(f.mip_max_level), uint32_t(f.dimension), s);
    if (census.insert(census_key).second) {
      XELOGI("TextureML: candidate census {}x{} fmt={} swizzle={:03X} signs={},{},{},{} mips={}-{} dim={} stacked={} depth={} signed={}", f.size_2d.width+1,f.size_2d.height+1,uint32_t(f.format),uint32_t(f.swizzle),uint32_t(f.sign_x),uint32_t(f.sign_y),uint32_t(f.sign_z),uint32_t(f.sign_w),f.mip_min_level,f.mip_max_level,uint32_t(f.dimension),uint32_t(f.stacked),uint32_t(f.size_2d.stack_depth),s);
    }
  }
  return !s && f.dimension==xenos::DataDimension::k2DOrStacked && (!f.stacked || f.size_2d.stack_depth == 0) &&
      (f.format==xenos::TextureFormat::k_DXT1 || f.format==xenos::TextureFormat::k_DXT2_3 || f.format==xenos::TextureFormat::k_DXT4_5) &&
      (f.swizzle & 0xFFF)==0x688 && f.sign_x==xenos::TextureSign::kUnsigned && f.sign_y==xenos::TextureSign::kUnsigned && f.sign_z==xenos::TextureSign::kUnsigned && f.sign_w==xenos::TextureSign::kUnsigned &&
      ((Pow2(f.size_2d.width+1) && Pow2(f.size_2d.height+1)) ||
       (p.pack_mode && f.mip_min_level == 0 && f.mip_max_level == 0)) &&
      f.size_2d.width>=63 && f.size_2d.height>=63 && f.size_2d.width<(p.generic ? 2048u : 1024u) && f.size_2d.height<(p.generic ? 2048u : 1024u);
}
void TextureEnhancement::ForgetSlot(uint32_t slot) { impl_->source_slots.erase(slot); }
void TextureEnhancement::Observe(uint32_t slot, const xenos::xe_gpu_texture_fetch_t& f, void* texture) {
  if (!slot || !Candidate(f,false)) return;
  id<MTLTexture> t=(__bridge id<MTLTexture>)texture;
  static uint32_t observed = 0;
  if (observed++ < 32) XELOGI("TextureML: observed {}x{} levels={} fmt={}",uint32_t(t.width),uint32_t(t.height),uint32_t(t.mipmapLevelCount),uint32_t(t.pixelFormat));
  if (t.storageMode != MTLStorageModeShared ||
      t.textureType != MTLTextureType2DArray || t.arrayLength != 1 ||
      t.mipmapLevelCount > Levels(uint32_t(t.width), uint32_t(t.height))) {
    return;
  }
  if ((!Pow2(uint32_t(t.width)) || !Pow2(uint32_t(t.height))) && t.mipmapLevelCount != 1) return;
  Header h{kCaptureMagic,1,uint32_t(t.width),uint32_t(t.height),uint32_t(t.mipmapLevelCount),uint32_t(f.format),0x688,0};
  std::vector<uint8_t> data(sizeof(h)); std::memcpy(data.data(),h.data(),sizeof(h));
  const uint32_t bpb=f.format==xenos::TextureFormat::k_DXT1 ? 8:16;
  for (uint32_t l=0;l<h[4];++l) {
    uint32_t w=std::max(1u,h[2]>>l),ht=std::max(1u,h[3]>>l);
    size_t row=((w+3)/4)*bpb, bytes=row*((ht+3)/4), offset=data.size();
    data.resize(offset+bytes);
    [t getBytes:data.data()+offset bytesPerRow:row bytesPerImage:bytes fromRegion:MTLRegionMake2D(0,0,w,ht) mipmapLevel:l slice:0];
  }
  auto& p=*impl_;
  const std::string id=ContentId(data);
  if (p.pack_mode) {
    if (!p.mtl_device && t.device) {
      p.mtl_device = (__bridge_retained void*)t.device;
    }
    p.DrainDecoded();
    // Record ownership while pending too. ForgetSlot / subsequent uploads replace
    // this mapping, so late results can never attach to a reused original slot.
    p.source_slots[slot] = {id, texture};
    auto canonical = PackCanonicalBytes(data);
    if (!canonical.empty()) p.LoadPng(id, "bcv1-" + ContentId(canonical), "bctop1-" + ContentId(PackTopBytes(data)), h, data);
  }
  if (auto it=p.replacements.find(id); it!=p.replacements.end()) {
    const auto& rh=it->second.header;
    if (rh[2]==h[2]*2 && rh[3]==h[3]*2 && rh[4]==h[4]+1 && rh[5]==h[5])
      p.source_slots[slot] = {id, texture};
  }
  if (!p.capture || p.seen.count(id) || p.seen.size()>=kMaxCaptures ||
      data.size()>kCaptureBudget-p.captured_bytes) return;
  p.StartWorker();
  { std::lock_guard lock(p.mutex);
    if (data.size()>kQueueBudget-p.queued_bytes) return;
    p.queued_bytes+=data.size(); p.captured_bytes+=data.size(); p.seen.insert(id);
    const auto capture_title_dir =
        !p.title_folder.empty()
            ? p.title_folder
            : (p.root / FormatPackTitleFolder(p.title, p.title_display_name));
    p.writes.push_back({capture_title_dir / "captures" / (id + ".xet1"),
                        std::move(data)});
  }
  p.ready.notify_one();
  XELOGI("TextureML: captured {} {}x{} fmt={} levels={}",id,h[2],h[3],h[5],h[4]);
}
void TextureEnhancement::NoteSamplingRejected(
    uint32_t slot, const xenos::xe_gpu_texture_fetch_t& f) {
  auto& p = *impl_;
  auto source = p.source_slots.find(slot);
  p.DrainDecoded();
  if (source == p.source_slots.end() ||
      !p.replacements.count(source->second.id) ||
      !p.rejected_sampling.insert(source->second.id).second) {
    return;
  }
  XELOGI("TextureML: original fallback {} sampling guard; mips={}-{} "
         "filters={}/{}/{} lod_bias={} (instruction guards also apply)",
         source->second.id, f.mip_min_level, f.mip_max_level,
         uint32_t(f.mag_filter), uint32_t(f.min_filter), uint32_t(f.mip_filter),
         int32_t(f.lod_bias));
}
bool TextureEnhancement::HasReplacement(uint32_t original_slot) const {
  impl_->DrainDecoded();
  auto source = impl_->source_slots.find(original_slot);
  return source != impl_->source_slots.end() &&
         impl_->replacements.count(source->second.id) != 0;
}
void TextureEnhancement::SetRetire(
    std::function<void(uint32_t slot, void* texture)> retire) {
  impl_->retire = std::move(retire);
}
uint32_t TextureEnhancement::Select(
    uint32_t original, const xenos::xe_gpu_texture_fetch_t& fetch, void* device,
    const std::function<uint32_t(void*)>& publish, std::vector<void*>& active,
    bool base_only) {
  auto& p=*impl_;
  p.DrainDecoded();
  p.TrimWaiting();
  if (!p.enabled_title || p.title!=p.enabled_title) return original;
  auto source=p.source_slots.find(original);
  if (source==p.source_slots.end()) return original;
  const std::string key = source->second.id;
  auto replacement = p.replacements.find(key);
  if (replacement == p.replacements.end()) {
    if (!p.postponed.empty() && p.postponed.count(key) &&
        NowMs() >= p.next_retry_ms) {
      p.postponed.erase(key);
      Observe(original, fetch, source->second.texture);
    }
    return original;
  }
  auto& r=replacement->second;
  const int64_t now = NowMs();
  r.last_used_ms = now;
  // A max-zero sampler is not a reliable host clamp for a stored full chain.
  // The newly admitted point-sampled UI path must have a one-level resource.
  if (r.failed || (base_only && EnhancementResidentLevels(r.header[4]) != 1)) return original;
  if (!r.texture) {
    const uint64_t budget = EnhancementBudgetBytes();
    if (r.rgba.empty() || r.rgba.size() > budget) {
      return original;
    }
    // The allocation is padded; leave room for that.
    const uint64_t need = r.rgba.size() + (r.rgba.size() >> 4);
    const uint64_t room = budget - std::min(budget, p.gpu_bytes);
    if (need > room) {
      // Looking through all of them costs time; not for every draw.
      if (now < p.next_release_ms) {
        return original;
      }
      if (!p.ReleaseUnused(need - room, true, now)) {
        p.next_release_ms = now + 1'000;
        return original;
      }
    }
    id<MTLDevice> d=(__bridge id<MTLDevice>)device;
    auto desc=[[MTLTextureDescriptor alloc] init];
    desc.textureType=MTLTextureType2DArray; desc.arrayLength=1;
    desc.pixelFormat=MTLPixelFormatRGBA8Unorm;
    desc.width=r.header[2];desc.height=r.header[3];desc.mipmapLevelCount=EnhancementResidentLevels(r.header[4]);
    desc.storageMode=MTLStorageModeShared;desc.usage=MTLTextureUsageShaderRead;
    id<MTLTexture> t=[d newTextureWithDescriptor:desc];
    if (!t) {
      r.failed = true;
      return original;
    }
    size_t offset=0;
    for (uint32_t l=0;l<desc.mipmapLevelCount;++l) {
      uint32_t w=std::max(1u,r.header[2]>>l),h=std::max(1u,r.header[3]>>l);
      [t replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:l slice:0 withBytes:r.rgba.data()+offset bytesPerRow:w*4 bytesPerImage:size_t(w)*h*4];
      offset+=size_t(w)*h*4;
    }
    r.slot=publish((__bridge void*)t);
    if (!r.slot) { r.failed=true; return original; }
    r.texture=(__bridge_retained void*)t; p.gpu_bytes+=t.allocatedSize;
    // In pack/live-upscale mode, release the CPU staging copy once uploaded to
    // Metal so we don't double-hold unified memory; cached PNGs reload cleanly
    // from disk if the texture cache is later cleared.
    if (p.pack_mode && !r.rgba.empty()) {
      p.loaded_bytes = (p.loaded_bytes >= r.rgba.size())
                           ? (p.loaded_bytes - r.rgba.size())
                           : 0;
      std::vector<uint8_t>().swap(r.rgba);
    }
    XELOGI("TextureML: serving {} {}x{} slot={} GPU_bytes={}", key, r.header[2],
           r.header[3], r.slot, p.gpu_bytes);
  }
  active.push_back(r.texture); return r.slot;
}
void TextureEnhancement::AppendTextures(std::vector<void*>& out) const {
  for (const auto& [name,r]:impl_->replacements) if (r.texture) out.push_back(r.texture);
}
void TextureEnhancement::Clear(
    const std::function<void(uint32_t)>& release_slot,
    const std::function<void(void*)>& release_texture) {
  { std::lock_guard lock(impl_->mutex);
    ++impl_->generation;
    impl_->decode_jobs.clear(); impl_->decoded.clear();
    impl_->decode_input_bytes = 0;
  }
  impl_->attempted_pngs.clear();
  impl_->loaded_bytes = 0;
  for (auto it = impl_->replacements.begin(); it != impl_->replacements.end();) {
    auto& r = it->second;
    if (r.slot) release_slot(r.slot);
    if (r.texture) {
      if (release_texture) release_texture(r.texture);
      id<MTLTexture> t=(__bridge_transfer id<MTLTexture>)r.texture; (void)t;
    }
    r.texture=nullptr; r.slot=0; r.failed=false;
    if (impl_->pack_mode && r.rgba.empty()) {
      it = impl_->replacements.erase(it);
    } else {
      impl_->loaded_bytes += r.rgba.size();
      ++it;
    }
  }
  impl_->gpu_bytes = 0;
  impl_->source_slots.clear();
  impl_->postponed.clear();
}
}
