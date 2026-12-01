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
    v1.resize(v1.size() - 3);  // build name cut short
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
  CHECK_FALSE(table.OnHello(0x00FF5802, "192.168.0.105 (copy 2)",
                            SampleHello(true, 1), 1, kT0));
  CHECK(table.Version(0x00FF5802) == 1u);
  CHECK(table.SourceOf(0x00FF5802) == Source::kVersionedHello);
  // The hello cancelled the grace period: nothing turns into version 0.
  CHECK(table.Expire(kT0 + std::chrono::seconds(10), 1).empty());
  CHECK(table.Version(0x00FF5802) == 1u);
  // Already known: a later session asks for nothing.
  CHECK_FALSE(table.OnSession(0x00FF5802, "", kT0));
}

TEST_CASE("XNet peer versions: a mismatch is noticed once per peer",
          "[kernel][xnet_protocol]") {
  XNetPeerVersionTable table;
  auto notice = table.OnHello(0x0000A869, "192.168.0.105",
                              SampleHello(true, 2), 1, kT0);
  REQUIRE(notice);
  CHECK(notice->peer_version == 2);
  CHECK(notice->our_version == 1);
  CHECK(notice->source == Source::kVersionedHello);
  CHECK(notice->build == "1.1+120 (abc123456)");
  // The same peer again (reply, reconnect): no second notice.
  CHECK_FALSE(table.OnHello(0x0000A869, "192.168.0.105",
                            SampleHello(true, 2), 1, kT0));
  // Another peer at the same other version gets its own.
  CHECK(table.OnHello(0x0000A86A, "192.168.0.106", SampleHello(true, 2), 1,
                      kT0));
  // After XNetCleanup the same peer and version still stay quiet.
  table.Reset();
  CHECK_FALSE(table.Version(0x0000A869));
  CHECK_FALSE(table.OnHello(0x0000A869, "192.168.0.105",
                            SampleHello(true, 2), 1, kT0));

  const std::string text = xam::XNetVersionNoticeText(*notice);
  CHECK(text.find("192.168.0.105") != std::string::npos);
  CHECK(text.find("v2") != std::string::npos);
  CHECK(text.find("v1") != std::string::npos);
  CHECK(text.find("macXenos 1.1+120") != std::string::npos);
  CHECK(xam::XNetVersionLogLine(*notice).find("Update both") !=
        std::string::npos);
}

TEST_CASE("XNet peer versions: version 0 peers", "[kernel][xnet_protocol]") {
  SECTION("an unversioned hello is version 0 at once") {
    XNetPeerVersionTable table;
    auto notice = table.OnHello(0x00FF5801, "192.168.0.105 (copy 1)",
                                SampleHello(false), 1, kT0);
    REQUIRE(notice);
    CHECK(notice->peer_version == 0);
    CHECK(notice->source == Source::kUnversionedHello);
    CHECK(xam::XNetVersionNoticeText(*notice).find("early 1.2") !=
          std::string::npos);
  }
  SECTION("a session with no hello becomes version 0 after the grace period") {
    XNetPeerVersionTable table;
    REQUIRE(table.OnSession(0x00FF5801, "192.168.0.105 (copy 1)", kT0));
    CHECK_FALSE(table.Version(0x00FF5801));
    CHECK(table.Expire(kT0 + std::chrono::seconds(1), 1).empty());
    auto notices = table.Expire(kT0 + XNetPeerVersionTable::kGrace, 1);
    REQUIRE(notices.size() == 1);
    CHECK(notices[0].peer == "192.168.0.105 (copy 1)");
    CHECK(notices[0].peer_version == 0);
    CHECK(notices[0].source == Source::kSilent);
    CHECK(xam::XNetVersionNoticeText(notices[0]).find("sent no version") !=
          std::string::npos);
    CHECK(table.Version(0x00FF5801) == 0u);
    // Once only.
    CHECK(table.Expire(kT0 + std::chrono::seconds(30), 1).empty());
    CHECK_FALSE(table.OnSession(0x00FF5801, "", kT0));
    // A late hello from the same build stays quiet (already noticed at v0).
    CHECK_FALSE(table.OnHello(0x00FF5801, "", SampleHello(false), 1, kT0));
    // A hello at our version records it without a notice.
    CHECK_FALSE(table.OnHello(0x00FF5801, "", SampleHello(true, 1), 1, kT0));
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
                              kT0 + std::chrono::seconds(2)));
    CHECK(table.Expire(kT0 + std::chrono::seconds(10), 1).empty());
    CHECK(table.Version(0x00FF5802) == 1u);
    // A peer that answered at once is never asked again.
    REQUIRE(table.OnSession(0x00FF5803, "192.168.0.105 (copy 3)", kT0));
    CHECK_FALSE(table.OnHello(0x00FF5803, "", SampleHello(true, 1), 1, kT0));
    CHECK(table.DueForResend(kT0 + std::chrono::seconds(2)).empty());
  }
  SECTION("a copy that advertises 0 itself sees no difference with v0") {
    XNetPeerVersionTable table;
    REQUIRE(table.OnSession(0x00FF5801, "x", kT0));
    CHECK(table.Expire(kT0 + std::chrono::seconds(5), 0).empty());
    CHECK(table.Version(0x00FF5801) == 0u);
  }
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

}  // namespace test
}  // namespace kernel
}  // namespace xe
