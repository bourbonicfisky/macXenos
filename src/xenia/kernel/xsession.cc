/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/xsession.h"

#include <algorithm>
#include <cstring>

#include "xenia/base/logging.h"
#include "xenia/kernel/kernel_state.h"
#include "xenia/kernel/xam/profile_manager.h"
#include "xenia/kernel/xam/user_profile.h"
#include "xenia/kernel/xam/user_tracker.h"
#include "xenia/kernel/xam/xam_state.h"

// Adapted from Xenia Edge's XSession (has207/xenia-edge, "Fix
// XSessionGetDetails / XSessionModify failing for every session"), without
// its System Link and Live parts.

namespace xe {
namespace kernel {

namespace {

// X_CONTEXT_GAME_TYPE and X_CONTEXT_GAME_MODE.
constexpr uint32_t kContextGameType = 0x800A;
constexpr uint32_t kContextGameMode = 0x800B;

// The join and invite flags, which XSessionModify may change.
constexpr uint32_t kModifiableFlags =
    SessionFlags::INVITES_DISABLED | SessionFlags::JOIN_VIA_PRESENCE_DISABLED |
    SessionFlags::JOIN_IN_PROGRESS_DISABLED |
    SessionFlags::JOIN_VIA_PRESENCE_FRIENDS_ONLY;

// XSESSION_MEMBER_FLAGS_PRIVATE_SLOT.
constexpr uint32_t kMemberPrivateSlot = 1;

struct XSESSION_LOCAL_DETAILS {
  xe::be<uint32_t> user_index_host;
  xe::be<uint32_t> game_type;
  xe::be<uint32_t> game_mode;
  xe::be<uint32_t> flags;
  xe::be<uint32_t> max_public_slots;
  xe::be<uint32_t> max_private_slots;
  xe::be<uint32_t> available_public_slots;
  xe::be<uint32_t> available_private_slots;
  xe::be<uint32_t> actual_member_count;
  xe::be<uint32_t> returned_member_count;
  xe::be<uint32_t> state;
  xe::be<uint32_t> padding;
  xe::be<uint64_t> nonce;
  XSESSION_INFO session_info;
  uint8_t arbitration_id[8];
  xe::be<uint32_t> members_ptr;
};
static_assert_size(XSESSION_LOCAL_DETAILS, 0x80);

struct XSESSION_MEMBER {
  xe::be<uint64_t> online_xuid;
  xe::be<uint32_t> user_index;
  xe::be<uint32_t> flags;
};
static_assert_size(XSESSION_MEMBER, 0x10);

}  // namespace

XSession::XSession(KernelState* kernel_state)
    : XObject(kernel_state, kObjectType) {}

X_STATUS XSession::Initialize() {
  // ObDereferenceObject finds the object by the handle CreateNative stashes.
  if (!CreateNative(sizeof(X_DISPATCH_HEADER))) {
    return X_STATUS_NO_MEMORY;
  }
  return X_STATUS_SUCCESS;
}

object_ref<XSession> XSession::FromGuest(KernelState* kernel_state,
                                         uint32_t guest_ptr) {
  if (!guest_ptr) {
    return nullptr;
  }
  auto header =
      kernel_state->memory()->TranslateVirtual<X_DISPATCH_HEADER*>(guest_ptr);
  if (header->wait_list.flink_ptr != kXObjSignature) {
    return nullptr;
  }
  auto session = kernel_state->object_table()->LookupObject<XSession>(
      header->wait_list.blink_ptr);
  // The handle may have been recycled for another object.
  if (!session || session->guest_object() != guest_ptr) {
    return nullptr;
  }
  return session;
}

void XSession::Create(uint32_t flags, uint32_t user_index,
                      uint32_t max_public_slots, uint32_t max_private_slots,
                      uint32_t session_info_ptr, uint32_t nonce_ptr) {
  std::lock_guard lock(mutex_);
  flags_ = flags;
  user_index_ = user_index;
  max_public_slots_ = max_public_slots;
  max_private_slots_ = max_private_slots;
  game_type_ = CreatorContext(kContextGameType);
  game_mode_ = 0;
  state_ = kLobby;
  members_.clear();
  info_ = {};
  if (session_info_ptr) {
    std::memcpy(&info_, memory()->TranslateVirtual(session_info_ptr),
                sizeof(info_));
  }
  nonce_ =
      nonce_ptr
          ? xe::load_and_swap<uint64_t>(memory()->TranslateVirtual(nonce_ptr))
          : 0;
}

void XSession::DeleteSession() {
  std::lock_guard lock(mutex_);
  state_ = kDeleted;
}

void XSession::Join(uint32_t count, uint32_t xuids_ptr,
                    uint32_t user_indices_ptr, uint32_t private_slots_ptr) {
  auto* xam = kernel_state_->xam_state();
  std::lock_guard lock(mutex_);
  for (uint32_t i = 0; i < count; ++i) {
    Member member;
    if (user_indices_ptr) {
      const uint32_t user_index = xe::load_and_swap<uint32_t>(
          memory()->TranslateVirtual(user_indices_ptr + i * 4));
      const auto* profile = user_index < XUserMaxUserCount
                                ? xam->GetUserProfile(user_index)
                                : nullptr;
      if (!profile) {
        XELOGW("XSession: user {} joins but isn't signed in", user_index);
        continue;
      }
      member.xuid = profile->xuid();
      member.user_index = user_index;
    } else if (xuids_ptr) {
      member.xuid = xe::load_and_swap<uint64_t>(
          memory()->TranslateVirtual(xuids_ptr + i * 8));
      // A signed-in user's XUID joins them as a local member.
      const uint8_t local =
          xam->profile_manager()->GetUserIndexAssignedToProfile(member.xuid);
      member.user_index = local < XUserMaxUserCount ? local : XUserIndexNone;
    } else {
      return;
    }
    // A private slot request takes a public slot once none are left.
    if (private_slots_ptr && UsedSlots().second < max_private_slots_) {
      member.private_slot =
          xe::load_and_swap<uint32_t>(
              memory()->TranslateVirtual(private_slots_ptr + i * 4)) != 0;
    }
    if (std::none_of(
            members_.cbegin(), members_.cend(),
            [&](const Member& joined) { return joined.xuid == member.xuid; })) {
      members_.push_back(member);
    }
  }
}

void XSession::Leave(uint32_t count, uint32_t xuids_ptr,
                     uint32_t user_indices_ptr) {
  std::lock_guard lock(mutex_);
  for (uint32_t i = 0; i < count; ++i) {
    if (user_indices_ptr) {
      const uint32_t user_index = xe::load_and_swap<uint32_t>(
          memory()->TranslateVirtual(user_indices_ptr + i * 4));
      members_.erase(std::remove_if(members_.begin(), members_.end(),
                                    [&](const Member& member) {
                                      return member.user_index == user_index;
                                    }),
                     members_.end());
    } else if (xuids_ptr) {
      const uint64_t xuid = xe::load_and_swap<uint64_t>(
          memory()->TranslateVirtual(xuids_ptr + i * 8));
      members_.erase(std::remove_if(members_.begin(), members_.end(),
                                    [&](const Member& member) {
                                      return member.xuid == xuid;
                                    }),
                     members_.end());
    }
  }
}

void XSession::Start() {
  std::lock_guard lock(mutex_);
  if (state_ >= kInGame) {
    return;
  }
  game_mode_ = CreatorContext(kContextGameMode);
  state_ = kInGame;
}

void XSession::End() {
  std::lock_guard lock(mutex_);
  if (state_ == kInGame) {
    state_ = kLobby;
  }
}

X_RESULT XSession::Modify(uint32_t flags, uint32_t max_public_slots,
                          uint32_t max_private_slots) {
  std::lock_guard lock(mutex_);
  if (state_ == kDeleted) {
    XELOGW("XSession: XSessionModify on a deleted session");
  }
  // A console takes only the join and invite flags from XSessionModify.
  const uint32_t ignored = (flags ^ flags_) & ~kModifiableFlags;
  if (ignored) {
    XELOGW(
        "XSession: XSessionModify can't change flags {:08X} (created with "
        "{:08X}, asked for {:08X}); keeping them",
        ignored, flags_, flags);
  }
  flags_ = (flags_ & ~kModifiableFlags) | (flags & kModifiableFlags);

  const auto [used_public, used_private] = UsedSlots();
  if (max_public_slots < used_public || max_private_slots < used_private) {
    XELOGW(
        "XSession: XSessionModify to {}+{} slots with {}+{} taken; members "
        "keep their slots",
        max_public_slots, max_private_slots, used_public, used_private);
  }
  max_public_slots_ = max_public_slots;
  max_private_slots_ = max_private_slots;
  return X_E_SUCCESS;
}

X_RESULT XSession::GetDetails(uint32_t size_ptr, uint32_t details_ptr) {
  if (!size_ptr || !details_ptr) {
    return X_E_INVALIDARG;
  }
  const uint32_t size =
      xe::load_and_swap<uint32_t>(memory()->TranslateVirtual(size_ptr));
  if (size < sizeof(XSESSION_LOCAL_DETAILS)) {
    return X_E_INVALIDARG;
  }

  std::lock_guard lock(mutex_);
  auto* details =
      memory()->TranslateVirtual<XSESSION_LOCAL_DETAILS*>(details_ptr);
  details->user_index_host =
      flags_ & SessionFlags::HOST ? user_index_ : XUserIndexNone;
  details->game_type = game_type_;
  // The mode follows the creator's context while the session is in the lobby.
  if (state_ == kLobby) {
    game_mode_ = CreatorContext(kContextGameMode);
  }
  details->game_mode = game_mode_;
  details->flags = flags_;
  details->max_public_slots = max_public_slots_;
  details->max_private_slots = max_private_slots_;
  // Only a matchmaking session reports free slots, and those are on Live.
  details->available_public_slots = 0;
  details->available_private_slots = 0;
  details->state = state_;
  details->padding = 0;
  details->nonce = nonce_;
  details->session_info = info_;
  std::memset(details->arbitration_id, 0, sizeof(details->arbitration_id));

  // Members follow the details and those that don't fit are only counted.
  const uint32_t members_ptr =
      details_ptr + uint32_t(sizeof(XSESSION_LOCAL_DETAILS));
  const uint32_t room = uint32_t((size - sizeof(XSESSION_LOCAL_DETAILS)) /
                                 sizeof(XSESSION_MEMBER));
  auto* members = memory()->TranslateVirtual<XSESSION_MEMBER*>(members_ptr);
  uint32_t returned = 0;
  for (const auto& member : members_) {
    if (returned == room) {
      break;
    }
    members[returned].online_xuid = member.xuid;
    members[returned].user_index = member.user_index;
    members[returned].flags = member.private_slot ? kMemberPrivateSlot : 0;
    ++returned;
  }
  details->actual_member_count = uint32_t(members_.size());
  details->returned_member_count = returned;
  details->members_ptr = members_ptr;
  return X_E_SUCCESS;
}

std::pair<uint32_t, uint32_t> XSession::UsedSlots() const {
  const auto used_private = uint32_t(
      std::count_if(members_.cbegin(), members_.cend(),
                    [](const Member& member) { return member.private_slot; }));
  return {uint32_t(members_.size()) - used_private, used_private};
}

uint32_t XSession::CreatorContext(uint32_t id) const {
  auto* xam = kernel_state_->xam_state();
  const auto* profile = user_index_ < XUserMaxUserCount
                            ? xam->GetUserProfile(user_index_)
                            : nullptr;
  if (!profile) {
    return 0;
  }
  return xam->user_tracker()->GetUserContext(profile->xuid(), id).value_or(0);
}

}  // namespace kernel
}  // namespace xe
