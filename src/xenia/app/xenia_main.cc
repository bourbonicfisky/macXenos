/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2022 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <functional>
#include <memory>
#include <string>
#include <thread>

#include "xenia/app/discord/discord_presence.h"
#include "xenia/app/emulator_window.h"
#include "xenia/app/host_cache_version.h"
#include "xenia/base/assert.h"
#include "xenia/base/cvar.h"
#include "xenia/base/debugging.h"
#include "xenia/base/filesystem.h"
#include "xenia/base/logging.h"
#include "xenia/base/platform.h"
#include "xenia/base/profiling.h"
#include "xenia/base/threading.h"
#include "xenia/config.h"
#include "xenia/debug/ui/debug_window.h"
#include "xenia/emulator.h"
#include "xenia/kernel/xam/xam_module.h"
#include "xenia/kernel/xam/xnet_protocol.h"
#include "xenia/ui/file_picker.h"
#include "xenia/ui/window.h"
#include "xenia/ui/window_listener.h"
#include "xenia/ui/windowed_app.h"
#include "xenia/ui/windowed_app_context.h"
#include "xenia/vfs/devices/host_path_device.h"

#include "version.h"  // XE_BUILD_VERSION / XE_BUILD_COMMIT (generated)

#if XE_PLATFORM_MAC
#include "xenia/app/storage_migration_mac.h"
#include "xenia/base/system.h"
#include "xenia/ui/updater_mac.h"
#endif

// Available audio systems:
#include "xenia/apu/nop/nop_audio_system.h"
#if XE_PLATFORM_MAC
#include "xenia/apu/coreaudio/coreaudio_audio_system.h"
#endif  // XE_PLATFORM_MAC
#if XE_PLATFORM_LINUX
#include "xenia/apu/alsa/alsa_audio_system.h"
#endif  // XE_PLATFORM_LINUX
#if !XE_PLATFORM_ANDROID
#include "xenia/apu/sdl/sdl_audio_system.h"
#endif  // !XE_PLATFORM_ANDROID
#if XE_PLATFORM_WIN32
#include "xenia/apu/xaudio2/xaudio2_audio_system.h"
#endif  // XE_PLATFORM_WIN32

// Available graphics systems:
#include "xenia/gpu/command_processor.h"
#include "xenia/gpu/graphics_system.h"
#include "xenia/gpu/null/null_graphics_system.h"
#if XE_GPU_VULKAN
#include "xenia/gpu/vulkan/vulkan_graphics_system.h"
#endif  // XE_GPU_VULKAN
#if XE_PLATFORM_WIN32
#include "xenia/gpu/d3d12/d3d12_graphics_system.h"
#endif  // XE_PLATFORM_WIN32
#if XE_GPU_METAL
#include "xenia/gpu/metal/metal_graphics_system.h"
#endif  // XE_GPU_METAL

// Available input drivers:
#include "xenia/hid/keyboard/keyboard_hid.h"
#include "xenia/hid/nop/nop_hid.h"
#include "xenia/hid/scripted/scripted_hid.h"
#if !XE_PLATFORM_ANDROID
#include "xenia/hid/sdl/sdl_hid.h"
#endif  // !XE_PLATFORM_ANDROID
#if XE_PLATFORM_WIN32
#include "xenia/hid/xinput/xinput_hid.h"
#endif  // XE_PLATFORM_WIN32

#if XE_PLATFORM_WIN32
#define APU_OPTIONS "[any, nop, sdl, xaudio2]"
#define GPU_OPTIONS "[any, d3d12, vulkan, null]"
#define HID_OPTIONS "[any, nop, scripted, sdl, keyboard, xinput]"
#elif XE_PLATFORM_LINUX
#define APU_OPTIONS "[any, alsa, nop, sdl]"
#define GPU_OPTIONS "[any, vulkan, null]"
#define HID_OPTIONS "[any, nop, scripted, sdl, keyboard]"
#elif XE_PLATFORM_MAC
#define APU_OPTIONS "[any, coreaudio, nop, sdl]"
#if XE_GPU_METAL && XE_GPU_VULKAN
#define GPU_OPTIONS "[any, metal, vulkan, null]"
#elif XE_GPU_METAL
#define GPU_OPTIONS "[any, metal, null]"
#elif XE_GPU_VULKAN
#define GPU_OPTIONS "[any, vulkan, null]"
#else
#define GPU_OPTIONS "[any, null]"
#endif
#define HID_OPTIONS "[any, nop, scripted, sdl, keyboard]"
#else
#define APU_OPTIONS "[any, nop, sdl]"
#if XE_GPU_METAL && XE_GPU_VULKAN
#define GPU_OPTIONS "[any, metal, vulkan, null]"
#elif XE_GPU_METAL
#define GPU_OPTIONS "[any, metal, null]"
#elif XE_GPU_VULKAN
#define GPU_OPTIONS "[any, vulkan, null]"
#else
#define GPU_OPTIONS "[any, null]"
#endif
#define HID_OPTIONS "[any, nop, scripted, sdl, keyboard]"
#endif

DEFINE_string(apu, "any", "Audio system. Use: " APU_OPTIONS, "APU");
DEFINE_string(gpu, "any", "Graphics system. Use: " GPU_OPTIONS, "GPU");
DEFINE_string(hid, "any", "Input system. Use: " HID_OPTIONS, "HID");
DEFINE_transient_path(input_script, "",
                      "Versioned TOML input timeline used only with "
                      "--hid=scripted.",
                      "HID");
DEFINE_transient_path(
    input_live_file, "",
    "Discovery only, with --hid=scripted: a text file whose appended lines "
    "(press/stick/trigger/wait/marker) are played after the input script "
    "completes. Runs using it are never counted measurements.",
    "HID");

DEFINE_path(
    storage_root, "",
    "Root path for persistent internal data storage (config, etc.), or empty "
    "to use the path preferred for the OS, such as Application Support on "
    "macOS, or the folder next to macXenos.app (or executable directory) if "
    "portable.txt is present in it.",
    "Storage");
DEFINE_path(
    content_root, "",
    "Root path for guest content storage (saves, etc.), or empty to use the "
    "content folder under the storage root.",
    "Storage");
