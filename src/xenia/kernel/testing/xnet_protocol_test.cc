/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <cstring>

#include "xenia/kernel/xam/xnet_protocol.h"

#include "third_party/catch/include/catch.hpp"
#include "xenia/base/cvar.h"

DECLARE_int32(xnet_protocol_version_override);

namespace xe {
namespace kernel {
namespace test {

using xam::DecodeXNetHello;
using xam::EncodeXNetHello;
using xam::XNetHello;
using xam::XNetPeerVersionTable;
using xam::XNetSessionKeys;
using Source = XNetPeerVersionTable::Source;

namespace {

XNetHello SampleHello(bool versioned, uint32_t version = 1) {
  XNetHello hello;
  for (size_t i = 0; i < hello.xnkid.size(); ++i) {
    hello.xnkid[i] = uint8_t(0xA0 + i);
  }
  // XNADDR: ina 192.168.0.105, inaOnline 0, port 0, MAC 02:58:C0:A8:00:69.
  const uint8_t xnaddr_head[16] = {192, 168, 0,    105,  0,    0,    0, 0,
                                   0,   0,   0x02, 0x58, 0xC0, 0xA8, 0, 0x69};
  std::memcpy(hello.xnaddr.data(), xnaddr_head, sizeof(xnaddr_head));
  hello.xnaddr[16 + 16] = 1;  // abOnline[16], the console-link flag
  hello.versioned = versioned;
  hello.protocol_version = versioned ? version : 0;
  hello.flags = versioned ? xam::kXNetHelloWantReply : 0;
  hello.build = versioned ? "1.1+120 (abc123456)" : "";
  return hello;
}

// What builds with the early 1.2 hello (114985612) accept: frame version 1,
// type 2, at least 62 bytes; they read the XNADDR at 26 and the key at 12.
bool EarlyHelloParserAccepts(const std::vector<uint8_t>& msg,
                             std::array<uint8_t, 36>* xnaddr,
                             std::array<uint8_t, 8>* kid) {
  if (msg.size() < 26 || std::memcmp(msg.data(), "XQOS", 4) != 0) {
    return false;
  }
  if (msg[4] != 1 || msg[5] != 2 || msg.size() < 26 + 36) {
    return false;
  }
  std::memcpy(xnaddr->data(), msg.data() + 26, 36);
  std::memcpy(kid->data(), msg.data() + 12, 8);
  return true;
}

const auto kT0 = XNetPeerVersionTable::Clock::time_point() +
                 std::chrono::hours(1);

}  // namespace

TEST_CASE("XNet hello encodes and decodes the networking version",
          "[kernel][xnet_protocol]") {
  const XNetHello hello = SampleHello(true, 1);
  const auto msg = EncodeXNetHello(hello);
  REQUIRE(msg.size() == xam::kXNetLegacyHelloSize +
                            xam::kXNetHelloExtensionHeaderSize +
                            hello.build.size());
  CHECK(std::memcmp(msg.data(), "XQOS", 4) == 0);
  CHECK(msg[4] == 1);
  CHECK(msg[5] == 2);
  // Header MAC (20..25) is the XNADDR's abEnet.
  CHECK(std::memcmp(msg.data() + 20, hello.xnaddr.data() + 10, 6) == 0);
  CHECK(std::memcmp(msg.data() + 62, "XMXV", 4) == 0);
  CHECK(msg[66] == 0);
  CHECK(msg[67] == 1);

  XNetHello decoded;
  REQUIRE(DecodeXNetHello(msg.data(), msg.size(), &decoded));
  CHECK(decoded.versioned);
  CHECK(decoded.protocol_version == 1);
  CHECK(decoded.flags == xam::kXNetHelloWantReply);
  CHECK(decoded.build == hello.build);
  CHECK(decoded.xnkid == hello.xnkid);
  CHECK(decoded.xnaddr == hello.xnaddr);

  SECTION("a long build name is cut to 48 bytes") {
    XNetHello long_name = hello;
    long_name.build = std::string(100, 'x');
    const auto long_msg = EncodeXNetHello(long_name);
    XNetHello out;
    REQUIRE(DecodeXNetHello(long_msg.data(), long_msg.size(), &out));
    CHECK(out.build.size() == xam::kXNetHelloMaxBuildName);
  }
}

TEST_CASE("XNet v1 hello stays readable by early 1.2 builds",
          "[kernel][xnet_protocol]") {
  const XNetHello hello = SampleHello(true, 1);
  const auto v1 = EncodeXNetHello(hello);
  const auto early = EncodeXNetHello(SampleHello(false));
  REQUIRE(early.size() == xam::kXNetLegacyHelloSize);
  // The first 62 bytes are the early hello, byte for byte.
  CHECK(std::memcmp(v1.data(), early.data(), early.size()) == 0);
  std::array<uint8_t, 36> xnaddr = {};
  std::array<uint8_t, 8> kid = {};
  REQUIRE(EarlyHelloParserAccepts(v1, &xnaddr, &kid));
  CHECK(xnaddr == hello.xnaddr);
  CHECK(kid == hello.xnkid);
}

TEST_CASE("XNet hello without a version decodes as version 0",
          "[kernel][xnet_protocol]") {
  auto msg = EncodeXNetHello(SampleHello(false));
  XNetHello out;
  REQUIRE(DecodeXNetHello(msg.data(), msg.size(), &out));
  CHECK_FALSE(out.versioned);
  CHECK(out.protocol_version == 0);
  CHECK(out.build.empty());

  SECTION("a truncated extension is ignored, not trusted") {
    auto v1 = EncodeXNetHello(SampleHello(true, 7));
    // Build name cut short (a version 2 and up hello also ends in its tail).
    v1.resize(v1.size() - xam::kXNetHelloV2TailSize - 3);
    REQUIRE(DecodeXNetHello(v1.data(), v1.size(), &out));
    CHECK_FALSE(out.versioned);
    CHECK(out.protocol_version == 0);
  }
  SECTION("trailing bytes without the extension magic") {
    msg.insert(msg.end(), {1, 2, 3, 4, 5, 6, 7, 8, 9});
    REQUIRE(DecodeXNetHello(msg.data(), msg.size(), &out));
    CHECK_FALSE(out.versioned);
  }
  SECTION("not hellos") {
    CHECK_FALSE(DecodeXNetHello(msg.data(), 61, &out));
    auto bad = msg;
    bad[5] = 0;  // QoS request
    CHECK_FALSE(DecodeXNetHello(bad.data(), bad.size(), &out));
    bad = msg;
    bad[4] = 2;  // unknown frame version
    CHECK_FALSE(DecodeXNetHello(bad.data(), bad.size(), &out));
    bad = msg;
    bad[0] = 'Y';
    CHECK_FALSE(DecodeXNetHello(bad.data(), bad.size(), &out));
    CHECK_FALSE(DecodeXNetHello(nullptr, 100, &out));
  }
}

TEST_CASE("XNet peer versions: matching peers get no notice",
          "[kernel][xnet_protocol]") {
  XNetPeerVersionTable table;
  CHECK_FALSE(table.Tracking(0x00FF5802));
  CHECK(table.OnSession(0x00FF5802, "192.168.0.105 (copy 2)", kT0));
  CHECK(table.Tracking(0x00FF5802));
  CHECK_FALSE(table.OnSession(0x00FF5802, "192.168.0.105 (copy 2)", kT0));
  const auto update = table.OnHello(0x00FF5802, "192.168.0.105 (copy 2)",
                                    SampleHello(true, 1), 1, kT0);
  CHECK_FALSE(update.log);
  CHECK_FALSE(update.notice);
  CHECK(table.Version(0x00FF5802) == 1u);
  CHECK(table.SourceOf(0x00FF5802) == Source::kVersionedHello);
  // The hello cancelled the grace period: nothing turns into version 0.
  CHECK(table.Expire(kT0 + std::chrono::seconds(10), 1).empty());
  CHECK(table.Version(0x00FF5802) == 1u);
  // Already known: a later session asks for nothing.
  CHECK_FALSE(table.OnSession(0x00FF5802, "", kT0));
  // A game session with it: no notice either.
  for (int i = 0; i < 40; ++i) {
    CHECK_FALSE(table.OnTraffic(0x00FF5802, i & 1, kT0, 1).notice);
  }
  CHECK(table.Joined(0x00FF5802));
}

namespace {
// `n` secure game datagrams each way, all at `t`; returns the notices.
std::vector<XNetPeerVersionTable::Notice> Exchange(
    XNetPeerVersionTable& table, uint32_t key, int n,
    XNetPeerVersionTable::Clock::time_point t, uint32_t our_version = 1,
    xam::XNetVersionPolicy policy = xam::XNetVersionPolicy::kWarn,
    int* delivered = nullptr) {
  std::vector<XNetPeerVersionTable::Notice> notices;
  for (int i = 0; i < n; ++i) {
    for (bool outbound : {true, false}) {
      auto traffic = table.OnTraffic(key, outbound, t, our_version, policy);
      if (traffic.deliver && delivered) {
        ++*delivered;
      }
      if (traffic.notice) {
        notices.push_back(*traffic.notice);
      }
    }
  }
  return notices;
}
}  // namespace

TEST_CASE("XNet peer versions: a mismatch is logged at once, shown on join",
          "[kernel][xnet_protocol]") {
  XNetPeerVersionTable table;
  REQUIRE(table.OnSession(0x0000A869, "192.168.0.105", kT0));
  auto update = table.OnHello(0x0000A869, "192.168.0.105",
                              SampleHello(true, 2), 1, kT0);
  // Learned while browsing: logged, not shown.
  REQUIRE(update.log);
  CHECK_FALSE(update.notice);
  CHECK(update.log->peer_version == 2);
  CHECK(update.log->our_version == 1);
  CHECK(update.log->source == Source::kVersionedHello);
  CHECK(update.log->build == "1.1+120 (abc123456)");
  CHECK_FALSE(update.log->refused);
  // The same peer again (reply, reconnect): no second log line.
  update = table.OnHello(0x0000A869, "192.168.0.105", SampleHello(true, 2), 1,
                         kT0);
  CHECK_FALSE(update.log);
  CHECK_FALSE(update.notice);

  SECTION("browsing traffic stays below a session") {
    // Halo 3's list: a few datagrams each way per refresh, and one-way
    // bursts to a host that does not answer.
    CHECK(Exchange(table, 0x0000A869, 5, kT0).empty());
    for (int i = 0; i < 20; ++i) {
      CHECK_FALSE(table.OnTraffic(0x0000A869, true, kT0, 1).notice);
    }
    // Refreshes in later windows start over.
    CHECK(Exchange(table, 0x0000A869, 10, kT0 + std::chrono::seconds(11))
              .empty());
    CHECK(Exchange(table, 0x0000A869, 10, kT0 + std::chrono::seconds(22))
              .empty());
    CHECK_FALSE(table.Joined(0x0000A869));
  }
  SECTION("a game session shows it once") {
    const auto notices = Exchange(table, 0x0000A869, 40, kT0);
    REQUIRE(notices.size() == 1);
    CHECK(table.Joined(0x0000A869));
    CHECK(notices[0].peer == "192.168.0.105");
    CHECK(notices[0].peer_version == 2);
    CHECK_FALSE(notices[0].refused);
    // Still once after XNetCleanup and a new session.
    table.Reset();
    CHECK_FALSE(table.Version(0x0000A869));
    CHECK_FALSE(table.Joined(0x0000A869));
    update = table.OnHello(0x0000A869, "192.168.0.105", SampleHello(true, 2),
                           1, kT0);
    CHECK_FALSE(update.log);
    CHECK(Exchange(table, 0x0000A869, 40, kT0).empty());

    const std::string text = xam::XNetVersionNoticeText(notices[0]);
    CHECK(text.find("192.168.0.105") != std::string::npos);
    CHECK(text.find("v2") != std::string::npos);
    CHECK(text.find("v1") != std::string::npos);
    CHECK(text.find("macXenos 1.1+120") != std::string::npos);
    CHECK(text.find("refuse") == std::string::npos);
    CHECK(xam::XNetVersionLogLine(notices[0]).find("Update both") !=
          std::string::npos);
  }
  SECTION("another peer at the same other version is its own") {
    update = table.OnHello(0x0000A86A, "192.168.0.106", SampleHello(true, 2),
                           1, kT0);
    CHECK(update.log);
    CHECK(Exchange(table, 0x0000A86A, 20, kT0).size() == 1);
  }
}

TEST_CASE("XNet peer versions: XNetConnect is a join",
          "[kernel][xnet_protocol]") {
  XNetPeerVersionTable table;
  SECTION("the version is already known") {
    REQUIRE(table.OnSession(0x0000A869, "192.168.0.105", kT0));
    CHECK(table.OnHello(0x0000A869, "192.168.0.105", SampleHello(true, 2), 1,
                        kT0)
              .log);
    CHECK_FALSE(table.Joined(0x0000A869));
    auto join = table.OnConnect(0x0000A869, kT0, 1);
    CHECK(join.joined_now);
    REQUIRE(join.notice);
    CHECK(join.notice->peer_version == 2);
    // Connecting again (Halo 3 does, every few seconds in a lobby): quiet.
    join = table.OnConnect(0x0000A869, kT0, 1);
    CHECK_FALSE(join.joined_now);
    CHECK_FALSE(join.notice);
    CHECK(Exchange(table, 0x0000A869, 40, kT0).empty());
  }
  SECTION("the answer arrives just after the connect") {
    // Halo 3's joiner maps the host (hello sent) and connects in the same
    // instant; the reply comes a millisecond later.
    REQUIRE(table.OnSession(0x0000A869, "192.168.0.105", kT0));
    auto join = table.OnConnect(0x0000A869, kT0, 1);
    CHECK(join.joined_now);
    CHECK_FALSE(join.notice);
    const auto update = table.OnHello(0x0000A869, "192.168.0.105",
                                      SampleHello(true, 2), 1, kT0);
    CHECK(update.log);
    CHECK(update.notice);
  }
  SECTION("a matching peer") {
    table.OnHello(0x0000A869, "192.168.0.105", SampleHello(true, 1), 1, kT0);
    const auto join = table.OnConnect(0x0000A869, kT0, 1);
    CHECK(join.joined_now);
    CHECK_FALSE(join.notice);
  }
  SECTION("refused") {
    table.OnHello(0x0000A869, "192.168.0.105", SampleHello(true, 2), 1, kT0,
                  xam::XNetVersionPolicy::kRefuse);
    const auto join = table.OnConnect(0x0000A869, kT0, 1,
                                      xam::XNetVersionPolicy::kRefuse);
    REQUIRE(join.notice);
    CHECK(join.notice->refused);
  }
}

TEST_CASE("XNet peer versions: an unanswered join with another version",
          "[kernel][xnet_protocol]") {
  // A peer that refuses us (xnet_version_mismatch = refuse on its side)
  // never answers: the joiner's attempt is one-way, and warn shows it too.
  XNetPeerVersionTable table;
  table.OnHello(0x0000A869, "192.168.0.105", SampleHello(true, 2), 1, kT0);
  int notices = 0;
  for (uint32_t i = 0; i < XNetPeerVersionTable::kJoinAttemptDatagrams; ++i) {
    auto traffic = table.OnTraffic(0x0000A869, true, kT0, 1);
    CHECK(traffic.deliver);
    if (traffic.notice) {
      ++notices;
      CHECK_FALSE(traffic.notice->refused);
    }
  }
  CHECK(notices == 1);
  CHECK(table.Joined(0x0000A869));
  // A peer at our version that does not answer is no join.
  table.OnHello(0x0000A86A, "192.168.0.106", SampleHello(true, 1), 1, kT0);
  for (int i = 0; i < 100; ++i) {
    CHECK_FALSE(table.OnTraffic(0x0000A86A, true, kT0, 1).notice);
  }
  CHECK_FALSE(table.Joined(0x0000A86A));
}

TEST_CASE("XNet peer versions: a version learned after the join is shown then",
          "[kernel][xnet_protocol]") {
  XNetPeerVersionTable table;
  // Gears of War's host: the joiner's packets start the check and the
  // session at once.
  REQUIRE(table.OnSession(0x0000A869, "192.168.0.105", kT0));
  CHECK(Exchange(table, 0x0000A869, 20, kT0).empty());
  CHECK(table.Joined(0x0000A869));
  SECTION("a late versioned hello") {
    const auto update = table.OnHello(0x0000A869, "192.168.0.105",
                                      SampleHello(true, 2), 1, kT0);
    CHECK(update.log);
    REQUIRE(update.notice);
    CHECK(update.notice->peer_version == 2);
  }
  SECTION("a silent peer, at the end of its grace period") {
    const auto updates = table.Expire(kT0 + XNetPeerVersionTable::kGrace, 1);
    REQUIRE(updates.size() == 1);
    REQUIRE(updates[0].notice);
    CHECK(updates[0].notice->source == Source::kSilent);
    CHECK(updates[0].notice->peer_version == 0);
  }
}

TEST_CASE("XNet peer versions: version 0 peers", "[kernel][xnet_protocol]") {
  SECTION("an unversioned hello is version 0 at once") {
    XNetPeerVersionTable table;
    const auto update = table.OnHello(0x00FF5801, "192.168.0.105 (copy 1)",
                                      SampleHello(false), 1, kT0);
    REQUIRE(update.log);
    CHECK_FALSE(update.notice);
    CHECK(update.log->peer_version == 0);
    CHECK(update.log->source == Source::kUnversionedHello);
    CHECK(xam::XNetVersionNoticeText(*update.log).find("early 1.2") !=
          std::string::npos);
  }
  SECTION("a session with no hello becomes version 0 after the grace period") {
    XNetPeerVersionTable table;
    REQUIRE(table.OnSession(0x00FF5801, "192.168.0.105 (copy 1)", kT0));
    CHECK_FALSE(table.Version(0x00FF5801));
    CHECK(table.Expire(kT0 + std::chrono::seconds(1), 1).empty());
    auto updates = table.Expire(kT0 + XNetPeerVersionTable::kGrace, 1);
    REQUIRE(updates.size() == 1);
    REQUIRE(updates[0].log);
    CHECK_FALSE(updates[0].notice);  // no game joined it yet
    CHECK(updates[0].log->peer == "192.168.0.105 (copy 1)");
    CHECK(updates[0].log->peer_version == 0);
    CHECK(updates[0].log->source == Source::kSilent);
    CHECK(xam::XNetVersionNoticeText(*updates[0].log)
              .find("sent no version") != std::string::npos);
    CHECK(table.Version(0x00FF5801) == 0u);
    // Once only.
    CHECK(table.Expire(kT0 + std::chrono::seconds(30), 1).empty());
    CHECK_FALSE(table.OnSession(0x00FF5801, "", kT0));
    // A late hello from the same build stays quiet (already logged at v0).
    auto update =
        table.OnHello(0x00FF5801, "", SampleHello(false), 1, kT0);
    CHECK_FALSE(update.log);
    // A hello at our version records it without anything to tell.
    update = table.OnHello(0x00FF5801, "", SampleHello(true, 1), 1, kT0);
    CHECK_FALSE(update.log);
    CHECK_FALSE(update.notice);
    CHECK(table.Version(0x00FF5801) == 1u);
  }
  SECTION("a silent peer is asked once more before it counts as version 0") {
    XNetPeerVersionTable table;
    REQUIRE(table.OnSession(0x00FF5802, "192.168.0.105 (copy 2)", kT0));
    CHECK(table.DueForResend(kT0).empty());
    const auto resend = table.DueForResend(kT0 + XNetPeerVersionTable::kResend);
    REQUIRE(resend.size() == 1);
    CHECK(resend[0] == 0x00FF5802u);
    // Once per grace period.
    CHECK(table.DueForResend(kT0 + std::chrono::seconds(2)).empty());
    // The answer to the second hello arrives in time: no version 0.
    CHECK_FALSE(table.OnHello(0x00FF5802, "", SampleHello(true, 1), 1,
                              kT0 + std::chrono::seconds(2))
                    .log);
    CHECK(table.Expire(kT0 + std::chrono::seconds(10), 1).empty());
    CHECK(table.Version(0x00FF5802) == 1u);
    // A peer that answered at once is never asked again.
    REQUIRE(table.OnSession(0x00FF5803, "192.168.0.105 (copy 3)", kT0));
    CHECK_FALSE(
        table.OnHello(0x00FF5803, "", SampleHello(true, 1), 1, kT0).log);
    CHECK(table.DueForResend(kT0 + std::chrono::seconds(2)).empty());
  }
  SECTION("a copy that advertises 0 itself sees no difference with v0") {
    XNetPeerVersionTable table;
    REQUIRE(table.OnSession(0x00FF5801, "x", kT0));
    CHECK(table.Expire(kT0 + std::chrono::seconds(5), 0).empty());
    CHECK(table.Version(0x00FF5801) == 0u);
  }
}

TEST_CASE("XNet version mismatch policy: warn never touches traffic",
          "[kernel][xnet_protocol]") {
  using xam::XNetVersionPolicy;
  XNetPeerVersionTable table;
  REQUIRE(table.OnSession(0x0000A869, "192.168.0.105", kT0));
  int delivered = 0;
  // Pending, then known at another version: every datagram goes through.
  Exchange(table, 0x0000A869, 4, kT0, 1, XNetVersionPolicy::kWarn, &delivered);
  table.OnHello(0x0000A869, "192.168.0.105", SampleHello(true, 2), 1, kT0);
  Exchange(table, 0x0000A869, 30, kT0, 1, XNetVersionPolicy::kWarn,
           &delivered);
  CHECK(delivered == 68);
  const auto traffic = table.OnTraffic(0x0000A869, true, kT0, 1);
  CHECK(traffic.deliver);
  CHECK(traffic.drop == XNetPeerVersionTable::Drop::kNone);
}

TEST_CASE("XNet version mismatch policy: refuse", "[kernel][xnet_protocol]") {
  using xam::XNetVersionPolicy;
  constexpr auto kRefuse = XNetVersionPolicy::kRefuse;
  XNetPeerVersionTable table;

  SECTION("a peer at our version plays") {
    REQUIRE(table.OnSession(0x00FF5802, "192.168.0.105 (copy 2)", kT0));
    table.OnHello(0x00FF5802, "", SampleHello(true, 1), 1, kT0, kRefuse);
    int delivered = 0;
    CHECK(Exchange(table, 0x00FF5802, 20, kT0, 1, kRefuse, &delivered)
              .empty());
    CHECK(delivered == 40);
    CHECK(table.Joined(0x00FF5802));
  }
  SECTION("a peer at another version gets no traffic either way") {
    REQUIRE(table.OnSession(0x0000A869, "192.168.0.105", kT0));
    const auto update = table.OnHello(0x0000A869, "192.168.0.105",
                                      SampleHello(true, 2), 1, kT0, kRefuse);
    REQUIRE(update.log);
    CHECK(update.log->refused);
    CHECK(xam::XNetVersionLogLine(*update.log).find("refuse") !=
          std::string::npos);
    CHECK_FALSE(update.notice);  // browsing: logged only
    auto first = table.OnTraffic(0x0000A869, true, kT0, 1, kRefuse);
    CHECK_FALSE(first.deliver);
    CHECK(first.drop == XNetPeerVersionTable::Drop::kMismatch);
    CHECK(first.first_drop);
    auto inbound = table.OnTraffic(0x0000A869, false, kT0, 1, kRefuse);
    CHECK_FALSE(inbound.deliver);
    CHECK_FALSE(inbound.first_drop);
    // The first refused datagram was the join attempt (no title sends
    // secure game datagrams to a peer it only lists): one notice.
    REQUIRE(first.notice);
    CHECK(first.joined_now);
    CHECK(first.one_way);
    CHECK(first.notice->refused);
    CHECK(xam::XNetVersionNoticeTitle(*first.notice).find("refused") !=
          std::string::npos);
    CHECK(xam::XNetVersionNoticeText(*first.notice).find("cannot join") !=
          std::string::npos);
    CHECK_FALSE(inbound.notice);
    for (int i = 0; i < 40; ++i) {
      auto t = table.OnTraffic(0x0000A869, true, kT0, 1, kRefuse);
      CHECK_FALSE(t.deliver);
      CHECK_FALSE(t.notice);
    }
  }
  SECTION("the host side of a refused join: one-way inbound") {
    // Halo 3's joiner sends ~10 datagrams before it gives up.
    table.OnHello(0x0000A869, "192.168.0.105", SampleHello(true, 2), 1, kT0,
                  kRefuse);
    int notices = 0;
    for (int i = 0; i < 10; ++i) {
      auto t = table.OnTraffic(0x0000A869, false, kT0, 1, kRefuse);
      CHECK_FALSE(t.deliver);
      notices += t.notice ? 1 : 0;
    }
    CHECK(notices == 1);
  }
  SECTION("traffic is held while the version check runs") {
    REQUIRE(table.OnSession(0x0000A869, "192.168.0.105", kT0));
    auto held = table.OnTraffic(0x0000A869, false, kT0, 1, kRefuse);
    CHECK_FALSE(held.deliver);
    CHECK(held.drop == XNetPeerVersionTable::Drop::kPending);
    CHECK(held.first_drop);
    CHECK_FALSE(held.notice);
    SECTION("a matching answer releases it") {
      table.OnHello(0x0000A869, "", SampleHello(true, 1), 1, kT0, kRefuse);
      CHECK(table.OnTraffic(0x0000A869, false, kT0, 1, kRefuse).deliver);
    }
    SECTION("a silent peer is version 0 and refused") {
      // A join that started in the grace period never got through.
      int delivered = 0;
      CHECK(Exchange(table, 0x0000A869, 20, kT0, 1, kRefuse, &delivered)
                .empty());
      CHECK(delivered == 0);
      const auto updates =
          table.Expire(kT0 + XNetPeerVersionTable::kGrace, 1, kRefuse);
      REQUIRE(updates.size() == 1);
      REQUIRE(updates[0].notice);
      CHECK(updates[0].notice->refused);
      CHECK(updates[0].notice->peer_version == 0);
      auto later = table.OnTraffic(0x0000A869, true,
                                   kT0 + std::chrono::seconds(4), 1, kRefuse);
      CHECK_FALSE(later.deliver);
      CHECK(later.drop == XNetPeerVersionTable::Drop::kMismatch);
      CHECK_FALSE(later.notice);  // shown once, at the end of the grace
    }
  }
  SECTION("a peer no check could start for is not held") {
    // e.g. --xnet_peer_hello=false: nothing to decide on.
    CHECK(table.OnTraffic(0x0000A869, true, kT0, 1, kRefuse).deliver);
    CHECK_FALSE(table.Tracking(0x0000A869));
  }
}

TEST_CASE("XNet version mismatch policy setting",
          "[kernel][xnet_protocol]") {
  using xam::XNetVersionPolicy;
  bool known = false;
  CHECK(xam::ParseXNetVersionPolicy("warn", &known) ==
        XNetVersionPolicy::kWarn);
  CHECK(known);
  CHECK(xam::ParseXNetVersionPolicy("refuse", &known) ==
        XNetVersionPolicy::kRefuse);
  CHECK(known);
  CHECK(xam::ParseXNetVersionPolicy("Refuse", &known) ==
        XNetVersionPolicy::kRefuse);
  CHECK(xam::ParseXNetVersionPolicy("block", &known) ==
        XNetVersionPolicy::kWarn);
  CHECK_FALSE(known);
  CHECK(xam::ParseXNetVersionPolicy("", &known) == XNetVersionPolicy::kWarn);
  CHECK(std::string(xam::XNetVersionPolicyName(XNetVersionPolicy::kRefuse)) ==
        "refuse");
  // The default.
  CHECK(xam::XNetVersionMismatchPolicy() == XNetVersionPolicy::kWarn);
}

TEST_CASE("XNet advertised version follows the test override",
          "[kernel][xnet_protocol]") {
  const int32_t saved = cvars::xnet_protocol_version_override;
  cvars::xnet_protocol_version_override = -1;
  CHECK(xam::XNetAdvertisedProtocolVersion() ==
        xam::kXNetMacXenosProtocolVersion);
  cvars::xnet_protocol_version_override = 2;
  CHECK(xam::XNetAdvertisedProtocolVersion() == 2);
  cvars::xnet_protocol_version_override = 0;
  CHECK(xam::XNetAdvertisedProtocolVersion() == 0);
  cvars::xnet_protocol_version_override = 70000;  // out of range: ignored
  CHECK(xam::XNetAdvertisedProtocolVersion() ==
        xam::kXNetMacXenosProtocolVersion);
  cvars::xnet_protocol_version_override = saved;
  CHECK_FALSE(xam::XNetLocalBuildName().empty());
}

TEST_CASE("XNet session keys: a session's key is found until deleted",
          "[kernel][xnet_protocol]") {
  XNetSessionKeys keys;
  const XNetSessionKeys::Id host_id = {0x00, 0x0C, 0xA2, 0x35,
                                       0x38, 0x1B, 0xF0, 0x92};
  XNetSessionKeys::Key key{};
  key[0] = 0x5A;
  CHECK_FALSE(keys.Find(host_id));
  keys.Note(host_id, key);
  REQUIRE(keys.Find(host_id));
  CHECK((*keys.Find(host_id))[0] == 0x5A);
  // Never lent to XNet: deleting the session asks nothing to be dropped.
  CHECK_FALSE(keys.Forget());
  CHECK_FALSE(keys.Find(host_id));
  CHECK(keys.live_sessions() == 0);
}

TEST_CASE("XNet session keys: a zero session ID is ignored",
          "[kernel][xnet_protocol]") {
  XNetSessionKeys keys;
  keys.Note(XNetSessionKeys::Id{}, XNetSessionKeys::Key{});
  CHECK(keys.live_sessions() == 0);
  CHECK_FALSE(keys.Find(XNetSessionKeys::Id{}));
}

TEST_CASE("XNet session keys: a lent key is dropped with its session",
          "[kernel][xnet_protocol]") {
  XNetSessionKeys keys;
  const XNetSessionKeys::Id a = {1, 2, 3, 4, 5, 6, 7, 8};
  const XNetSessionKeys::Id b = {9, 9, 9, 9, 9, 9, 9, 9};
  // Shadowrun: hosts a session, deletes it, then joins another.
  keys.Note(a, {});
  keys.MarkPromoted(a);
  auto dropped = keys.Forget();
  REQUIRE(dropped);
  CHECK(*dropped == a);
  CHECK_FALSE(keys.IsPromoted(a));
  keys.Note(b, {});
  keys.MarkPromoted(b);
  // Two live sessions with the same ID: the key stays until both are gone.
  keys.Note(b, {});
  CHECK_FALSE(keys.Forget());
  CHECK(keys.IsPromoted(b));
  REQUIRE(keys.Forget());
  CHECK(keys.live_sessions() == 0);
}

TEST_CASE("XNet session keys: a key the title registers itself is its own",
          "[kernel][xnet_protocol]") {
  XNetSessionKeys keys;
  const XNetSessionKeys::Id a = {1, 1, 1, 1, 1, 1, 1, 1};
  keys.Note(a, {});
  keys.MarkPromoted(a);
  keys.ReleasePromoted(a);  // XNetRegisterKey / XNetUnregisterKey
  CHECK_FALSE(keys.Forget());
  keys.Note(a, {});
  keys.MarkPromoted(a);
  keys.Clear();  // XNetCleanup
  CHECK(keys.live_sessions() == 0);
  CHECK_FALSE(keys.IsPromoted(a));
}

TEST_CASE("XNet game tag encodes title, sender and sequence",
          "[kernel][xnet_protocol][xnet_isolation]") {
  xam::XNetGameTag tag;
  tag.title_id = 0x4D5307E6u;  // Halo 3
  tag.sender = 0x12345678u;
  tag.sequence = 0xFFFFFFFEu;
  uint8_t wire[xam::kXNetGameTagSize + 4] = {};
  xam::EncodeXNetGameTag(tag, wire);
  const uint8_t expected[xam::kXNetGameTagSize] = {
      'X',  'G',  2,    0,    0x4D, 0x53, 0x07, 0xE6,
      0x12, 0x34, 0x56, 0x78, 0xFF, 0xFF, 0xFF, 0xFE};
  CHECK(std::memcmp(wire, expected, sizeof(expected)) == 0);
  xam::XNetGameTag back;
  REQUIRE(xam::DecodeXNetGameTag(wire, sizeof(wire), &back));
  CHECK(back.title_id == tag.title_id);
  CHECK(back.sender == tag.sender);
  CHECK(back.sequence == tag.sequence);
  // Too short, another magic or tag version, or sender 0: not a tag (a v1
  // copy's game payload).
  CHECK_FALSE(xam::DecodeXNetGameTag(wire, xam::kXNetGameTagSize - 1,
                                     nullptr));
  wire[1] = 'Q';
  CHECK_FALSE(xam::DecodeXNetGameTag(wire, sizeof(wire), nullptr));
  wire[1] = 'G';
  wire[2] = 1;
  CHECK_FALSE(xam::DecodeXNetGameTag(wire, sizeof(wire), nullptr));
  wire[2] = 2;
  std::memset(wire + 8, 0, 4);
  CHECK_FALSE(xam::DecodeXNetGameTag(wire, sizeof(wire), nullptr));
}

TEST_CASE("XNet v2 hello names the title and stays readable by v1",
          "[kernel][xnet_protocol][xnet_isolation]") {
  XNetHello hello = SampleHello(true, 2);
  hello.title_id = 0x4D530808u;  // Halo Wars
  const auto msg = EncodeXNetHello(hello);
  CHECK(msg.size() == xam::kXNetLegacyHelloSize +
                          xam::kXNetHelloExtensionHeaderSize +
                          hello.build.size() + xam::kXNetHelloV2TailSize);
  XNetHello back;
  REQUIRE(DecodeXNetHello(msg.data(), msg.size(), &back));
  CHECK(back.protocol_version == 2u);
  CHECK(back.build == hello.build);
  CHECK(back.has_v2_tail);
  CHECK(back.title_id == 0x4D530808u);
  // A v1 build reads the extension header and the build name only; the tail
  // after them changes nothing it reads.
  const uint8_t* ext = msg.data() + xam::kXNetLegacyHelloSize;
  CHECK(std::memcmp(ext, "XMXV", 4) == 0);
  CHECK(((ext[4] << 8) | ext[5]) == 2);
  CHECK(ext[7] == hello.build.size());
  CHECK(std::string(reinterpret_cast<const char*>(ext + 8), ext[7]) ==
        hello.build);
  // A v1 hello has no tail.
  const auto v1 = EncodeXNetHello(SampleHello(true, 1));
  REQUIRE(DecodeXNetHello(v1.data(), v1.size(), &back));
  CHECK_FALSE(back.has_v2_tail);
  CHECK(back.title_id == 0u);
}

TEST_CASE("XNet versions 2 and 1 can't play together",
          "[kernel][xnet_protocol][xnet_isolation]") {
  CHECK(xam::XNetVersionsCanPlay(2, 2));
  CHECK(xam::XNetVersionsCanPlay(2, 3));
  CHECK(xam::XNetVersionsCanPlay(1, 0));
  CHECK_FALSE(xam::XNetVersionsCanPlay(2, 1));
  CHECK_FALSE(xam::XNetVersionsCanPlay(0, 2));

  XNetPeerVersionTable table;
  XNetHello hello = SampleHello(true, 1);
  table.OnConnect(0x00A80069u, kT0, 2);
  const auto update = table.OnHello(0x00A80069u, "192.168.0.105", hello, 2,
                                    kT0);
  REQUIRE(update.notice);
  CHECK(xam::XNetVersionNoticeTitle(*update.notice) ==
        "System Link: macXenos versions can't play together");
  const std::string text = xam::XNetVersionNoticeText(*update.notice);
  CHECK(text.find("v1") != std::string::npos);
  CHECK(text.find("can't play together") != std::string::npos);
  CHECK(xam::XNetVersionLogLine(*update.notice).find("can't play together") !=
        std::string::npos);

  // v2 against a future v3: a plain difference, as before.
  XNetPeerVersionTable later;
  later.OnConnect(0x00A80050u, kT0, 2);
  const auto v3 = later.OnHello(0x00A80050u, "192.168.0.80",
                                SampleHello(true, 3), 2, kT0);
  REQUIRE(v3.notice);
  CHECK(xam::XNetVersionNoticeTitle(*v3.notice) ==
        "System Link: different macXenos version");

  // An older peer known only from its untagged datagrams.
  const std::string older =
      xam::XNetOlderPeerNoticeText("192.168.0.105", 0, 2);
  CHECK(older.find("v1 or earlier") != std::string::npos);
  CHECK(older.find("can't play together") != std::string::npos);
  CHECK(older.find("uses an older System Link networking version") !=
        std::string::npos);
  CHECK(xam::XNetOlderPeerNoticeText("192.168.0.105", 1, 2)
            .find("uses System Link networking v1;") != std::string::npos);
}

namespace {
xam::XNetLanIdentity Identity(uint32_t ip, uint8_t mac_tail,
                              const char* name = "en0") {
  xam::XNetLanIdentity identity;
  identity.ip = ip;
  identity.mac = {0x02, 0x58, 0xC0, 0xA8, 0x00, mac_tail};
  identity.interface_name = name;
  return identity;
}
}  // namespace

TEST_CASE("XNet LAN identity: a DHCP address change is noticed",
          "[kernel][xnet_protocol][xnet_identity]") {
  using Kind = xam::XNetLanIdentityTracker::Change::Kind;
  xam::XNetLanIdentityTracker tracker;
  // First reading: recorded, nothing to report.
  CHECK_FALSE(tracker.Update(Identity(0xC0A80059u, 0x59)));  // .89
  CHECK(tracker.current().ip == 0xC0A80059u);
  // The same address again (another interface name only): nothing.
  CHECK_FALSE(tracker.Update(Identity(0xC0A80059u, 0x59, "en1")));
  // The M4 Pro's rotating private Wi-Fi address: .89 -> .240.
  auto change = tracker.Update(Identity(0xC0A800F0u, 0xF0));
  REQUIRE(change);
  CHECK(change->kind == Kind::kChanged);
  CHECK(change->before.ip == 0xC0A80059u);
  CHECK(change->after.ip == 0xC0A800F0u);
  CHECK(change->previous_lan_ip == 0xC0A80059u);
  // A title may still hold the old XNADDR: it is still this Mac's.
  CHECK(tracker.WasOwn(0xC0A80059u, Identity(0xC0A80059u, 0x59).mac));
  CHECK_FALSE(tracker.WasOwn(0xC0A80059u, Identity(0, 0xF0).mac));
  CHECK_FALSE(tracker.WasOwn(0xC0A80069u, Identity(0, 0x69).mac));
  // And back.
  change = tracker.Update(Identity(0xC0A80059u, 0x59));
  REQUIRE(change);
  CHECK(change->previous_lan_ip == 0xC0A800F0u);
}

TEST_CASE("XNet LAN identity: the network goes away and comes back",
          "[kernel][xnet_protocol][xnet_identity]") {
  using Kind = xam::XNetLanIdentityTracker::Change::Kind;
  xam::XNetLanIdentityTracker tracker;
  tracker.Update(Identity(0xC0A80059u, 0x59));
  // No interface: macXenos reports 127.0.0.1.
  auto lost = tracker.Update(Identity(0x7F000001u, 0x01, "none"));
  REQUIRE(lost);
  CHECK(lost->kind == Kind::kLost);
  CHECK(lost->previous_lan_ip == 0u);
  // Still nothing: no second report.
  CHECK_FALSE(tracker.Update(Identity(0x7F000001u, 0x01, "none")));
  SECTION("back at the same address: nothing for peers to follow") {
    auto back = tracker.Update(Identity(0xC0A80059u, 0x59));
    REQUIRE(back);
    CHECK(back->kind == Kind::kBack);
    CHECK(back->previous_lan_ip == 0u);
  }
  SECTION("back at another address: peers follow it from the old one") {
    auto back = tracker.Update(Identity(0xC0A800F0u, 0xF0));
    REQUIRE(back);
    CHECK(back->kind == Kind::kBack);
    CHECK(back->previous_lan_ip == 0xC0A80059u);
  }
}

TEST_CASE("XNet moved hosts: traffic follows a peer's new address",
          "[kernel][xnet_protocol][xnet_identity]") {
  xam::XNetMovedHosts moved;
  CHECK(moved.Resolve(0xC0A80059u) == 0xC0A80059u);
  moved.Note(0xC0A80059u, 0xC0A800F0u);  // .89 -> .240
  CHECK(moved.Resolve(0xC0A80059u) == 0xC0A800F0u);
  CHECK(moved.Resolve(0xC0A800F0u) == 0xC0A800F0u);
  moved.Note(0xC0A800F0u, 0xC0A80077u);  // and on to .119
  CHECK(moved.Resolve(0xC0A80059u) == 0xC0A80077u);
  CHECK(moved.Resolve(0xC0A800F0u) == 0xC0A80077u);
  // Back to .89: nothing resolves away from it, the others follow.
  moved.Note(0xC0A80077u, 0xC0A80059u);
  CHECK(moved.Resolve(0xC0A80059u) == 0xC0A80059u);
  CHECK(moved.Resolve(0xC0A800F0u) == 0xC0A80059u);
  CHECK(moved.Resolve(0xC0A80077u) == 0xC0A80059u);
  moved.Note(0, 0xC0A80059u);  // ignored
  moved.Clear();
  CHECK(moved.empty());
}

TEST_CASE("XNet v2 hello carries the previous address",
          "[kernel][xnet_protocol][xnet_identity]") {
  XNetHello hello = SampleHello(true, 2);
  hello.title_id = 0x4D5307E6u;
  hello.previous_ip = 0xC0A80059u;
  const auto msg = EncodeXNetHello(hello);
  XNetHello back;
  REQUIRE(DecodeXNetHello(msg.data(), msg.size(), &back));
  CHECK(back.previous_ip == 0xC0A80059u);
  CHECK(back.title_id == 0x4D5307E6u);
}

TEST_CASE("XNet duplicate filter drops a datagram's second copy",
          "[kernel][xnet_protocol][xnet_duplicates]") {
  xam::XNetDuplicateFilter filter;
  CHECK_FALSE(filter.Seen(7, 100));
  filter.Accept(7, 100);
  CHECK(filter.Seen(7, 100));
  CHECK_FALSE(filter.Seen(8, 100));  // another sender
  CHECK_FALSE(filter.Seen(7, 101));  // the next datagram
  filter.Accept(7, 102);
  CHECK(filter.Seen(7, 100));
  CHECK_FALSE(filter.Seen(7, 101));  // late, not yet seen: delivered
  filter.Accept(7, 101);
  CHECK(filter.Seen(7, 101));
  // Older than the window: can't tell, delivered.
  filter.Accept(7, 102 + xam::XNetDuplicateFilter::kWindow);
  CHECK_FALSE(filter.Seen(7, 100));
  // Sequence numbers wrap.
  filter.Accept(9, 0xFFFFFFFFu);
  filter.Accept(9, 1);
  CHECK(filter.Seen(9, 0xFFFFFFFFu));
  CHECK(filter.Seen(9, 1));
  CHECK_FALSE(filter.Seen(9, 0));
  // Many senders: the least recently used go.
  for (uint32_t sender = 100;
       sender < 100 + xam::XNetDuplicateFilter::kMaxSenders; ++sender) {
    filter.Accept(sender, 1);
  }
  CHECK_FALSE(filter.Seen(8, 100));
  CHECK(filter.Seen(100 + xam::XNetDuplicateFilter::kMaxSenders - 1, 1));
}

TEST_CASE("XNet connect status: a peer heard from is connected",
          "[kernel][xnet_protocol]") {
  using xam::XNetConnectStatusFor;
  // Hardware corpus: an address XNet doesn't know reads LOST, a looked-up
  // peer before any connection IDLE.
  CHECK(XNetConnectStatusFor(false, 0, false, true) ==
        xam::kXNetConnectStatusLost);
  CHECK(XNetConnectStatusFor(true, xam::kXNetConnectStatusIdle, false, true) ==
        xam::kXNetConnectStatusIdle);
  CHECK(XNetConnectStatusFor(true, xam::kXNetConnectStatusConnected, false,
                             true) == xam::kXNetConnectStatusConnected);
  // Secure traffic from the peer: connected, looked up or not (Far Cry 2's
  // host checks a joiner it never looked up).
  CHECK(XNetConnectStatusFor(false, 0, true, true) ==
        xam::kXNetConnectStatusConnected);
  CHECK(XNetConnectStatusFor(true, xam::kXNetConnectStatusIdle, true, true) ==
        xam::kXNetConnectStatusConnected);
  CHECK(XNetConnectStatusFor(true, xam::kXNetConnectStatusPending, true,
                             true) == xam::kXNetConnectStatusConnected);
  // --xnet_connect_status_from_traffic=false: traffic counts for nothing.
  CHECK(XNetConnectStatusFor(false, 0, true, false) ==
        xam::kXNetConnectStatusLost);
  CHECK(XNetConnectStatusFor(true, xam::kXNetConnectStatusIdle, true, false) ==
        xam::kXNetConnectStatusIdle);
}

TEST_CASE("XNet WSAEventSelect: which conditions make a socket ready",
          "[kernel][xnet_protocol]") {
  using namespace xam;
  CHECK(XNetEventSelectWantsIn(kXNetFdRead));
  CHECK(XNetEventSelectWantsIn(kXNetFdAccept));
  CHECK(XNetEventSelectWantsIn(kXNetFdClose));
  CHECK_FALSE(XNetEventSelectWantsIn(kXNetFdWrite | kXNetFdConnect));
  CHECK(XNetEventSelectWantsOut(kXNetFdWrite));
  CHECK(XNetEventSelectWantsOut(kXNetFdConnect));
  CHECK_FALSE(XNetEventSelectWantsOut(kXNetFdRead));
  // FD_READ: data waiting, not merely writable (Crackdown's TCP socket is
  // always writable).
  CHECK(XNetEventSelectReady(kXNetFdRead, true, false, false));
  CHECK_FALSE(XNetEventSelectReady(kXNetFdRead, false, true, false));
  CHECK(XNetEventSelectReady(kXNetFdAccept, true, false, false));
  CHECK(XNetEventSelectReady(kXNetFdWrite, false, true, false));
  CHECK(XNetEventSelectReady(kXNetFdConnect, false, true, false));
  CHECK(XNetEventSelectReady(kXNetFdClose, false, false, true));
  CHECK_FALSE(XNetEventSelectReady(kXNetFdClose, true, false, false));
  CHECK_FALSE(XNetEventSelectReady(0, true, true, true));
}

TEST_CASE("XNet WSAEventSelect: a select re-arms the event",
          "[kernel][xnet_protocol]") {
  using xam::XNetEventSelectEventAction;
  // Ready: set, with or without re-arming.
  CHECK(XNetEventSelectEventAction(true, true) == std::optional<bool>(true));
  CHECK(XNetEventSelectEventAction(false, true) == std::optional<bool>(true));
  // Not ready: cleared (console), or left alone (--xnet_event_select_rearm
  // =false, the old behaviour that left Crackdown's event set for good).
  CHECK(XNetEventSelectEventAction(true, false) == std::optional<bool>(false));
  CHECK_FALSE(XNetEventSelectEventAction(false, false).has_value());
}

}  // namespace test
}  // namespace kernel
}  // namespace xe
