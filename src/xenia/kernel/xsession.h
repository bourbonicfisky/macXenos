/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_XSESSION_H_
#define XENIA_KERNEL_XSESSION_H_

#include <cstdint>

#include "xenia/base/memory.h"

namespace xe {
namespace kernel {

enum SessionFlags {
  HOST = 0x01,
  PRESENCE = 0x02,
  STATS = 0x04,
  MATCHMAKING = 0x08,
  ARBITRATION = 0x10,
  PEER_NETWORK = 0x20,
  SOCIAL_MATCHMAKING_ALLOWED = 0x80,
  INVITES_DISABLED = 0x0100,
  JOIN_VIA_PRESENCE_DISABLED = 0x0200,
  JOIN_IN_PROGRESS_DISABLED = 0x0400,
  JOIN_VIA_PRESENCE_FRIENDS_ONLY = 0x0800,
  UNKNOWN = 0x1000,  // 4156091D and 5841128F sets this flag?

  SINGLEPLAYER_WITH_STATS = PRESENCE | STATS | INVITES_DISABLED |
                            JOIN_VIA_PRESENCE_DISABLED |
                            JOIN_IN_PROGRESS_DISABLED,

  LIVE_MULTIPLAYER_STANDARD = PRESENCE | STATS | MATCHMAKING | PEER_NETWORK,
  LIVE_MULTIPLAYER_RANKED = LIVE_MULTIPLAYER_STANDARD | ARBITRATION,
  SYSTEMLINK = PEER_NETWORK,
  GROUP_LOBBY = PRESENCE | PEER_NETWORK,
  GROUP_GAME = STATS | MATCHMAKING | PEER_NETWORK,

  // HELPERS
  SYSTEMLINK_FEATURES = HOST | SYSTEMLINK,
  LIVE_FEATURES = PRESENCE | STATS | MATCHMAKING | ARBITRATION
};

// The flags XSessionModify may change: who can join and how. The others
// (host, presence, stats, matchmaking, arbitration, peer network) stay as
// XSessionCreate set them.
constexpr uint32_t kSessionModifiableFlags =
    SessionFlags::INVITES_DISABLED | SessionFlags::JOIN_VIA_PRESENCE_DISABLED |
    SessionFlags::JOIN_IN_PROGRESS_DISABLED |
    SessionFlags::JOIN_VIA_PRESENCE_FRIENDS_ONLY;

inline bool IsOfflineSession(const SessionFlags flags) { return !flags; }

inline bool IsXboxLiveSession(const SessionFlags flags) {
  return !IsOfflineSession(flags) && flags & SessionFlags::LIVE_FEATURES;
}

// XGI message 0x000B0018, XSessionModify(hSession, dwFlags,
// dwMaxPublicSlots, dwMaxPrivateSlots, pXOverlapped): 0x10 bytes, the
// session object and the three values (layout as Xenia Edge's xgi_app.cc;
// Left 4 Dead 2 sends it on both sides right after XSessionCreate).
struct XSessionModifyRequest {
  uint32_t session_ptr = 0;
  uint32_t flags = 0;
  uint32_t max_public_slots = 0;
  uint32_t max_private_slots = 0;
};

inline bool ParseXSessionModify(const uint8_t* buffer, uint32_t length,
                                XSessionModifyRequest* out) {
  if (!buffer || length < 0x10) {
    return false;
  }
  out->session_ptr = xe::load_and_swap<uint32_t>(buffer + 0x0);
  out->flags = xe::load_and_swap<uint32_t>(buffer + 0x4);
  out->max_public_slots = xe::load_and_swap<uint32_t>(buffer + 0x8);
  out->max_private_slots = xe::load_and_swap<uint32_t>(buffer + 0xC);
  return true;
}

// The flags a session has after XSessionModify: the join and invite flags
// from the request, the rest from before.
inline uint32_t ModifiedSessionFlags(uint32_t current, uint32_t requested) {
  return (current & ~kSessionModifiableFlags) |
         (requested & kSessionModifiableFlags);
}

// XGI messages 0x000B0012 (join) and 0x000B0013 (leave): 0x14 bytes, the
// session object, a count, an XUID array, a user index array and (join
// only) a private slot array. XSessionJoinLocal/LeaveLocal pass user
// indices and no XUIDs; XSessionJoinRemote/LeaveRemote pass XUIDs and no
// indices (Shadowrun's host adds the joining player this way).
struct XSessionMembersRequest {
  uint32_t session_ptr = 0;
  uint32_t count = 0;
  uint32_t xuid_array_ptr = 0;
  uint32_t user_index_array_ptr = 0;
  uint32_t private_slot_array_ptr = 0;
  bool remote() const { return xuid_array_ptr != 0 && !user_index_array_ptr; }
};

inline bool ParseXSessionMembers(const uint8_t* buffer, uint32_t length,
                                 XSessionMembersRequest* out) {
  if (!buffer || length < 0x10) {
    return false;
  }
  out->session_ptr = xe::load_and_swap<uint32_t>(buffer + 0x0);
  out->count = xe::load_and_swap<uint32_t>(buffer + 0x4);
  out->xuid_array_ptr = xe::load_and_swap<uint32_t>(buffer + 0x8);
  out->user_index_array_ptr = xe::load_and_swap<uint32_t>(buffer + 0xC);
  out->private_slot_array_ptr =
      length >= 0x14 ? xe::load_and_swap<uint32_t>(buffer + 0x10) : 0;
  return true;
}

}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_XSESSION_H_
