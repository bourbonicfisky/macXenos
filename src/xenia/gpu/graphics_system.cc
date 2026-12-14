/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2022 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/gpu/frame_pacing_census.h"
#include "xenia/gpu/graphics_system.h"

#include <algorithm>
#include <chrono>
#include <cstdlib>

#include "xenia/base/byte_stream.h"
#include "xenia/base/clock.h"
#include "xenia/base/logging.h"
#include "xenia/base/math.h"
#include "xenia/base/profiling.h"
#include "xenia/base/threading.h"
#include "xenia/config.h"
#include "xenia/gpu/command_processor.h"
#include "xenia/gpu/gpu_flags.h"
#include "xenia/kernel/kernel_state.h"
#include "xenia/ui/graphics_provider.h"
#include "xenia/ui/window.h"
#include "xenia/ui/windowed_app_context.h"

DEFINE_uint32(custom_internal_display_resolution_x, 0,
              "Custom width. See internal_display_resolution. Range 1-1920.",
              "Video");
DEFINE_uint32(custom_internal_display_resolution_y, 0,
              "Custom height. See internal_display_resolution. Range 1-1080.\n",
              "Video");

DEFINE_bool(
    store_shaders, true,
    "Store shaders persistently and load them when loading games to avoid "
    "runtime spikes and freezes when playing the game not for the first time.",
    "GPU");