DEFINE_path(
    cache_root, "",
    "Root path for files used to speed up certain parts of the emulator or the "
    "game. These files may be persistent, but they can be deleted without "
    "major side effects such as progress loss. If empty, the cache folder "
    "under the storage root, or, if available, the cache directory preferred "
    "for the OS, will be used.",
    "Storage");
DEFINE_bool(
    cache_version_reset, true,
    "Delete the compiled shader caches (host cache metal/ and shaders/local/) "
    "when a different macXenos build wrote them, so an upgrade never runs "
    "shaders compiled by older code. They rebuild as games run. Turn off only "
    "when switching between builds on purpose (development).",
    "Storage");

DEFINE_path(
    install_root, "",
    "Root path for games' hard drive installs (the console's cache drives, "
    "cache0, cache1 and cache), or empty to use the storage root. Relative "
    "paths are under the storage root.",
    "Storage");

DEFINE_bool(mount_scratch, false, "Enable scratch mount", "Storage");

// mount_cache is defined in emulator.cc so the launch path can honor a
// per-title override (a game config that sets it false unmounts the cache
// devices before the title runs).
DECLARE_bool(mount_cache);

DEFINE_bool(mount_memory_unit, false, "Enable memory unit (MU) mount",
            "Storage");

DECLARE_bool(force_mount_devkit);
DECLARE_bool(headless);

DEFINE_transient_path(target, "",
                      "Specifies the target .xex or .iso to execute.",
                      "General");
// Loader data carried across a title-to-title relaunch (XamLoaderLaunchTitle
// spawns a fresh process on macOS with these on its command line, so the
// handoff does not depend on a writable working directory for
// launch_data.bin). Internal; not persisted.
DEFINE_transient_string(relaunch_module, "",
                        "Guest path of the module to boot inside the target "
                        "(from a title restart request).",
                        "General");
DEFINE_CVar(launch_flags, 0, "Launch flags from a title restart request.",
            "General", true, uint32_t);
DEFINE_transient_string(launch_data, "",
                        "Hex-encoded launch data from a title restart request.",
                        "General");
#ifndef XE_PLATFORM_WIN32
DEFINE_transient_bool(portable, false,
                      "Specifies if macXenos should run in portable mode.",
                      "General");
#else
DEFINE_transient_bool(portable, true,
                      "Specifies if macXenos should run in portable mode.",
                      "General");
#endif

DECLARE_bool(debug);
DECLARE_path(save_root);
DECLARE_string(xnet_version_mismatch);
DECLARE_int32(xnet_protocol_version_override);

DEFINE_bool(discord, true, "Enable Discord rich presence", "General");

DECLARE_int32(window_size_x);
DECLARE_int32(window_size_y);
DECLARE_string(window_guest_resolution_mode);

namespace xe {
namespace app {

namespace {
std::shared_ptr<const hid::scripted::InputScript> prepared_input_script;

#if XE_PLATFORM_MAC
// A migration that did not finish is retried on the next launch; say so, and
// that nothing was deleted, rather than leave saves looking lost.
void ReportMigrationFailures(const char* what, const MigrationReport& report,
                             const std::filesystem::path& source) {
  if (report.failures.empty()) {
    return;
  }
  std::string details;
  for (size_t i = 0; i < report.failures.size() && i < 5; ++i) {
    details += "\n- " + report.failures[i];
  }
  if (report.failures.size() > 5) {
    details += fmt::format("\n- and {} more (see the log)",
                           report.failures.size() - 5);
  }
  xe::ShowSimpleMessageBox(
      xe::SimpleMessageBoxType::Warning,
      fmt::format("macXenos could not finish moving your {}. Nothing was "
                  "deleted: what was not moved is still in {}, and macXenos "
                  "will try again the next time it starts.\n{}",
                  what, source.string(), details));
}
#endif  // XE_PLATFORM_MAC
}  // namespace

class EmulatorApp final : public xe::ui::WindowedApp {
 public:
  static std::unique_ptr<xe::ui::WindowedApp> Create(
      xe::ui::WindowedAppContext& app_context) {
    return std::unique_ptr<xe::ui::WindowedApp>(new EmulatorApp(app_context));
  }

  ~EmulatorApp();

  bool OnInitialize() override;

 protected:
  void OnDestroy() override;

 private:
  template <typename T, typename... Args>
  class Factory {
   private:
    struct Creator {
      std::string name;
      std::function<bool()> is_available;
      std::function<std::unique_ptr<T>(Args...)> instantiate;
    };

    std::vector<Creator> creators_;

   public:
    void Add(const std::string_view name, std::function<bool()> is_available,
             std::function<std::unique_ptr<T>(Args...)> instantiate) {
      creators_.push_back({std::string(name), is_available, instantiate});
    }

    void Add(const std::string_view name,
             std::function<std::unique_ptr<T>(Args...)> instantiate) {
      auto always_available = []() { return true; };
      Add(name, always_available, instantiate);
    }

    template <typename DT>
    void Add(const std::string_view name) {
      Add(name, DT::IsAvailable, [](Args... args) {
        return std::make_unique<DT>(std::forward<Args>(args)...);
      });
    }

    std::unique_ptr<T> Create(const std::string_view name, Args... args) {
      if (!name.empty() && name != "any") {
        auto it = std::find_if(
            creators_.cbegin(), creators_.cend(),
            [&name](const auto& f) { return name.compare(f.name) == 0; });
        if (it != creators_.cend() && (*it).is_available()) {
          return (*it).instantiate(std::forward<Args>(args)...);
        }
        return nullptr;
      } else {
        for (const auto& creator : creators_) {
          if (!creator.is_available()) {
            continue;
          }
          auto instance = creator.instantiate(std::forward<Args>(args)...);
          if (!instance) {
            continue;
          }
          return instance;
        }
        return nullptr;
      }
    }

