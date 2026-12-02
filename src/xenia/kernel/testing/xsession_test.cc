/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <cstdint>
#include <vector>

#include "xenia/kernel/xsession.h"

#include "third_party/catch/include/catch.hpp"

namespace xe {
namespace kernel {
namespace test {

namespace {

std::vector<uint8_t> BigEndianWords(std::initializer_list<uint32_t> words) {
  std::vector<uint8_t> bytes;
  for (uint32_t word : words) {
    bytes.push_back(uint8_t(word >> 24));
    bytes.push_back(uint8_t(word >> 16));
    bytes.push_back(uint8_t(word >> 8));
    bytes.push_back(uint8_t(word));
  }
  return bytes;
}

}  // namespace

TEST_CASE("XSessionModify message layout", "[xsession]") {
  // Left 4 Dead 2 right after XSessionCreate: 0x10 bytes.
  const auto buffer = BigEndianWords({0xDEADF00D, 0x00000021, 4, 0});
  XSessionModifyRequest modify;
  REQUIRE(ParseXSessionModify(buffer.data(), uint32_t(buffer.size()), &modify));
  CHECK(modify.session_ptr == 0xDEADF00D);
  CHECK(modify.flags == 0x21);
  CHECK(modify.max_public_slots == 4);
  CHECK(modify.max_private_slots == 0);

  CHECK_FALSE(ParseXSessionModify(buffer.data(), 0xC, &modify));
  CHECK_FALSE(ParseXSessionModify(nullptr, 0x10, &modify));
}

TEST_CASE("XSessionModify changes only the join and invite flags",
          "[xsession]") {
  const uint32_t system_link_host =
      SessionFlags::HOST | SessionFlags::PEER_NETWORK;
  // Closing a game to joins in progress.
  CHECK(ModifiedSessionFlags(system_link_host,
                             system_link_host |
                                 SessionFlags::JOIN_IN_PROGRESS_DISABLED) ==
        (system_link_host | SessionFlags::JOIN_IN_PROGRESS_DISABLED));
  // Opening it again.
  CHECK(ModifiedSessionFlags(
            system_link_host | SessionFlags::JOIN_IN_PROGRESS_DISABLED,
            system_link_host) == system_link_host);
  // The host and peer network bits stay whatever the request says.
  CHECK(ModifiedSessionFlags(system_link_host, 0) == system_link_host);
  CHECK(ModifiedSessionFlags(SessionFlags::PEER_NETWORK,
                             SessionFlags::HOST | SessionFlags::STATS |
                                 SessionFlags::INVITES_DISABLED) ==
        (SessionFlags::PEER_NETWORK | SessionFlags::INVITES_DISABLED));
}

TEST_CASE("XSession join and leave messages tell local from remote",
          "[xsession]") {
  SECTION("join local: user indices, no XUIDs") {
    const auto buffer =
        BigEndianWords({0xDEADF00D, 1, 0, 0x83317828, 0x8331782C});
    XSessionMembersRequest join;
    REQUIRE(ParseXSessionMembers(buffer.data(), 0x14, &join));
    CHECK(join.count == 1);
    CHECK(join.xuid_array_ptr == 0);
    CHECK(join.user_index_array_ptr == 0x83317828);
    CHECK(join.private_slot_array_ptr == 0x8331782C);
    CHECK_FALSE(join.remote());
  }
  SECTION("join remote: XUIDs, no user indices (Shadowrun's host)") {
    // The second join on Shadowrun's host was logged as a local join with
    // "unk_0 = 0x83317820": that word is the XUID array.
    const auto buffer =
        BigEndianWords({0xDEADF00D, 1, 0x83317820, 0, 0x8331782C});
    XSessionMembersRequest join;
    REQUIRE(ParseXSessionMembers(buffer.data(), 0x14, &join));
    CHECK(join.xuid_array_ptr == 0x83317820);
    CHECK(join.user_index_array_ptr == 0);
    CHECK(join.remote());
  }
  SECTION("leave without a private slot array") {
    const auto buffer = BigEndianWords({0xDEADF00D, 2, 0x40001000, 0});
    XSessionMembersRequest leave;
    REQUIRE(ParseXSessionMembers(buffer.data(), 0x10, &leave));
    CHECK(leave.count == 2);
    CHECK(leave.private_slot_array_ptr == 0);
    CHECK(leave.remote());
  }
  SECTION("short buffer") {
    const auto buffer = BigEndianWords({0xDEADF00D, 1, 0});
    XSessionMembersRequest join;
    CHECK_FALSE(ParseXSessionMembers(buffer.data(), 0xC, &join));
  }
}

}  // namespace test
}  // namespace kernel
}  // namespace xe
