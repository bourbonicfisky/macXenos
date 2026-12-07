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
#include <mutex>
#include <utility>
#include <vector>

#include "xenia/kernel/xobject.h"
#include "xenia/xbox.h"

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

inline bool IsOfflineSession(const SessionFlags flags) { return !flags; }

inline bool IsXboxLiveSession(const SessionFlags flags) {
  return !IsOfflineSession(flags) && flags & SessionFlags::LIVE_FEATURES;
}

// XSESSION_INFO: XNKID sessionID (8), XNADDR hostAddress (0x24), XNKEY
// keyExchangeKey (0x10). Kept as bytes; only the title reads it.
struct XSESSION_INFO {
  uint8_t data[0x3C];
};
static_assert_size(XSESSION_INFO, 0x3C);

// The kernel object behind an XSession handle (XamSessionCreateHandle). It
// talks to no network: it keeps what the title created the session with and
// what the other XSession messages change, so XSessionModify and
// XSessionGetDetails answer from the session the title actually has. Before
// this every handle was the one 0xCAFEDEAD stub, XSessionModify was an
// unhandled XGI message (X_E_FAIL) and nothing tracked members: 415608C3 with
// a title update reports "error modifying session" while setting up a local
// match and drops the signed-in player from the lobby.
class XSession : public XObject {
 public:
  static const Type kObjectType = Type::Session;

  explicit XSession(KernelState* kernel_state);

  X_STATUS Initialize();

  // The session whose guest body is at |guest_ptr|, or null if the pointer
  // isn't one XamSessionRefObjByHandle handed out.
  static object_ref<XSession> FromGuest(KernelState* kernel_state,
                                        uint32_t guest_ptr);

  // Records the creation parameters. The session info and nonce are read
  // back from the title's buffers as they are after XSessionCreate filled
  // them; nothing here writes them.
  void Create(uint32_t flags, uint32_t user_index, uint32_t max_public_slots,
              uint32_t max_private_slots, uint32_t session_info_ptr,
              uint32_t nonce_ptr);
  // XSessionDelete. Named apart from XObject::Delete, which drops the handle.
  void DeleteSession();
  // Local users join and leave by index, remote ones by XUID.
  void Join(uint32_t count, uint32_t xuids_ptr, uint32_t user_indices_ptr,
            uint32_t private_slots_ptr);
  void Leave(uint32_t count, uint32_t xuids_ptr, uint32_t user_indices_ptr);
  void Start();
  void End();
  // Takes the join and invite flags and the new slot counts. Offline nothing
  // enforces the rest, so a request the console would refuse is logged and
  // succeeds rather than failing the title's lobby.
  X_RESULT Modify(uint32_t flags, uint32_t max_public_slots,
                  uint32_t max_private_slots);
  // Fills XSESSION_LOCAL_DETAILS and as many members as fit in the buffer.
  X_RESULT GetDetails(uint32_t size_ptr, uint32_t details_ptr);

 private:
  enum State : uint32_t {
    kLobby = 0,
    kRegistration = 1,
    kInGame = 2,
    kReporting = 3,
    kDeleted = 4,
  };

  struct Member {
    uint64_t xuid = 0;
    uint32_t user_index = XUserIndexNone;
    bool private_slot = false;
  };

  // The rest expect mutex_ held.
  // A context of the user who created the session, 0 when unset.
  uint32_t CreatorContext(uint32_t id) const;
  // Public and private slots the members take.
  std::pair<uint32_t, uint32_t> UsedSlots() const;

  // Requests for one session can arrive on several threads.
  std::mutex mutex_;
  uint32_t flags_ = 0;
  uint32_t user_index_ = XUserIndexNone;
  uint32_t max_public_slots_ = 0;
  uint32_t max_private_slots_ = 0;
  uint32_t game_type_ = 0;
  uint32_t game_mode_ = 0;
  State state_ = kLobby;
  uint64_t nonce_ = 0;
  XSESSION_INFO info_{};
  std::vector<Member> members_;
};

}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_XSESSION_H_