namespace xe {
namespace gpu {

// Nvidia Optimus/AMD PowerXpress support.
// These exports force the process to trigger the discrete GPU in multi-GPU
// systems.
// https://developer.download.nvidia.com/devzone/devcenter/gamegraphics/files/OptimusRenderingPolicies.pdf
// https://stackoverflow.com/questions/17458803/amd-equivalent-to-nvoptimusenablement
#if XE_PLATFORM_WIN32
extern "C" {
__declspec(dllexport) uint32_t NvOptimusEnablement = 0x00000001;
__declspec(dllexport) uint32_t AmdPowerXpressRequestHighPerformance = 1;
}  // extern "C"
#endif  // XE_PLATFORM_WIN32

GraphicsSystem::GraphicsSystem() : frame_limiter_worker_running_(false) {
  register_file_ = reinterpret_cast<RegisterFile*>(memory::AllocFixed(
      nullptr, sizeof(RegisterFile), memory::AllocationType::kReserveCommit,
      memory::PageAccess::kReadWrite));
}

GraphicsSystem::~GraphicsSystem() = default;

X_STATUS GraphicsSystem::Setup(cpu::Processor* processor,
                               kernel::KernelState* kernel_state,
                               ui::WindowedAppContext* app_context,
                               bool with_presentation) {
  memory_ = processor->memory();
  processor_ = processor;
  kernel_state_ = kernel_state;
  app_context_ = app_context;

  scaled_aspect_x_ = 16;
  scaled_aspect_y_ = 9;

  if (provider_) {
    // Safe if either the UI thread call or the presenter creation fails.
    if (app_context_) {
      if (with_presentation) {
        app_context_->CallInUIThreadSynchronous([this]() {
          presenter_ = provider_->CreatePresenter(
              [this](bool is_responsible, bool statically_from_ui_thread) {
                OnHostGpuLossFromAnyThread(is_responsible);
              });
        });
      }
    } else {
      // Needed for offscreen use even without presentation, such as
      // capturing the guest output image in trace-dump.
      presenter_ = provider_->CreatePresenter(
          [this](bool is_responsible, bool statically_from_ui_thread) {
            OnHostGpuLossFromAnyThread(is_responsible);
          });
    }
  }

  // Create command processor. This will spin up a thread to process all
  // incoming ringbuffer packets.
  command_processor_ = CreateCommandProcessor();
  if (!command_processor_->Initialize()) {
    XELOGE("Unable to initialize command processor");
    return X_STATUS_UNSUCCESSFUL;
  }

  // Let the processor know we want register access callbacks.
  memory_->AddVirtualMappedRange(
      0x7FC80000, 0xFFFF0000, 0x0000FFFF, this,
      reinterpret_cast<cpu::MMIOReadCallback>(ReadRegisterThunk),
      reinterpret_cast<cpu::MMIOWriteCallback>(WriteRegisterThunk));

  // Frame limiter thread.
  frame_limiter_worker_running_ = true;
  frame_limiter_worker_thread_ =
      kernel::object_ref<kernel::XHostThread>(new kernel::XHostThread(
          kernel_state_, 128 * 1024, 0,
          [this]() {
            uint64_t normalized_framerate_limit =
                std::max<uint64_t>(0, cvars::framerate_limit);

            // If VSYNC is enabled, but frames are not limited,
            // lock framerate at default value of 60
            if (normalized_framerate_limit == 0 && cvars::vsync) {
              normalized_framerate_limit = 60;
            }

            const double vsync_duration_d =
                cvars::vsync
                    ? std::max<double>(5.0,
                                       1000.0 / static_cast<double>(
                                                    normalized_framerate_limit))
                    : 1.0;
            uint64_t last_frame_time = Clock::QueryGuestTickCount();
            // Guest tick of the next vblank (Linux/macOS deadline pacing).
            uint64_t next_vblank_time = 0;
    // Sleep for 90% of the vblank duration on Windows, spin for 10%
    // Linux uses full sleep duration due to scheduler quantum issues
#if XE_PLATFORM_WIN32
            constexpr double duration_scalar = 0.90;
#endif
#if XE_PLATFORM_LINUX
            constexpr double duration_scalar = 1.0;
#endif

            while (frame_limiter_worker_running_) {
              // If there is no title running then there is no need for guest
              // frame limiter thread.
              if (!kernel_state_->is_title_open()) {
                xe::threading::Sleep(std::chrono::milliseconds(100));
                continue;
              }

              register_file()->values[XE_GPU_REG_D1MODE_V_COUNTER] +=
                  GetResolution().second;

#if XE_PLATFORM_WIN32
              if (cvars::vsync) {
                const uint64_t current_time = Clock::QueryGuestTickCount();
                const uint64_t tick_freq = Clock::guest_tick_frequency();
                const uint64_t time_delta = current_time - last_frame_time;
                const double elapsed_d =
                    static_cast<double>(time_delta) /
                    (static_cast<double>(tick_freq) / 1000.0);
                if (elapsed_d >= vsync_duration_d) {
                  last_frame_time = current_time;

                  MarkVblank();
                  const uint64_t estimated_nanoseconds = static_cast<uint64_t>(
                      (vsync_duration_d * 1000000.0) *
                      duration_scalar);  // 1000 microseconds = 1 ms

                  threading::NanoSleep(estimated_nanoseconds);
                }
              }

              if (!cvars::vsync) {
                MarkVblank();
                if (normalized_framerate_limit > 0) {
                  // framerate_limit is over 0, vsync disabled
                  //  - No VSYNC + limited frames defined by user
                  uint64_t framerate_limited_sleep_time =
                      1000000000 / normalized_framerate_limit;
                  xe::threading::NanoSleep(framerate_limited_sleep_time);
                } else {
                  // framerate_limit is 0, vsync disabled
                  //  - No VSYNC + unlimited frames
                  xe::threading::Sleep(std::chrono::milliseconds(1));
                }
              }
#endif
#if XE_PLATFORM_LINUX || XE_PLATFORM_MAC
              // Linux/macOS: pace against a guest-tick deadline. macOS
              // (XE_PLATFORM_MAC) is its own platform branch and is NOT
              // XE_PLATFORM_LINUX, so without this it would fall through the
              // whole loop with no MarkVblank() and no sleep — a sleepless spin
              // that also never delivers a vblank to the guest (black screen).
              //
              // A flat period sleep per iteration stretches every period by the
              // wake-up latency and the interrupt dispatch (60 Hz measured as
              // 56.6 Hz idle and 52-54 Hz with the cores busy on an M4). Sleeping
              // to the deadline lets a late wake-up shorten the next sleep
              // instead; falling more than two periods behind restarts the
              // schedule rather than bursting vblanks to catch up.
              // XE_VBLANK_FLAT_SLEEP=1 restores the flat sleep (exact rollback).
              static const bool flat_sleep =
                  std::getenv("XE_VBLANK_FLAT_SLEEP") != nullptr;
              if (flat_sleep) {
                MarkVblank();
                if (cvars::vsync || normalized_framerate_limit > 0) {
                  uint64_t sleep_duration_ns =
                      static_cast<uint64_t>(vsync_duration_d * 1000000.0);
                  if (!cvars::vsync && normalized_framerate_limit > 0) {
                    sleep_duration_ns =
                        1000000000 / normalized_framerate_limit;
                  }
                  threading::NanoSleep(sleep_duration_ns);
                } else {
                  xe::threading::Sleep(std::chrono::milliseconds(1));
                }
              } else if (cvars::vsync || normalized_framerate_limit > 0) {
                double period_ms = vsync_duration_d;
                if (!cvars::vsync && normalized_framerate_limit > 0) {
                  period_ms = 1000.0 / double(normalized_framerate_limit);
                }
                const uint64_t tick_freq = Clock::guest_tick_frequency();
                const uint64_t period_ticks = std::max<uint64_t>(
                    1, uint64_t(double(tick_freq) * period_ms / 1000.0));
                if (!next_vblank_time) {
                  next_vblank_time = Clock::QueryGuestTickCount() + period_ticks;
                }
                const uint64_t now = Clock::QueryGuestTickCount();
                if (now < next_vblank_time) {
                  threading::NanoSleep(int64_t(
                      double(next_vblank_time - now) * 1000000000.0 /
                      (double(tick_freq) * Clock::guest_time_scalar())));
                }
                MarkVblank();
                next_vblank_time += period_ticks;
                const uint64_t after = Clock::QueryGuestTickCount();
                if (after > next_vblank_time + 2 * period_ticks) {
                  next_vblank_time = after + period_ticks;
                }
              } else {
                MarkVblank();
                xe::threading::Sleep(std::chrono::milliseconds(1));
              }
#endif
            }
            return 0;
          },
          kernel_state->GetIdleProcess()));
  // As we run vblank interrupts the debugger must be able to suspend us.
  frame_limiter_worker_thread_->set_can_debugger_suspend(true);
  frame_limiter_worker_thread_->set_name("GPU Frame limiter");
  frame_limiter_worker_thread_->Create();
  frame_limiter_worker_thread_->thread()->set_priority(
      threading::ThreadPriority::kLowest);
  if (cvars::trace_gpu_stream) {
    BeginTracing();
  }

  return X_STATUS_SUCCESS;
}

void GraphicsSystem::Shutdown() {
  if (command_processor_) {
    command_processor_->Shutdown();
    command_processor_.reset();
  }

  if (frame_limiter_worker_thread_) {
    frame_limiter_worker_running_ = false;
    frame_limiter_worker_thread_->Wait(0, 0, 0, nullptr);
    frame_limiter_worker_thread_.reset();
  }

  if (presenter_) {
    if (app_context_) {
      app_context_->CallInUIThreadSynchronous([this]() { presenter_.reset(); });
    }
    // If there's no app context (thus the presenter is owned by the thread that
    // initialized the GraphicsSystem) or can't be queueing UI thread calls
    // anymore, shutdown anyway.
    presenter_.reset();
  }

  provider_.reset();
}

void GraphicsSystem::OnHostGpuLossFromAnyThread(
    [[maybe_unused]] bool is_responsible) {
  // TODO(Triang3l): Somehow gain exclusive ownership of the Provider (may be
  // used by the command processor, the presenter, and possibly anything else,
  // it's considered free-threaded, except for lifetime management which will be
  // involved in this case) and reset it so a new host GPU API device is
  // created. Then ask the command processor to reset itself in its thread, and
  // ask the UI thread to reset the Presenter (the UI thread manages its
  // lifetime - but if there's no WindowedAppContext, either don't reset it as
  // in this case there's no user who needs uninterrupted gameplay, or somehow
  // protect it with a mutex so any thread can be considered a UI thread and
  // reset).
  if (host_gpu_loss_reported_.test_and_set(std::memory_order_relaxed)) {
    return;
  }

  config::SaveConfig();

  xe::FatalError("Graphics device lost (probably due to an internal error)");
}

uint32_t GraphicsSystem::ReadRegisterThunk(void* ppc_context,
                                           GraphicsSystem* gs, uint32_t addr) {
  return gs->ReadRegister(addr);
}

void GraphicsSystem::WriteRegisterThunk(void* ppc_context, GraphicsSystem* gs,
                                        uint32_t addr, uint32_t value) {
  gs->WriteRegister(addr, value);
}

uint32_t GraphicsSystem::ReadRegister(uint32_t addr) {
  uint32_t r = (addr & 0xFFFF) / 4;

  switch (r) {
    case 0x0F00:  // RB_EDRAM_TIMING
      return 0x08100748;
    case 0x0F01:  // RB_BC_CONTROL
      return 0x0000200E;
    case 0x0F2D:  // RB_HSIO_INTERFACE_ALIGNER_VALUE
      return 0x00BBBBBB;
    case 0x194C:  // D1MODE_V_COUNTER
      return ReadScanlineCounter();
    case 0x1951:  // interrupt status
      return 1;   // vblank
    case 0x1961:  // AVIVO_D1MODE_VIEWPORT_SIZE
                  // Screen res - 1280x720
                  // maximum [width(0x0FFF), height(0x0FFF)]
      return 0x050002D0;
    default:
      if (!register_file()->IsValidRegister(r)) {
        XELOGE("GPU: Read from unknown register ({:04X})", r);
      }
  }

  assert_true(r < RegisterFile::kRegisterCount);
  return register_file()->values[r];
}

void GraphicsSystem::WriteRegister(uint32_t addr, uint32_t value) {
  uint32_t r = (addr & 0xFFFF) / 4;

  switch (r) {
    case 0x01C5:  // CP_RB_WPTR
      command_processor_->UpdateWritePointer(value);
      break;
    case 0x0F01:  // RB_BC_CONTROL
      break;
    case 0x0F2D:  // RB_HSIO_INTERFACE_ALIGNER_VALUE
      break;
    case 0x1844:  // AVIVO_D1GRPH_PRIMARY_SURFACE_ADDRESS
      break;
    default:
      XELOGW("Unknown GPU register {:04X} write: {:08X}", r, value);
      break;
  }

  assert_true(r < RegisterFile::kRegisterCount);
  this->register_file()->values[r] = value;
}

void GraphicsSystem::InitializeRingBuffer(uint32_t ptr, uint32_t size_log2) {
  command_processor_->InitializeRingBuffer(ptr, size_log2);
}

void GraphicsSystem::EnableReadPointerWriteBack(uint32_t ptr,
                                                uint32_t block_size_log2) {
  command_processor_->EnableReadPointerWriteBack(ptr, block_size_log2);
}

void GraphicsSystem::SetInterruptCallback(uint32_t callback,
                                          uint32_t user_data) {
  interrupt_callback_ = callback;
  interrupt_callback_data_ = user_data;
  XELOGGPU("SetInterruptCallback({:08X}, {:08X})", callback, user_data);
}

void GraphicsSystem::DispatchInterruptCallback(uint32_t source, uint32_t cpu) {
  kernel_state()->EmulateCPInterruptDPC(interrupt_callback_,
                                        interrupt_callback_data_, source, cpu);
}

void GraphicsSystem::PaceUncappedSwap() {
  if (!cvars::limit_uncapped_games) {
    last_swap_vblank_ = UINT64_MAX;
    next_uncapped_swap_ns_ = 0;
    return;
  }
  const uint32_t fps =
      std::clamp<uint32_t>(cvars::uncapped_games_fps, 30, 1000);
  // Name the pacing in force once per change (the setting can change live).
  static std::atomic<uint32_t> s_logged_fps{0};
  if (s_logged_fps.exchange(fps) != fps) {
    XELOGI("PaceUncappedSwap: holding uncapped games to {} FPS ({})", fps,
           fps == 60 ? "one swap per guest vblank" : "host clock deadline");
  }
  if (fps != 60) {
    // Host-time pacing for high refresh displays. Sleeping to a deadline
    // carried forward (rather than a flat 1/fps after each swap) keeps a late
    // wake-up from lowering the rate; a game running below the cap is always
    // past its deadline, so it is never held, and falling more than two
    // periods behind restarts the schedule instead of letting the next frames
    // through unpaced to catch up.
    last_swap_vblank_ = UINT64_MAX;
    const int64_t period_ns = 1000000000LL / fps;
    const int64_t now = std::chrono::duration_cast<std::chrono::nanoseconds>(
                            std::chrono::steady_clock::now().time_since_epoch())
                            .count();
    if (!next_uncapped_swap_ns_ || now - next_uncapped_swap_ns_ > 2 * period_ns) {
      next_uncapped_swap_ns_ = now + period_ns;
      return;
    }
    if (now < next_uncapped_swap_ns_) {
      xe::threading::NanoSleep(next_uncapped_swap_ns_ - now);
    }
    next_uncapped_swap_ns_ += period_ns;
    return;
  }
  next_uncapped_swap_ns_ = 0;
  // Bounded so a stopped vblank source (paused, shutting down) can't hold the
  // guest: the longest legitimate wait is one 60 Hz period.
  const uint64_t last = last_swap_vblank_;
  for (int i = 0; i < 200 && vblank_count() == last; ++i) {
    xe::threading::Sleep(std::chrono::microseconds(250));
  }
  last_swap_vblank_ = vblank_count();
}

uint32_t GraphicsSystem::ReadScanlineCounter() {
  // The frame limiter adds the display height to the register once per
  // iteration. Upstream's Windows limiter spins, so that walks the counter
  // through effectively arbitrary lines; the deadline-paced macOS/Linux
  // limiter adds it once per vblank, so a reader masking it to the 14-bit
  // line field sees one fixed line per frame and an active-display line
  // (below the 720 that D1MODE_VIEWPORT_SIZE reports) on only 45 of every
  // 1024 vblanks. WALL-E's movie presenter (guest 82120520) waits for a
  // vblank, the end of it, then the next one through its GetRasterStatus
  // (guest 820C0110: InVBlank = line >= viewport height), so it advanced
  // every ~23rd vblank: the videos played at 2.6 fps (60 * 45 / 1024).
  // Report the line the 720p scanout (750 lines, 720 active) is on: the
  // vblank region starts at the vblank interrupt, the active lines follow
  // until the next one. scanline_counter_from_time = false (per title:
  // Mafia II's built-in config keeps its uncapped frame rate that way) or
  // XE_GPU_VCOUNTER_ACCUMULATE=1 restores the accumulated register value
  // (exact rollback).
  static const bool accumulate_env = [] {
    const char* v = std::getenv("XE_GPU_VCOUNTER_ACCUMULATE");
    return v && !(v[0] == '0' && !v[1]);
  }();
  const int64_t last = last_vblank_host_ns_.load(std::memory_order_acquire);
  if (accumulate_env || !cvars::scanline_counter_from_time || !last) {
    uint32_t counter = register_file()->values[XE_GPU_REG_D1MODE_V_COUNTER];
    // The accumulated value's 14-bit line field wraps every 16384 / 720
    // vblanks, and for that one vblank it is a visible line (below 720).
    // Mafia II's limiter, otherwise never waiting on this counter, then
    // waits two vblanks: one 33 ms frame every ~380 ms, which also left a
    // 120 fps cap reading 112. scanline_counter_stay_in_vblank reports that
    // step one frame height further on, in the vblank range like the rest.
    if (cvars::scanline_counter_stay_in_vblank && !accumulate_env &&
        !cvars::scanline_counter_from_time && (counter & 0x3FFF) < 720) {
      counter += 720;
    }
    return counter;
  }
  // Matches the 720 lines the D1MODE_VIEWPORT_SIZE read reports.
  constexpr int64_t kActiveLines = 720;
  constexpr int64_t kTotalLines = 750;
  constexpr int64_t kDefaultIntervalNs = 1000000000 / 60;
  int64_t interval = vblank_interval_host_ns_.load(std::memory_order_relaxed);
  if (interval < 1000000 || interval > 100000000) {
    interval = kDefaultIntervalNs;
  }
  // A late vblank holds the last active line until it arrives, so every
  // vblank still shows the guest a rising edge.
  const int64_t elapsed =
      std::clamp<int64_t>(FramePacingNowNs() - last, 0, interval - 1);
  return uint32_t((kActiveLines + elapsed * kTotalLines / interval) %
                  kTotalLines);
}

void GraphicsSystem::MarkVblank() {
  SCOPE_profile_cpu_f("gpu");

  {
    const int64_t now = FramePacingNowNs();
    const int64_t previous =
        last_vblank_host_ns_.exchange(now, std::memory_order_acq_rel);
    if (previous) {
      vblank_interval_host_ns_.store(now - previous,
                                     std::memory_order_relaxed);
    }
  }

  // Null page census: an access opened the page; close it for the next one.
  memory_->RearmNullPage();

  // Increment vblank counter (so the game sees us making progress).
  command_processor_->increment_counter();
  vblank_count_.fetch_add(1, std::memory_order_release);
  if (FramePacingCensusEnabled()) {
    FramePacingClock& clock = GetFramePacingClock();
    clock.last_vblank_ns.store(FramePacingNowNs(), std::memory_order_relaxed);
    clock.vblank_index.fetch_add(1, std::memory_order_release);
  }

  // The delivered rate is what guest pacing actually sees; log it so limiter
  // drift is measurable in any run without a title being frame-capped.
  {
    static uint32_t vblank_count = 0;
    static auto window_start = std::chrono::steady_clock::now();
    if (++vblank_count % 1024 == 0) {
      auto now = std::chrono::steady_clock::now();
      double seconds =
          std::chrono::duration<double>(now - window_start).count();
      window_start = now;
      XELOGI("GuestVblank: {:.2f} Hz over the last 1024 vblanks",
             1024.0 / std::max(seconds, 1e-6));
    }
  }

  // TODO(benvanik): we shouldn't need to do the dispatch here, but there's
  //     something wrong and the CP will block waiting for code that
  //     needs to be run in the interrupt.
  DispatchInterruptCallback(0, 2);
}

void GraphicsSystem::ClearCaches() {
  command_processor_->CallInThread(
      [&]() { command_processor_->ClearCaches(); });
}

void GraphicsSystem::OnGameConfigLoaded() {
  if (!command_processor_) {
    return;
  }
  if (command_processor_->is_paused()) {
    command_processor_->OnGameConfigLoaded();
    return;
  }
  xe::threading::Fence fence;
  command_processor_->CallInThread([this, &fence]() {
    command_processor_->OnGameConfigLoaded();
    fence.Signal();
  });
  fence.Wait();
}

void GraphicsSystem::InitializeShaderStorage(
    const std::filesystem::path& cache_root, uint32_t title_id, bool blocking,
    std::function<void()> completion_callback) {
  if (!cvars::store_shaders) {
    if (completion_callback) {
      completion_callback();
    }
    return;
  }
  if (blocking) {
    if (command_processor_->is_paused()) {
      // Safe to run on any thread while the command processor is paused, no
      // race condition.
      command_processor_->InitializeShaderStorage(
          cache_root, title_id, true, std::move(completion_callback));
    } else {
      xe::threading::Fence fence;
      command_processor_->CallInThread(
          [this, cache_root, title_id, &fence,
           completion_callback = std::move(completion_callback)]() mutable {
            command_processor_->InitializeShaderStorage(
                cache_root, title_id, true, std::move(completion_callback));
            fence.Signal();
          });
      fence.Wait();
    }
  } else {
    command_processor_->CallInThread(
        [this, cache_root, title_id,
         completion_callback = std::move(completion_callback)]() mutable {
          command_processor_->InitializeShaderStorage(
              cache_root, title_id, false, std::move(completion_callback));
        });
  }
}

void GraphicsSystem::RequestFrameTrace() {
  command_processor_->RequestFrameTrace(cvars::trace_gpu_prefix);
}

void GraphicsSystem::BeginTracing() {
  command_processor_->BeginTracing(cvars::trace_gpu_prefix);
}

void GraphicsSystem::Pause() {
  paused_ = true;

  command_processor_->Pause();
}

bool GraphicsSystem::TryPause(std::chrono::milliseconds timeout) {
  paused_ = command_processor_->TryPause(timeout);
  return paused_;
}

void GraphicsSystem::Resume() {
  paused_ = false;

  command_processor_->Resume();
}

bool GraphicsSystem::Save(ByteStream* stream) {
  stream->Write<uint32_t>(interrupt_callback_);
  stream->Write<uint32_t>(interrupt_callback_data_);

  return command_processor_->Save(stream);
}

bool GraphicsSystem::Restore(ByteStream* stream) {
  interrupt_callback_ = stream->Read<uint32_t>();
  interrupt_callback_data_ = stream->Read<uint32_t>();

  return command_processor_->Restore(stream);
}

std::pair<uint32_t, uint32_t> GraphicsSystem::GetResolution() const {
  if (!kernel_state_) {
    return {1280, 720};
  }

  if (cvars::custom_internal_display_resolution_x != 0 &&
      cvars::custom_internal_display_resolution_y != 0) {
    return {cvars::custom_internal_display_resolution_x,
            cvars::custom_internal_display_resolution_y};
  }

  const auto resolution =
      kernel::Resolution(kernel_state()->xconfig()->ReadSetting<uint32_t>(
          kernel::XCONFIG_USER_CATEGORY,
          kernel::XCONFIG_USER_AV_COMPOSITE_SCREENSZ));

  return {resolution.width_, resolution.height_};
}

}  // namespace gpu
}  // namespace xe
