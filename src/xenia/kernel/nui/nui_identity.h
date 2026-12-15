/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_NUI_NUI_IDENTITY_H_
#define XENIA_KERNEL_NUI_NUI_IDENTITY_H_

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <vector>

#include "xenia/kernel/xobject.h"

namespace xe {
namespace kernel {

class KernelState;
class XHostThread;

namespace nui {

// System side of Kinect ID: manages enrollment-slot-to-profile bindings and
// invokes the title's identity callback registered via 0x2C009.
class NuiIdentity {
 public:
  static constexpr uint32_t kSlotCount = 8;

  explicit NuiIdentity(KernelState* kernel_state);
  ~NuiIdentity();

  void SetHandler(uint32_t handler);
  void RequestEnrollment(uint32_t tracking_id, uint32_t user_index);
  void OnMatchAnswered(uint32_t tracking_id, uint32_t slot);
  void WaitForEnrollment(std::chrono::milliseconds timeout);
  void OnEnrollmentResult(uint32_t result, uint32_t tracking_id, uint32_t slot);

  bool GetUserIndex(uint32_t slot, uint32_t& user_index_out);
  bool GetSlot(uint32_t user_index, uint32_t& slot_out);

 private:
  void CallHandler(uint32_t handler, uint32_t message,
                   std::vector<uint32_t> words);

  static constexpr uint32_t kNoUser = 0xFF;

  void LoadBindings();
  void SaveBindings();
  void BindSlot(uint32_t slot, uint32_t user_index);

  KernelState* kernel_state_;
  std::mutex mutex_;
  std::condition_variable enrollment_answered_;
  uint32_t handler_ = 0;
  bool bindings_loaded_ = false;
  uint64_t slot_xuids_[kSlotCount] = {};

  struct MatchAnswer {
    uint32_t tracking_id;
    uint32_t slot;
  };
  MatchAnswer match_answers_[8] = {};
  uint32_t next_match_answer_ = 0;
  uint32_t pending_tracking_id_ = 0;
  uint32_t pending_user_index_ = kNoUser;
  object_ref<XHostThread> request_thread_;
};

}  // namespace nui
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_NUI_NUI_IDENTITY_H_
