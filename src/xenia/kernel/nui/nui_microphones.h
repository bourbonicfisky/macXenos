/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_NUI_NUI_MICROPHONES_H_
#define XENIA_KERNEL_NUI_NUI_MICROPHONES_H_

#include <atomic>
#include <chrono>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>

#include "xenia/kernel/xobject.h"
#include "xenia/xbox.h"

namespace xe {
namespace kernel {
class KernelState;
class XHostThread;
namespace nui {

class KinectMicrophones;
struct MicrophoneWindow;

// Serves Kinect microphone array 16 ms windows (XamVoiceGetMicArrayAudioEx)
// and paces the 5.33 ms audio render tic + MEC echo-cancellation client.
class NuiMicrophones {
 public:
  explicit NuiMicrophones(KernelState* kernel_state);
  ~NuiMicrophones();

  bool available() const;

  X_STATUS ReadWindow(uint32_t request_ptr, uint32_t event_ptr);

  X_STATUS RegisterMecClient(uint32_t callback, uint32_t callback_arg,
                             uint32_t* handle);
  void UnregisterMecClient(uint32_t handle);
  uint16_t render_tic() const { return render_tic_; }

  void Shutdown();

 private:
  struct Request {
    uint32_t request_ptr;
    uint32_t event_ptr;
  };

  void OpenSource(bool log_errors);
  void MaybeStartOpener(bool log_errors);
  void StartThread();
  void ThreadMain();
  void Tick();
  void CompleteRequest(const Request& request, uint16_t tic);
  void LogLevels(const MicrophoneWindow& window, bool have_window);

  KernelState* kernel_state_;

  std::mutex mutex_;
  std::thread opener_;
  bool opener_running_ = false;
  std::chrono::steady_clock::time_point last_open_attempt_;
  std::unique_ptr<KinectMicrophones> source_;
  bool reading_ = false;
  std::deque<Request> requests_;
  uint32_t mec_callback_ = 0;
  uint32_t mec_callback_arg_ = 0;
  bool stopping_ = false;

  uint32_t log_requests_ = 0;
  uint32_t log_windows_ = 0;
  int32_t log_peak_ = 0;

  std::atomic<uint16_t> render_tic_ = 0;
  std::atomic<bool> thread_running_ = false;
  object_ref<XHostThread> thread_;
};

}  // namespace nui
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_NUI_NUI_MICROPHONES_H_
