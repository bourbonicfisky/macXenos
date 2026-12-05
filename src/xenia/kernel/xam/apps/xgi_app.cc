/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2021 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/xam/apps/xgi_app.h"
#include "xenia/kernel/xsession.h"

#include "xenia/base/cvar.h"
#include "xenia/base/logging.h"
#include "xenia/kernel/xam/xam_private.h"

#include <algorithm>
#include <random>

DECLARE_bool(xnet_resolve_own_address);

DEFINE_bool(xgi_session_modify, true,
            "XSessionModify (XGI message 0x000B0018) succeeds. Left 4 Dead 2 "
            "sends it on both sides right after creating its System Link "
            "session. false restores the old behaviour: the message is "
            "unimplemented and fails.",
            "Network");

DEFINE_bool(xgi_read_stats_empty_results, true,
            "XUserReadStats (XGI message 0x000B0021), which fails without "
            "Xbox LIVE, also leaves the title's results buffer empty (no "
            "views). Left 4 Dead 2 parses it anyway; stale contents kept "
            "Survival on its loading screen after another map. false: the "
            "buffer is left as it was.",
            "Kernel");

namespace xe {
namespace kernel {
namespace xam {
namespace apps {
/*
 * Most of the structs below were found in the Source SDK, provided as stubs.
 * Specifically, they can be found in the Source 2007 SDK and the Alien Swarm
 * Source SDK. Both are available on Steam for free. A GitHub mirror of the
 * Alien Swarm SDK can be found here:
 * https://github.com/NicolasDe/AlienSwarm/blob/master/src/common/xbox/xboxstubs.h
 */

struct X_USER_ACHIEVEMENT {
  xe::be<uint32_t> user_index;
  xe::be<uint32_t> achievement_id;
};
static_assert_size(X_USER_ACHIEVEMENT, 0x8);

struct XGI_WRITEACHIEVEMENT {
  xe::be<uint32_t> num_achievements;
  xe::be<uint32_t> achievements_ptr;  // X_USER_ACHIEVEMENT*
};
static_assert_size(XGI_WRITEACHIEVEMENT, 0x8);

struct X_USER_AVATAR_ASSET {
  xe::be<uint32_t> user_index;
  xe::be<uint32_t> award_id;
};
static_assert_size(X_USER_AVATAR_ASSET, 0x8);

struct XGI_AWARD_AVATAR_ASSETS {
  xe::be<uint32_t> num_assets;
  xe::be<uint32_t> assets_ptr;  // X_USER_AVATAR_ASSET*
};
static_assert_size(XGI_AWARD_AVATAR_ASSETS, 0x8);

struct XGI_XUSER_GET_PROPERTY {
  xe::be<uint32_t> user_index;
  xe::be<uint32_t> unused;
  xe::be<uint64_t> xuid;  // If xuid is 0 then user_index is used.
  xe::be<uint32_t>
      property_size_ptr;  // Normally filled with sizeof(XUSER_PROPERTY), with
                          // exception of binary and wstring type.
  xe::be<uint32_t> context_address;
  xe::be<uint32_t> property_address;
};
static_assert_size(XGI_XUSER_GET_PROPERTY, 0x20);

struct XGI_XUSER_SET_CONTEXT {
  xe::be<uint32_t> user_index;
  xe::be<uint32_t> unused;
  xe::be<uint64_t> xuid;
  XUSER_CONTEXT context;
};
static_assert_size(XGI_XUSER_SET_CONTEXT, 0x18);

struct XGI_XUSER_SET_PROPERTY {
  xe::be<uint32_t> user_index;
  xe::be<uint32_t> unused;
  xe::be<uint64_t> xuid;
  xe::be<uint32_t> property_id;
  xe::be<uint32_t> data_size;
  xe::be<uint32_t> data_address;
};
static_assert_size(XGI_XUSER_SET_PROPERTY, 0x20);

struct XUSER_STATS_VIEW {
  xe::be<uint32_t> ViewId;
  xe::be<uint32_t> TotalViewRows;
  xe::be<uint32_t> NumRows;
  xe::be<uint32_t> pRows;
};

struct XUSER_STATS_COLUMN {
  xe::be<uint16_t> ColumnId;
  X_USER_DATA Value;
};

struct XUSER_STATS_RESET {
  xe::be<uint32_t> user_index;
  xe::be<uint32_t> view_id;
};

struct XUSER_ANID {
  xe::be<uint32_t> user_index;
  xe::be<uint32_t> cchAnIdBuffer;
  xe::be<uint32_t> pszAnIdBuffer;
  xe::be<uint32_t> value_const;  // 1
};

XgiApp::XgiApp(KernelState* kernel_state) : App(kernel_state, 0xFB) {}

// The XUIDs of a session join or leave, for the log.
std::string XgiApp::SessionXuidsText(uint32_t xuids_ptr, uint32_t count) {
  std::string text;
  if (!xuids_ptr) {
    return text;
  }
  const uint8_t* xuids = memory_->TranslateVirtual<const uint8_t*>(xuids_ptr);
  for (uint32_t i = 0; i < std::min<uint32_t>(count, 16); ++i) {
    text += fmt::format("{}{:016X}", i ? " " : "",
                        xe::load_and_swap<uint64_t>(xuids + i * 8));
  }
  return text;
}

// http://mb.mirage.org/bugzilla/xliveless/main.c

X_HRESULT XgiApp::DispatchMessageSync(uint32_t message, uint32_t buffer_ptr,
                                      uint32_t buffer_length) {
  // NOTE: buffer_length may be zero or valid.
  auto buffer = memory_->TranslateVirtual(buffer_ptr);
  switch (message) {
    case 0x000B0006: {
      assert_true(!buffer_length ||
                  buffer_length == sizeof(XGI_XUSER_SET_CONTEXT));
      const XGI_XUSER_SET_CONTEXT* xgi_context =
          reinterpret_cast<const XGI_XUSER_SET_CONTEXT*>(buffer);

      XELOGD("XGIUserSetContext({:08X}, ID: {:08X}, Value: {:08X})",
             xgi_context->user_index.get(),
             xgi_context->context.context_id.get(),
             xgi_context->context.value.get());

      UserProfile* user = nullptr;
      if (xgi_context->xuid != 0) {
        user = kernel_state_->xam_state()->GetUserProfile(xgi_context->xuid);
      } else {
        user =
            kernel_state_->xam_state()->GetUserProfile(xgi_context->user_index);
      }

      if (user) {
        kernel_state_->xam_state()->user_tracker()->UpdateContext(
            user->xuid(), xgi_context->context.context_id,
            xgi_context->context.value);
      }
      return X_E_SUCCESS;
    }
    case 0x000B0007: {
      assert_true(!buffer_length ||
                  buffer_length == sizeof(XGI_XUSER_SET_PROPERTY));
      const XGI_XUSER_SET_PROPERTY* xgi_property =
          reinterpret_cast<const XGI_XUSER_SET_PROPERTY*>(buffer);

      XELOGD("XGIUserSetPropertyEx({:08X}, {:08X}, {}, {:08X})",
             xgi_property->user_index.get(), xgi_property->property_id.get(),
             xgi_property->data_size.get(), xgi_property->data_address.get());

      UserProfile* user = nullptr;
      if (xgi_property->xuid != 0) {
        user = kernel_state_->xam_state()->GetUserProfile(xgi_property->xuid);
      } else {
        user = kernel_state_->xam_state()->GetUserProfile(
            xgi_property->user_index);
      }

      if (user) {
        Property property(
            xgi_property->property_id,
            Property::get_valid_data_size(xgi_property->property_id,
                                          xgi_property->data_size),
            memory_->TranslateVirtual<uint8_t*>(xgi_property->data_address));

        kernel_state_->xam_state()->user_tracker()->AddProperty(user->xuid(),
                                                                &property);
      }
      return X_E_SUCCESS;
    }
    case 0x000B0008: {
      assert_true(!buffer_length ||
                  buffer_length == sizeof(X_USER_ACHIEVEMENT));

      const XGI_WRITEACHIEVEMENT* write_achievements =
          reinterpret_cast<const XGI_WRITEACHIEVEMENT*>(buffer);

      const X_USER_ACHIEVEMENT* achievements =
          memory_->TranslateVirtual<X_USER_ACHIEVEMENT*>(
              write_achievements->achievements_ptr);

      XELOGD("XGIUserWriteAchievements({:08X}, {:08X})",
             write_achievements->num_achievements.get(),
             write_achievements->achievements_ptr.get());

      for (uint32_t i = 0; i < write_achievements->num_achievements; i++) {
        const X_USER_ACHIEVEMENT& achievement = achievements[i];

        kernel_state_->achievement_manager()->EarnAchievement(
            achievement.user_index, kernel_state_->title_id(),
            achievement.achievement_id);
      }

      return X_E_SUCCESS;
    }
    case 0x000B0010: {
      XELOGD("XSessionCreate({:08X}, {:08X}), implemented in netplay",
             buffer_ptr, buffer_length);
      assert_true(!buffer_length || buffer_length == 28);
      // Sequence:
      // - XamSessionCreateHandle
      // - XamSessionRefObjByHandle
      // - [this]
      // - CloseHandle
      uint32_t session_ptr = xe::load_and_swap<uint32_t>(buffer + 0x0);
      uint32_t flags = xe::load_and_swap<uint32_t>(buffer + 0x4);
      uint32_t num_slots_public = xe::load_and_swap<uint32_t>(buffer + 0x8);
      uint32_t num_slots_private = xe::load_and_swap<uint32_t>(buffer + 0xC);
      uint32_t user_xuid = xe::load_and_swap<uint32_t>(buffer + 0x10);
      uint32_t session_info_ptr = xe::load_and_swap<uint32_t>(buffer + 0x14);
      uint32_t nonce_ptr = xe::load_and_swap<uint32_t>(buffer + 0x18);

      XELOGD(
          "XGISessionCreateImpl({:08X}, {:08X}, {}, {}, {:08X}, {:08X}, "
          "{:08X})",
          session_ptr, flags, num_slots_public, num_slots_private, user_xuid,
          session_info_ptr, nonce_ptr);

      // 584107FB expects offline session creation using flags 0 to succeed
      // while offline.
      // 58410889 expects stats session creation failure while offline.
      //
      // Allow offline session creation, but do not allow Xbox Live featured
      // session creation.

      if (IsXboxLiveSession(static_cast<SessionFlags>(flags))) {
        return 0x80155209;  // X_ONLINE_E_SESSION_NOT_LOGGED_ON
      }

      // A hosted session reports its id, this console as the host and a key
      // exchange key in XSESSION_INFO, and a nonce. Shadowrun resolves the
      // host address with XNetXnAddrToInAddr right after creating its lobby
      // and leaves it ~10 s later when the zeroed info resolves to nothing.
      if (cvars::xnet_resolve_own_address &&
          (flags & SessionFlags::HOST) && session_info_ptr) {
        std::random_device rd;
        std::mt19937_64 rng((uint64_t(rd()) << 32) ^ rd());
        uint8_t* info = memory_->TranslateVirtual<uint8_t*>(session_info_ptr);
        // XSESSION_INFO: XNKID sessionID (8), XNADDR hostAddress (0x24),
        // XNKEY keyExchangeKey (0x10).
        uint64_t session_id = rng();
        // XNKID flag byte: 0x00 = system link / local (no online bit).
        session_id &= ~(uint64_t(0xFF) << 56);
        xe::store_and_swap<uint64_t>(info + 0x0, session_id ? session_id : 1);
        FillTitleXnAddr(info + 0x8);
        xe::store_and_swap<uint64_t>(info + 0x2C, rng());
        xe::store_and_swap<uint64_t>(info + 0x34, rng());
        if (nonce_ptr) {
          xe::store_and_swap<uint64_t>(
              memory_->TranslateVirtual<uint8_t*>(nonce_ptr), rng());
        }
        XELOGD("XGISessionCreateImpl: host session id {:016X}",
               xe::load_and_swap<uint64_t>(info));
      }
      // A console registers the session's key exchange key with XNet: the
      // host's own (above) or, for a joiner, the host's from the session
      // info the title passes in.
      if (session_info_ptr) {
        XNetNoteSessionKey(
            memory_->TranslateVirtual<uint8_t*>(session_info_ptr));
      }

      return X_E_SUCCESS;
    }
    case 0x000B0011: {
      XELOGD("XGISessionDelete({:08X}, {:08X}), implemented in netplay",
             buffer_ptr, buffer_length);
      XNetForgetSessionKey();
      return X_STATUS_SUCCESS;
    }
    case 0x000B0012: {
      // XSessionJoinLocal passes user indices, XSessionJoinRemote XUIDs
      // (the third field, which was read as an always-zero unknown).
      XSessionMembersRequest join;
      if (!ParseXSessionMembers(buffer, buffer_length, &join)) {
        XELOGE("XGISessionJoin: short buffer ({:X} bytes)", buffer_length);
        return X_E_INVALIDARG;
      }
      if (join.remote()) {
        XELOGD("XGISessionJoinRemote({:08X}, {}, xuids {:08X}: {}, private "
               "{:08X})",
               join.session_ptr, join.count, join.xuid_array_ptr,
               SessionXuidsText(join.xuid_array_ptr, join.count),
               join.private_slot_array_ptr);
      } else {
        XELOGD("XGISessionJoinLocal({:08X}, {}, {:08X}, {:08X}, {:08X})",
               join.session_ptr, join.count, join.xuid_array_ptr,
               join.user_index_array_ptr, join.private_slot_array_ptr);
      }
      return X_E_SUCCESS;
    }
    case 0x000B0013: {
      // XSessionLeaveLocal: the same 0x14-byte layout as join local. Call of
      // Duty: Black Ops II leaves its local session on the way into Zombies
      // > Local and split screen; the X_E_FAIL an unhandled message returns
      // stopped it with "Error leaving session gameSession 0xcafedead
      // 0x80004005" (GitHub issue 14).
      XSessionMembersRequest leave;
      if (ParseXSessionMembers(buffer, buffer_length, &leave) &&
          leave.remote()) {
        XELOGD("XGISessionLeaveRemote({:08X}, {}, xuids {:08X}: {})",
               leave.session_ptr, leave.count, leave.xuid_array_ptr,
               SessionXuidsText(leave.xuid_array_ptr, leave.count));
        return X_E_SUCCESS;
      }
      uint32_t session_ptr =
          buffer_length >= 0x4 ? xe::load_and_swap<uint32_t>(buffer + 0x0) : 0;
      uint32_t user_count =
          buffer_length >= 0x8 ? xe::load_and_swap<uint32_t>(buffer + 0x4) : 0;
      XELOGD("XGISessionLeaveLocal({:08X}, {}), length {:X}", session_ptr,
             user_count, buffer_length);
      return X_E_SUCCESS;
    }
    case 0x000B0014: {
      // Gets 584107FB in game.
      // get high score table?
      XELOGD("XSessionStart({:08X}), implemented in netplay", buffer_ptr);
      return X_STATUS_SUCCESS;
    }
    case 0x000B0015: {
      // send high scores?
      XELOGD("XSessionEnd({:08X}, {:08X}), implemented in netplay", buffer_ptr,
             buffer_length);
      return X_STATUS_SUCCESS;
    }
    case 0x000B0018: {
      // XSessionModify: new join/invite flags and slot counts for a session.
      // macXenos keeps no per-session state (every session is the one
      // XamSessionCreateHandle stub object), so there is nothing to update;
      // a console accepts the change and so does this.
      if (!cvars::xgi_session_modify) {
        break;
      }
      XSessionModifyRequest modify;
      if (!ParseXSessionModify(buffer, buffer_length, &modify)) {
        XELOGE("XSessionModify: short buffer ({:X} bytes)", buffer_length);
        return X_E_INVALIDARG;
      }
      XELOGD("XSessionModify({:08X}, flags {:08X}, {} public, {} private)",
             modify.session_ptr, modify.flags, modify.max_public_slots,
             modify.max_private_slots);
      return X_E_SUCCESS;
    }
    case 0x000B0021: {
      XELOGD("XUserReadStats");

      struct XUserReadStats {
        xe::be<uint32_t> titleId;
        xe::be<uint32_t> xuids_count;
        xe::be<uint32_t> xuids_guest_address;
        xe::be<uint32_t> specs_count;
        xe::be<uint32_t> specs_guest_address;
        xe::be<uint32_t> results_size;
        xe::be<uint32_t> results_guest_address;
      }* data = reinterpret_cast<XUserReadStats*>(buffer);

      // No Xbox LIVE here, so the read fails. Leave the caller's results
      // buffer as an empty result (no views) rather than as whatever it held:
      // titles allocate it uninitialized and may parse it whatever the read
      // returned. Left 4 Dead 2's matchmaking does, on every Survival load,
      // once the overlapped stops reading ERROR_IO_INCOMPLETE; with a reused
      // heap block it walked freed-heap words as thousands of leaderboard
      // rows and never finished loading (a fresh session's zeroed block hid
      // it).
      if (cvars::xgi_read_stats_empty_results && data &&
          buffer_length >= sizeof(XUserReadStats)) {
        const uint32_t results = data->results_guest_address;
        const uint32_t results_size = data->results_size;
        auto* heap = results ? memory_->LookupHeap(results) : nullptr;
        if (heap && results_size && results_size <= 0x1000000 &&
            heap == memory_->LookupHeap(results + results_size - 1)) {
          memory_->Zero(results, results_size);
          XELOGI("XUserReadStats: {} XUIDs, {} views; results {:08X} ({:X} "
                 "bytes) left empty",
                 data->xuids_count.get(), data->specs_count.get(), results,
                 results_size);
        }
      }
      return 0x80151802;  // X_ONLINE_E_LOGON_NOT_LOGGED_ON
    }
    case 0x000B0036: {
      // Called after opening xbox live arcade and clicking on xbox live v5759
      // to 5787 and called after clicking xbox live in the game library from
      // v6683 to v6717
      // Does not get sent a buffer
      XELOGD("XInvalidateGamerTileCache, unimplemented");
      return X_E_FAIL;
    }
    case 0x000B003D: {
      // Used in 5451082A, 5553081E
      // XUserGetCachedANID
      XELOGI("XUserGetANID({:08X}, {:08X}), implemented in netplay", buffer_ptr,
             buffer_length);
      return X_E_FAIL;
    }
    case 0x000B0041: {
      assert_true(!buffer_length ||
                  buffer_length == sizeof(XGI_XUSER_GET_PROPERTY));
      const XGI_XUSER_GET_PROPERTY* xgi_property =
          reinterpret_cast<const XGI_XUSER_GET_PROPERTY*>(buffer);

      UserProfile* user = nullptr;
      if (xgi_property->xuid != 0) {
        user = kernel_state_->xam_state()->GetUserProfile(xgi_property->xuid);
      } else {
        user = kernel_state_->xam_state()->GetUserProfile(
            xgi_property->user_index);
      }

      if (!user) {
        XELOGD(
            "XGIUserGetProperty - Invalid user provided: Index: {:08X} XUID: "
            "{:16X}",
            xgi_property->user_index.get(), xgi_property->xuid.get());
        return X_E_NOTFOUND;
      }

      // Process context
      if (xgi_property->context_address) {
        XUSER_CONTEXT* context = memory_->TranslateVirtual<XUSER_CONTEXT*>(
            xgi_property->context_address);

        XELOGD("XGIUserGetProperty - Context requested: {:08X} XUID: {:16X}",
               context->context_id.get(), user->xuid());

        auto context_value =
            kernel_state_->xam_state()->user_tracker()->GetUserContext(
                user->xuid(), context->context_id);

        if (!context_value) {
          return X_E_INVALIDARG;
        }

        context->value = context_value.value();
        return X_E_SUCCESS;
      }

      if (!xgi_property->property_size_ptr || !xgi_property->property_address) {
        return X_E_INVALIDARG;
      }

      // Process property
      XUSER_PROPERTY* property = memory_->TranslateVirtual<XUSER_PROPERTY*>(
          xgi_property->property_address);

      XELOGD("XGIUserGetProperty - Property requested: {:08X} XUID: {:16X}",
             property->property_id.get(), user->xuid());

      return kernel_state_->xam_state()->user_tracker()->GetProperty(
          user->xuid(),
          memory_->TranslateVirtual<uint32_t*>(xgi_property->property_size_ptr),
          property);
    }
    case 0x000B0071: {
      assert_true(!buffer_length ||
                  buffer_length == sizeof(XGI_AWARD_AVATAR_ASSETS));
      const XGI_AWARD_AVATAR_ASSETS* award_avatar_assets =
          reinterpret_cast<const XGI_AWARD_AVATAR_ASSETS*>(buffer);

      XELOGD("XUserAwardAvatarAssets({:08X}, {:08X})",
             award_avatar_assets->num_assets.get(),
             award_avatar_assets->assets_ptr.get());

      const X_USER_AVATAR_ASSET* avatar_assets =
          memory_->TranslateVirtual<X_USER_AVATAR_ASSET*>(
              award_avatar_assets->assets_ptr);

      for (uint32_t i = 0; i < award_avatar_assets->num_assets; i++) {
        const X_USER_AVATAR_ASSET& avatar_asset = avatar_assets[i];

        const auto user =
            kernel_state_->xam_state()->GetUserProfile(avatar_asset.user_index);

        if (user) {
          XELOGI("Player: {} Unlocked Avatar Award Asset ID: {}", user->name(),
                 avatar_asset.award_id.get());
        }
      }

      return X_E_SUCCESS;
    }
  }
  XELOGE(
      "Unimplemented XGI message app={:08X}, msg={:08X}, arg1={:08X}, "
      "arg2={:08X}",
      app_id(), message, buffer_ptr, buffer_length);
  return X_E_FAIL;
}

}  // namespace apps
}  // namespace xam
}  // namespace kernel
}  // namespace xe