    std::vector<std::unique_ptr<T>> CreateAll(const std::string_view name,
                                              Args... args) {
      std::vector<std::unique_ptr<T>> instances;

      // "Any" path
      if (name.empty() || name == "any") {
        for (const auto& creator : creators_) {
          if (!creator.is_available()) {
            continue;
          }

          // Skip xinput for "any" and use SDL
          if (creator.name.compare("xinput") == 0) {
            continue;
          }

          auto instance = creator.instantiate(std::forward<Args>(args)...);
          if (instance) {
            instances.emplace_back(std::move(instance));
          }
        }
        return instances;
      }

      // "Specified" path. Winkey is always added on windows.
      if (name != "keyboard") {
        auto it = std::find_if(
            creators_.cbegin(), creators_.cend(),
            [&name](const auto& f) { return name.compare(f.name) == 0; });

        if (it != creators_.cend() && (*it).is_available()) {
          auto instance = (*it).instantiate(std::forward<Args>(args)...);
          if (instance) {
            instances.emplace_back(std::move(instance));
          }
        }
      }

      // Always add winkey for passthrough.
      auto it = std::find_if(
          creators_.cbegin(), creators_.cend(),
          [&name](const auto& f) { return f.name.compare("keyboard") == 0; });
      if (it != creators_.cend() && (*it).is_available()) {
        auto instance = (*it).instantiate(std::forward<Args>(args)...);
        if (instance) {
          instances.emplace_back(std::move(instance));
        }
      }
      return instances;
    }
  };

  class DebugWindowClosedListener final : public xe::ui::WindowListener {
   public:
    explicit DebugWindowClosedListener(EmulatorApp& emulator_app)
        : emulator_app_(emulator_app) {}

    void OnClosing(xe::ui::UIEvent& e) override;

   private:
    EmulatorApp& emulator_app_;
  };

  explicit EmulatorApp(xe::ui::WindowedAppContext& app_context);

  static std::unique_ptr<apu::AudioSystem> CreateAudioSystem(
      cpu::Processor* processor);
  static std::unique_ptr<gpu::GraphicsSystem> CreateGraphicsSystem();
  static std::vector<std::unique_ptr<hid::InputDriver>> CreateInputDrivers(
      ui::Window* window);

  void EmulatorThread();
  void ShutdownEmulatorThreadFromUIThread();

  DebugWindowClosedListener debug_window_closed_listener_;

  std::unique_ptr<Emulator> emulator_;
  std::unique_ptr<EmulatorWindow> emulator_window_;

  // Created on demand, used by the emulator.
  std::unique_ptr<xe::debug::ui::DebugWindow> debug_window_;

  // Refreshing the emulator - placed after its dependencies.
  std::atomic<bool> emulator_thread_quit_requested_;
  std::unique_ptr<xe::threading::Event> emulator_thread_event_;
  std::thread emulator_thread_;
  bool scripted_input_startup_failed_ = false;
};

void EmulatorApp::DebugWindowClosedListener::OnClosing(xe::ui::UIEvent& e) {
  EmulatorApp* emulator_app = &emulator_app_;
  emulator_app->emulator_->processor()->set_debug_listener(nullptr);
  emulator_app->debug_window_.reset();
}

EmulatorApp::EmulatorApp(xe::ui::WindowedAppContext& app_context)
    : xe::ui::WindowedApp(app_context, "xenia", "[Path to .iso/.xex]"),
      debug_window_closed_listener_(*this) {
  AddPositionalOption("target");
}

EmulatorApp::~EmulatorApp() {
  // Should be shut down from OnDestroy if OnInitialize has ever been done, but
  // for the most safety as a running thread may be destroyed only after
  // joining.
  ShutdownEmulatorThreadFromUIThread();
}

std::unique_ptr<apu::AudioSystem> EmulatorApp::CreateAudioSystem(
    cpu::Processor* processor) {
  Factory<apu::AudioSystem, cpu::Processor*> factory;
#if XE_PLATFORM_MAC
  factory.Add<apu::coreaudio::CoreAudioSystem>("coreaudio");
#endif  // XE_PLATFORM_MAC
#if XE_PLATFORM_WIN32
  factory.Add<apu::xaudio2::XAudio2AudioSystem>("xaudio2");
#endif  // XE_PLATFORM_WIN32
#if XE_PLATFORM_LINUX
  factory.Add<apu::alsa::ALSAAudioSystem>("alsa");
#endif  // XE_PLATFORM_LINUX
#if !XE_PLATFORM_ANDROID
  factory.Add<apu::sdl::SDLAudioSystem>("sdl");
#endif  // !XE_PLATFORM_ANDROID
  factory.Add<apu::nop::NopAudioSystem>("nop");
  return factory.Create(cvars::apu, processor);
}

std::unique_ptr<gpu::GraphicsSystem> EmulatorApp::CreateGraphicsSystem() {
  // While Vulkan is supported by a large variety of operating systems (Windows,
  // GNU/Linux, Android, also via the MoltenVK translation layer on top of Metal
  // on macOS and iOS), please don't remove platform-specific GPU backends from
  // Xenia.
  //
  // Regardless of the operating system, having multiple options provides more
  // stability to users. In case of driver issues, users may try switching
  // between the available backends. For example, in June 2022, on Nvidia Ampere
  // (RTX 30xx), Xenia had synchronization issues that resulted in flickering,
  // most prominently in 4D5307E6, on Direct3D 12 - but the same issue was not
  // reproducible in the Vulkan backend, however, it used ImageSampleExplicitLod
  // with explicit gradients for cubemaps, which triggered a different driver
  // bug on Nvidia (every 1 out of 2x2 pixels receiving junk).
  //
  // Specifically on Microsoft platforms, there are a few reasons why supporting
  // Direct3D 12 is desirable rather than limiting Xenia to Vulkan only:
  // - Wider hardware support for Direct3D 12 on x86 Windows desktops.
  //   Direct3D 12 requires the minimum of Nvidia Fermi, or, with a pre-2021
  //   driver version, Intel HD Graphics 4200. Vulkan, however, is supported
  //   only starting with Nvidia Kepler and a much more recent Intel UHD
  //   Graphics generation.
  // - Wider hardware support on other kinds of Microsoft devices. The Xbox One
  //   and the Xbox Series X|S only support Direct3D as the GPU API in their UWP
  //   runtime, and only version 12 can be granted expanded resource access.
  //   Qualcomm, as of June 2022, also doesn't provide a Vulkan implementation
  //   for their Arm-based Windows devices, while Direct3D 12 is available.
  //   - Both older Intel GPUs and the Xbox One apparently, as well as earlier
  //     Windows 10 versions, also require Shader Model 5.1 DXBC shaders rather
  //     than Shader Model 6 DXIL ones, so a DXBC shader translator should be
  //     available in Xenia too, a DXIL one doesn't fully replace it.
  // - As of June 2022, AMD also refuses to implement the
  //   VK_EXT_fragment_shader_interlock Vulkan extension in their drivers, as
  //   well as its OpenGL counterpart, which is heavily utilized for accurate
  //   support of Xenos render target formats that don't have PC equivalents
  //   (8_8_8_8_GAMMA, 2_10_10_10_FLOAT, 16_16 and 16_16_16_16 with -32 to 32
  //   range, D24FS8) with correct blending. Direct3D 12, however, requires
  //   support for similar functionality (rasterizer-ordered views) on the
  //   feature level 12_1, and the AMD driver implements it on Direct3D, as well
  //   as raster order groups in their Metal driver.
  //
  // Additionally, different host GPU APIs receive feature support at different
  // paces. VK_EXT_fragment_shader_interlock first appeared in 2019, for
  // instance, while Xenia had been taking advantage of rasterizer-ordered views
  // on Direct3D 12 for over half a year at that point (they have existed in
  // Direct3D 12 since the first version).
  //
  // MoltenVK on top Metal also has its flaws and limitations. Metal, for
  // instance, as of June 2022, doesn't provide a switch for primitive restart,
  // while Vulkan does - so MoltenVK is not completely transparent to Xenia,
  // many of its issues that may be not very obvious (unlike when the Metal API
  // is used directly) should be taken into account in Xenia. Also, as of June
  // 2022, MoltenVK translates SPIR-V shaders into the C++-based Metal Shading
  // Language rather than AIR directly, which likely massively increases
  // pipeline object creation time - and Xenia translates shaders and creates
  // pipelines when they're first actually used for a draw command by the game,
  // thus it can't precompile anything that hasn't ever been encountered before
  // there's already no time to waste.
  //
  // Very old hardware (Direct3D 10 level) is also not supported by most Vulkan
  // drivers. However, in the future, Xenia may be ported to it using the
  // Direct3D 11 API with the feature level 10_1 or 10_0. OpenGL, however, had
  // been lagging behind Direct3D prior to versions 4.x, and didn't receive
  // compute shaders until a 4.2 extension (while 4.2 already corresponds
  // roughly to Direct3D 11 features) - and replacing Xenia compute shaders with
  // transform feedback / stream output is not always trivial (in particular,
  // will need to rely on GL_ARB_transform_feedback3 for skipping over memory
  // locations that shouldn't be overwritten).
  //
  // For maintainability, as much implementation code as possible should be
  // placed in `xe::gpu` and shared between the backends rather than duplicated
  // between them.
  std::string gpu_implementation_name = cvars::gpu;
  if (gpu_implementation_name == "null") {
    return std::make_unique<gpu::null::NullGraphicsSystem>();
  }
#if !XE_GPU_VULKAN && XE_GPU_METAL
  if (gpu_implementation_name == "vulkan") {
    XELOGW(
        "Vulkan backend is not included in this build; falling back to Metal.");
    gpu_implementation_name = "metal";
  }
#endif  // !XE_GPU_VULKAN && XE_GPU_METAL
  Factory<gpu::GraphicsSystem> factory;
#if XE_PLATFORM_WIN32
  factory.Add<gpu::d3d12::D3D12GraphicsSystem>("d3d12");
#endif  // XE_PLATFORM_WIN32
  // "any" takes the first backend registered, so the order here is the
  // default. The native Metal path is the product backend on every Mac
  // (Apple Silicon and Intel alike, 2026-10-04); Vulkan/MoltenVK is an opt-in
  // dev comparator (-DXENIA_GPU_VULKAN=ON).
#if XE_GPU_METAL
  factory.Add<gpu::metal::MetalGraphicsSystem>("metal");
#endif  // XE_GPU_METAL
#if XE_GPU_VULKAN
  factory.Add<gpu::vulkan::VulkanGraphicsSystem>("vulkan");
#endif  // XE_GPU_VULKAN
  std::unique_ptr<gpu::GraphicsSystem> gpu_implementation =
      factory.Create(gpu_implementation_name);
  if (!gpu_implementation) {
    xe::FatalError(
        "Unable to initialize the graphics subsystem.\n"
        "\n"
#if XE_PLATFORM_ANDROID
        "The GPU must support at least Vulkan 1.0 with the 'independentBlend' "
        "feature.\n"
        "\n"
#else
#if XE_PLATFORM_WIN32
        "For Direct3D 12, at least Windows 10 is required, and the GPU must be "
        "compatible with Direct3D 12 feature level 11_0.\n"
        "\n"
#endif  // XE_PLATFORM_WIN32
#if XE_GPU_VULKAN
        "For Vulkan, the Vulkan runtime must be installed, and the GPU must "
        "support at least Vulkan 1.0. The Vulkan runtime can be downloaded at "
        "https://vulkan.lunarg.com/sdk/home.\n"
        "\n"
#endif  // XE_GPU_VULKAN
        "Also, ensure that you have the latest driver installed for your GPU.\n"
        "\n"
#endif  // XE_PLATFORM_ANDROID
        "See https://macxenos.com for more information and the system "
        "requirements.");
  }
  return gpu_implementation;
}

std::vector<std::unique_ptr<hid::InputDriver>> EmulatorApp::CreateInputDrivers(
    ui::Window* window) {
  std::vector<std::unique_ptr<hid::InputDriver>> drivers;
  if (cvars::hid.compare("scripted") == 0) {
    auto driver = xe::hid::scripted::Create(
        window, EmulatorWindow::kZOrderHidInput, prepared_input_script,
        cvars::input_live_file);
    if (driver && XSUCCEEDED(driver->Setup())) {
      drivers.emplace_back(std::move(driver));
    } else {
      XELOGE("Scripted input preflight invariant failed; refusing fallback");
    }
  } else if (cvars::hid.compare("nop") == 0) {
    drivers.emplace_back(
        xe::hid::nop::Create(window, EmulatorWindow::kZOrderHidInput));
  } else {
    Factory<hid::InputDriver, ui::Window*, size_t> factory;
#if XE_PLATFORM_WIN32
    factory.Add("xinput", xe::hid::xinput::Create);
#endif  // XE_PLATFORM_WIN32
#if !XE_PLATFORM_ANDROID
    factory.Add("sdl", xe::hid::sdl::Create);
#endif  // !XE_PLATFORM_ANDROID
#if !XE_PLATFORM_ANDROID
    // The keyboard input driver should always be the last input driver added!
    factory.Add("keyboard", xe::hid::keyboard::Create);
#endif  // !XE_PLATFORM_ANDROID
    for (auto& driver : factory.CreateAll(cvars::hid, window,
                                          EmulatorWindow::kZOrderHidInput)) {
      if (XSUCCEEDED(driver->Setup())) {
        drivers.emplace_back(std::move(driver));
      }
    }
    if (drivers.empty()) {
      // Fallback to nop if none created.
      drivers.emplace_back(
          xe::hid::nop::Create(window, EmulatorWindow::kZOrderHidInput));
    }
  }
  return drivers;
}

bool EmulatorApp::OnInitialize() {
  Profiler::Initialize();
  Profiler::ThreadEnter("Main");

  // Figure out where internal files and content should go.
  std::filesystem::path storage_root = cvars::storage_root;
  // macOS defaults: storage in Application Support, saves in Documents. Only
  // when neither the storage folder nor portable mode was chosen.
  [[maybe_unused]] bool mac_default_folders = false;
  if (storage_root.empty()) {
    storage_root = xe::filesystem::GetExecutableFolder();
#if XE_PLATFORM_MAC
    const MacPortableStorageResolution portable =
        ResolveMacPortableStorageRoot(storage_root, cvars::portable);
    if (portable.is_portable) {
      storage_root = portable.storage_root;
      if (portable.inside_app_bundle) {
        XELOGW(
            "Portable mode is using {} inside macXenos.app; automatic updates "
            "are paused so Sparkle will not overwrite it. Move portable.txt "
            "and your portable config/data next to macXenos.app.",
            storage_root);
        xe::ui::SetMacUpdaterPortableInsideBundle(true);
      }
    } else {
      const std::filesystem::path legacy =
          xe::filesystem::GetUserFolder() / "Xenia";
      storage_root = xe::filesystem::GetMacStorageFolder();
      ReportMigrationFailures("files from the old storage folder",
                              CopyLegacyStorage(legacy, storage_root), legacy);
      mac_default_folders = true;
    }
#else
    if (!cvars::portable &&
        !std::filesystem::exists(storage_root / "portable.txt")) {
      storage_root = xe::filesystem::GetUserFolder();
#if XE_PLATFORM_ANDROID
      // TODO(Triang3l): Point to the app's external storage "files" directory.
#else
      storage_root = storage_root / "Xenia";
#endif
    }
#endif
  }
  storage_root = std::filesystem::absolute(storage_root);
  XELOGI("Storage root: {}", storage_root);

  config::SetupConfig(storage_root);

  if (cvars::hid == "scripted") {
    auto load_result = hid::scripted::LoadInputScript(cvars::input_script);
    if (!load_result) {
      XELOGE("Scripted input startup failed: {}", load_result.error);
      scripted_input_startup_failed_ = true;
      return false;
    }
    prepared_input_script = std::move(load_result.script);
    XELOGI(
        "Scripted input loaded: path='{}' xxh3_64={:016X} version={} "
        "player={} source_steps={} expanded_transitions={} nominal_ms={} "
        "expected_title_id={} name='{}'",
        xe::path_to_utf8(prepared_input_script->canonical_path()),
        prepared_input_script->content_digest(),
        prepared_input_script->version(), prepared_input_script->player(),
        prepared_input_script->source_step_count(),
        prepared_input_script->expanded_transition_count(),
        prepared_input_script->nominal_duration().count(),
        prepared_input_script->expected_title_id(),
        prepared_input_script->name());
  } else {
    prepared_input_script.reset();
  }

#if XE_ARCH_AMD64 == 1
  amd64::InitFeatureFlags();
#elif XE_ARCH_ARM64 == 1
  arm64::InitFeatureFlags();
#endif

  std::filesystem::path content_root = cvars::content_root;
  if (content_root.empty()) {
    content_root = storage_root / "content";
  } else {
    // If content root isn't an absolute path, then it should be relative to the
    // storage root.
    if (!content_root.is_absolute()) {
      content_root = storage_root / content_root;
    }
  }
  content_root = std::filesystem::absolute(content_root);
  XELOGI("Content root: {}", content_root);

  std::filesystem::path cache_root = cvars::cache_root;
  if (cache_root.empty()) {
    cache_root = storage_root / "cache_host";
    // TODO(Triang3l): Point to the app's external storage "cache" directory on
    // Android.
  } else {
    // If content root isn't an absolute path, then it should be relative to the
    // storage root.
    if (!cache_root.is_absolute()) {
      cache_root = storage_root / cache_root;
    }
  }
  cache_root = std::filesystem::absolute(cache_root);
  XELOGI("Host cache root: {}", cache_root);
  if (cvars::cache_version_reset) {
    const std::string stamp =
        HostCacheVersionStamp(XE_BUILD_VERSION, XE_BUILD_COMMIT);
    const HostCacheVersionResult result =
        ReconcileHostCacheVersion(cache_root, stamp);
    using Action = HostCacheVersionResult::Action;
    switch (result.action) {
      case Action::kCurrent:
        break;
      case Action::kStamped:
        XELOGI("Host cache: stamped for {}", stamp);
        break;
      case Action::kCleared:
        XELOGI(
            "Host cache: shader caches from {} deleted for {} ({:.1f} MiB); "
            "shaders rebuild as games run",
            result.previous_stamp.empty() ? "an unstamped build"
                                          : result.previous_stamp,
            stamp, result.bytes_removed / (1024.0 * 1024.0));
        break;
      case Action::kDeferredInUse:
        XELOGW(
            "Host cache: written by {}, but another macXenos instance is "
            "using it; kept until the next launch",
            result.previous_stamp.empty() ? "an unstamped build"
                                          : result.previous_stamp);
        break;
      case Action::kFailed:
        for (const std::string& failure : result.failures) {
          XELOGW("Host cache: {}; retrying next launch", failure);
        }
        break;
    }
  }
  // System Link between copies of macXenos: copies compare this in their
  // hello (kernel/xam/xnet_protocol.h).
  XELOGI("System Link networking protocol v{} ({}){}, version mismatch: {}",
         kernel::xam::XNetAdvertisedProtocolVersion(),
         kernel::xam::XNetLocalBuildName(),
         kernel::xam::XNetAdvertisedProtocolVersion() ==
                 kernel::xam::kXNetMacXenosProtocolVersion
             ? ""
         : !kernel::xam::XNetTitleIsolation() &&
                 cvars::xnet_protocol_version_override < 0
             ? " [--xnet_title_isolation=false: untagged, as v1]"
             : " [--xnet_protocol_version_override]",
         kernel::xam::XNetVersionPolicyName(
             kernel::xam::XNetVersionMismatchPolicy()));
  {
    bool known_policy = true;
    kernel::xam::ParseXNetVersionPolicy(cvars::xnet_version_mismatch,
                                        &known_policy);
    if (!known_policy) {
      XELOGW("xnet_version_mismatch = \"{}\" is not \"warn\" or \"refuse\"; "
             "using \"warn\"",
             cvars::xnet_version_mismatch);
    }
  }

  if (cvars::discord) {
    discord::DiscordPresence::Initialize();
    discord::DiscordPresence::NotPlaying();
  }

  // Create the emulator but don't initialize so we can setup the window.
  emulator_ =
      std::make_unique<Emulator>("", storage_root, content_root, cache_root);
#if XE_PLATFORM_MAC
  // Saves default to ~/Documents/macXenos/Saves, unless the content folder
  // was chosen too (then they stay with it, as before).
  if (mac_default_folders && cvars::content_root.empty()) {
    const std::filesystem::path save_root = xe::filesystem::GetMacSavesFolder();
    if (cvars::save_root.empty()) {
      ReportMigrationFailures(
          "saved games", MoveSavesToDefaultFolder(content_root, save_root),
          content_root);
    }
    emulator_->set_default_save_root(save_root);
  }
#endif  // XE_PLATFORM_MAC

  // Main emulator display window.
  emulator_window_ =
      EmulatorWindow::Create(emulator_.get(), app_context(),
                             cvars::window_size_x, cvars::window_size_y);
  if (!emulator_window_) {
    XELOGE("Failed to create the main emulator window");
    return false;
  }
#if XE_PLATFORM_MAC
  // Screenshots go to ~/Pictures/macXenos, not inside the app bundle.
  if (mac_default_folders) {
    emulator_window_->set_default_screenshot_folder(
        xe::filesystem::GetMacScreenshotsFolder());
  }
#endif  // XE_PLATFORM_MAC

  // Setup the emulator and run its loop in a separate thread.
  emulator_thread_quit_requested_.store(false, std::memory_order_relaxed);
  emulator_thread_event_ = xe::threading::Event::CreateAutoResetEvent(false);
  assert_not_null(emulator_thread_event_);
  emulator_thread_ = std::thread(&EmulatorApp::EmulatorThread, this);

  return true;
}

void EmulatorApp::OnDestroy() {
  if (emulator_window_) {
    emulator_window_->PrepareForQuit();
  }

  ShutdownEmulatorThreadFromUIThread();

  // CPU-perf analysis (Layer 1 Piece B): dump the guest wait profile (no-op
  // unless --guest_wait_profile) while guest threads are still registered. The
  // app exits via std::quick_exit() below, which runs no destructors, so the
  // dump must be triggered explicitly here rather than from ~Emulator().
  if (emulator_ && emulator_->kernel_state()) {
    emulator_->kernel_state()->StopAndDumpPcSampler();
    emulator_->kernel_state()->DumpGuestWaitProfile();
  }

  if (cvars::discord) {
    discord::DiscordPresence::Shutdown();
  }

  Profiler::Dump();
  // The profiler needs to shut down before the graphics context.
  Profiler::Shutdown();

  // Write all cvar overrides to the config.
  config::SaveConfig();

  // Persist the host shader/pipeline cache (notably the MoltenVK VkPipelineCache
  // warm-compile blob) before the cheap-skate exit below - std::quick_exit skips
  // destructors, so the normal shutdown that writes it never runs, and every run
  // would recompile pipelines from cold. Pause the GPU first so the cache can be
  // serialized without racing the command processor worker.
  //
  // Bounded: this is the UI thread, and the worker may be unable to answer
  // (blocked in the backend, or on this thread). Quitting must not hang on it;
  // without the pause the save is skipped rather than raced, and the
  // pipelines made since the last save are rebuilt next session.
  if (emulator_) {
    if (auto* graphics_system = emulator_->graphics_system()) {
      if (graphics_system->TryPause(std::chrono::seconds(5))) {
        if (auto* command_processor = graphics_system->command_processor()) {
          command_processor->SaveShaderStorageToDisk();
        }
      } else {
        XELOGW(
            "Quit: the GPU command thread did not pause within 5 s; exiting "
            "without saving this session's new shader storage");
      }
    }
  }

  // TODO(DrChat): Remove this code and do a proper exit.
  XELOGI("Cheap-skate exit!");

  xe::FlushLog();

  std::quick_exit(scripted_input_startup_failed_ ? EXIT_FAILURE : EXIT_SUCCESS);
}

void EmulatorApp::EmulatorThread() {
  assert_not_null(emulator_thread_event_);

  xe::threading::set_name("Emulator");
  Profiler::ThreadEnter("Emulator");

  // Setup and initialize all subsystems. If we can't do something
  // (unsupported system, memory issues, etc) this will fail early.
  X_STATUS result = emulator_->Setup(
      emulator_window_->window(), emulator_window_->imgui_drawer(), true,
      CreateAudioSystem, CreateGraphicsSystem, CreateInputDrivers);
  if (XFAILED(result)) {
    XELOGE("Failed to setup emulator: {:08X}", result);
    app_context().RequestDeferredQuit();
    return;
  }

  app_context().CallInUIThread(
      [this]() { emulator_window_->SetupGraphicsSystemPresenterPainting(); });

  const auto fs = emulator_->file_system();

  if (cvars::mount_scratch) {
    auto scratch_device = std::make_unique<xe::vfs::HostPathDevice>(
        "\\SCRATCH", emulator_->storage_root() / "scratch", false);
    if (!scratch_device->Initialize()) {
      XELOGE("Unable to scan scratch path");
    } else {
      if (!fs->RegisterDevice(std::move(scratch_device))) {
        XELOGE("Unable to register scratch path");
      } else {
        fs->RegisterSymbolicLink("scratch:", "\\SCRATCH");
      }
    }
  }

  if (cvars::mount_cache) {
    std::filesystem::path install_root = cvars::install_root;
    if (install_root.empty()) {
      install_root = emulator_->storage_root();
    } else if (!install_root.is_absolute()) {
      install_root = emulator_->storage_root() / install_root;
    }
    install_root = std::filesystem::absolute(install_root);
    // A folder on a drive that isn't attached: install to the default rather
    // than fail to mount the cache drives.
    std::error_code install_root_error;
    std::filesystem::create_directories(install_root, install_root_error);
    if (install_root_error) {
      XELOGW("Game install root {} is unavailable ({}); using {}",
             install_root, install_root_error.message(),
             emulator_->storage_root());
      install_root = emulator_->storage_root();
    }
    XELOGI("Game install root: {}", install_root);

    auto cache0_device = std::make_unique<xe::vfs::HostPathDevice>(
        "\\CACHE0", install_root / "cache0", false);
    if (!cache0_device->Initialize()) {
      XELOGE("Unable to scan cache0 path");
    } else {
      if (!fs->RegisterDevice(std::move(cache0_device))) {
        XELOGE("Unable to register cache0 path");
      } else {
        fs->RegisterSymbolicLink("cache0:", "\\CACHE0");
      }
    }

    auto cache1_device = std::make_unique<xe::vfs::HostPathDevice>(
        "\\CACHE1", install_root / "cache1", false);
    if (!cache1_device->Initialize()) {
      XELOGE("Unable to scan cache1 path");
    } else {
      if (!fs->RegisterDevice(std::move(cache1_device))) {
        XELOGE("Unable to register cache1 path");
      } else {
        fs->RegisterSymbolicLink("cache1:", "\\CACHE1");
      }
    }

    // Some (older?) games try accessing cache:\ too
    // NOTE: this must be registered _after_ the cache0/cache1 devices, due to
    // substring/start_with logic inside VirtualFileSystem::ResolvePath, else
    // accesses to those devices will go here instead
    auto cache_device = std::make_unique<xe::vfs::HostPathDevice>(
        "\\CACHE", install_root / "cache", false);
    if (!cache_device->Initialize()) {
      XELOGE("Unable to scan cache path");
    } else {
      if (!fs->RegisterDevice(std::move(cache_device))) {
        XELOGE("Unable to register cache path");
      } else {
        fs->RegisterSymbolicLink("cache:", "\\CACHE");
      }
    }
  }

  if (cvars::force_mount_devkit) {
    auto devkit_device =
        std::make_unique<xe::vfs::HostPathDevice>("\\DEVKIT", "devkit", false);

    if (!devkit_device->Initialize()) {
      XELOGE("Unable to scan devkit path");
    }

    if (!fs->RegisterDevice(std::move(devkit_device))) {
      XELOGE("Unable to register devkit path");
    }

    fs->RegisterSymbolicLink("DEVKIT:", "\\DEVKIT");
    fs->RegisterSymbolicLink("e:", "\\DEVKIT");
  }

  if (cvars::mount_memory_unit) {
    auto mu_device =
        std::make_unique<xe::vfs::HostPathDevice>("\\MU", "MU", false);

    if (!mu_device->Initialize()) {
      XELOGE("Unable to scan MU path");
    }

    if (!fs->RegisterDevice(std::move(mu_device))) {
      XELOGE("Unable to register MU path");
    }

    fs->RegisterSymbolicLink("MU:", "\\MU");
  }

  // Set a debug handler.
  // This will respond to debugging requests so we can open the debug UI.
  if (cvars::debug) {
    emulator_->processor()->set_debug_listener_request_handler(
        [this](xe::cpu::Processor* processor) {
          if (debug_window_) {
            return debug_window_.get();
          }
          app_context().CallInUIThreadSynchronous([this]() {
            debug_window_ = xe::debug::ui::DebugWindow::Create(emulator_.get(),
                                                               app_context());
            debug_window_->window()->AddListener(
                &debug_window_closed_listener_);
          });
          // If failed to enqueue the UI thread call, this will just be null.
          return debug_window_.get();
        });
  }

  emulator_->on_launch.AddListener([&](auto title_id, const auto& game_title) {
    if (cvars::discord) {
      discord::DiscordPresence::PlayingTitle(
          game_title.empty() ? "Unknown Title" : std::string(game_title));
    }
    app_context().CallInUIThread([this]() {
      emulator_window_->UpdateTitle();
      emulator_window_->UpdateKeepAwake();
      // Size the host window to the guest resolution now that a title is loaded
      // and the guest video mode is known (per window_guest_resolution_mode).
      // Must run on the UI thread (window/AppKit access).
      ui::GuestResolutionWindowMode mode = ui::ParseGuestResolutionWindowMode(
          cvars::window_guest_resolution_mode);
      ui::Window* window =
          emulator_window_ ? emulator_window_->window() : nullptr;
      gpu::GraphicsSystem* graphics_system = emulator_->graphics_system();
      if (mode != ui::GuestResolutionWindowMode::kOff && window &&
          graphics_system) {
        auto [guest_width, guest_height] = graphics_system->GetResolution();
        if (guest_width && guest_height) {
          uint32_t logical_width = guest_width;
          uint32_t logical_height = guest_height;
          if (mode == ui::GuestResolutionWindowMode::kActual) {
            // Request the logical size whose physical/backing size equals the
            // guest resolution at the current DPI (true 1:1 mapping).
            logical_width = window->SizeToLogical(guest_width);
            logical_height = window->SizeToLogical(guest_height);
          }
          XELOGI(
              "Guest-resolution window sizing: mode={}, guest={}x{}, "
              "requesting logical {}x{} (dpi {})",
              cvars::window_guest_resolution_mode, guest_width, guest_height,
              logical_width, logical_height, window->GetDpi());
          window->SetDesiredLogicalSize(logical_width, logical_height);
        }
      }
    });
    emulator_thread_event_->Set();
  });

  emulator_->on_shader_storage_initialization.AddListener(
      [this](bool initializing) {
        app_context().CallInUIThread([this, initializing]() {
          emulator_window_->SetInitializingShaderStorage(initializing);
        });
      });

  emulator_->on_slow_disk.AddListener(
      [this](double mb_per_sec, const std::string& storage_location) {
        if (cvars::headless || !emulator_window_) {
          return;
        }
        app_context().CallInUIThread([this, mb_per_sec, storage_location]() {
          if (emulator_window_) {
            emulator_window_->ShowSlowDiskNotification(mb_per_sec,
                                                       storage_location);
          }
        });
      });

  emulator_->on_patch_apply.AddListener([this]() {
    app_context().CallInUIThread([this]() { emulator_window_->UpdateTitle(); });
  });

  emulator_->on_terminate.AddListener([this]() {
    if (cvars::discord) {
      discord::DiscordPresence::NotPlaying();
    }
    // Title stopped - refresh lifecycle menu enable-state on the UI thread
    // (Stop greys out; Reboot/Full Reboot stay enabled via remembered media).
    app_context().CallInUIThread([this]() {
      if (emulator_window_) {
        emulator_window_->UpdateLifecycleMenuState();
      }
    });
  });

  // A title that exits on its own (not via Stop) lands in the same stopped
  // state; keep the menu in sync.
  emulator_->on_exit.AddListener([this]() {
    app_context().CallInUIThread([this]() {
      if (emulator_window_) {
        emulator_window_->UpdateLifecycleMenuState();
      }
    });
  });

  // Enable emulator input now that the emulator is properly loaded.
  app_context().CallInUIThread(
      [this]() { emulator_window_->OnEmulatorInitialized(); });

  // Grab path from the flag or unnamed argument.
  std::filesystem::path path;
  if (!cvars::target.empty()) {
    path = cvars::target;
  }

  // Saved loader data (XamLoaderLaunchTitle from a previous run) is consumed
  // here and only honored when it targets the same title as the command line,
  // or when no target was given. Otherwise a stale launch_data.bin left in the
  // working directory by one title would hijack every later launch of any
  // other title (2026-09-18: Call of Duty 4 re-saves it on each boot).
  std::filesystem::path relaunch_path;
  auto xam = emulator_->kernel_state()->GetKernelModule<kernel::xam::XamModule>(
      "xam.xex");
  if (xam) {
    xam->LoadLoaderData();
    auto& loader_data = xam->loader_data();
    if (loader_data.launch_data_present) {
      const std::filesystem::path host_path = loader_data.host_path;
      bool same_title = path.empty();
      if (!same_title) {
        std::error_code ec;
        auto a = std::filesystem::weakly_canonical(
            std::filesystem::absolute(path), ec);
        auto b = std::filesystem::weakly_canonical(
            std::filesystem::absolute(host_path), ec);
        same_title = a == b || (a.extension() == ".xex" &&
                                b.extension() == ".xex" &&
                                a.parent_path() == b.parent_path());
      }
      if (same_title) {
        relaunch_path = host_path;
      } else {
        XELOGW(
            "Ignoring saved loader data for '{}' (launch path '{}'): command "
            "line targets '{}'",
            xe::path_to_utf8(host_path), loader_data.launch_path,
            xe::path_to_utf8(path));
        loader_data.launch_data_present = false;
        loader_data.host_path.clear();
        loader_data.launch_path.clear();
        loader_data.launch_flags = 0;
        loader_data.launch_data.clear();
      }
    }
  }

  if (!relaunch_path.empty()) {
    path = relaunch_path;
  }

  // Loader data passed on the command line by a title-to-title relaunch wins
  // over (and does not need) launch_data.bin. Set before LaunchPath: the title
  // may query XamLoaderGetLaunchData during early init.
  if (xam && (!cvars::relaunch_module.empty() || cvars::launch_flags != 0 ||
              !cvars::launch_data.empty())) {
    auto& loader_data = xam->loader_data();
    loader_data.launch_data_present = true;
    loader_data.launch_path = cvars::relaunch_module;
    loader_data.launch_flags = cvars::launch_flags;
    loader_data.launch_data.clear();
    const std::string& hex = cvars::launch_data;
    for (size_t i = 0; i + 1 < hex.size(); i += 2) {
      loader_data.launch_data.push_back(
          uint8_t(std::stoul(hex.substr(i, 2), nullptr, 16)));
    }
    XELOGI(
        "Title relaunch: relaunch_module='{}' launch_flags={:#x} launch_data={} "
        "bytes",
        loader_data.launch_path, loader_data.launch_flags,
        loader_data.launch_data.size());
  }

  if (!path.empty()) {
    // Normalize the path and make absolute.
    auto abs_path = std::filesystem::absolute(path);

    result = app_context().CallInUIThread(
        [this, abs_path]() { return emulator_window_->RunTitle(abs_path); });
    if (XFAILED(result)) {
      xe::FatalError(fmt::format("Failed to launch target: {:08X}", result));
      app_context().RequestDeferredQuit();
      return;
    }
  } else {
    // No game to start: open on the dashboard (Preferences > Home).
    app_context().CallInUIThread(
        [this]() { emulator_window_->ShowStartScreen(); });
  }

  // Now, we're going to use this thread to drive events related to emulation.
  while (!emulator_thread_quit_requested_.load(std::memory_order_relaxed)) {
    xe::threading::Wait(emulator_thread_event_.get(), false);
    emulator_->WaitUntilExit();
  }
}

void EmulatorApp::ShutdownEmulatorThreadFromUIThread() {
  // TODO(Triang3l): Proper shutdown of the emulator (relying on std::quick_exit
  // for now) - currently WaitUntilExit loops forever otherwise (plus possibly
  // lots of other things not shutting down correctly now). Some parts of the
  // code call the regular std::exit, which seems to be calling destructors (at
  // least on Linux), so the entire join is currently commented out.
#if 0
  // Same thread as the one created it, to make sure there's zero possibility of
  // a race with the creation of the emulator thread.
  assert_true(app_context().IsInUIThread());
  emulator_thread_quit_requested_.store(true, std::memory_order_relaxed);
  if (!emulator_thread_.joinable()) {
    return;
  }
  emulator_thread_event_->Set();
  emulator_thread_.join();
#endif
}

}  // namespace app
}  // namespace xe

XE_DEFINE_WINDOWED_APP(xenia, xe::app::EmulatorApp::Create);
