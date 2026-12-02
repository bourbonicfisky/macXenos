/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/xam/xnet_local_network.h"

#include "third_party/catch/include/catch.hpp"
#include "xenia/base/platform.h"

#ifndef XE_PLATFORM_WIN32
#include <cerrno>

#include <net/if.h>

namespace xe {
namespace kernel {
namespace test {

using xam::XNetHasLanInterface;
using xam::XNetInterfaceInfo;
using xam::XNetLanPath;
using xam::XNetLocalNetworkMonitor;
using Step = XNetLocalNetworkMonitor::Step;
using Probe = XNetLocalNetworkMonitor::Probe;

namespace {

constexpr uint32_t kBroadcast = 0xFFFFFFFFu;
constexpr uint32_t kLanPeer = 0xC0A80050u;  // 192.168.0.80
constexpr uint32_t kUp = IFF_UP | IFF_RUNNING | IFF_BROADCAST;

XNetInterfaceInfo Iface(const char* name, uint32_t flags, uint32_t ipv4) {
  XNetInterfaceInfo info;
  info.name = name;
  info.flags = flags;
  info.ipv4 = ipv4;
  return info;
}

Probe MakeProbe(bool lan, XNetLanPath path) {
  Probe probe;
  probe.lan_interface = lan;
  probe.path = path;
  return probe;
}

}  // namespace

TEST_CASE("Local Network check: which interfaces count as a LAN",
          "[kernel][xnet_local_network]") {
  // The M1 Max today: loopback, Wi-Fi and Ethernet up with addresses.
  CHECK(XNetHasLanInterface({Iface("lo0", IFF_UP | IFF_RUNNING | IFF_LOOPBACK,
                                   0x7F000001u),
                             Iface("en0", kUp, 0xC0A80014u),
                             Iface("en16", kUp, 0xC0A800F9u)}));
  // No network: only loopback has an IPv4 address.
  CHECK_FALSE(XNetHasLanInterface(
      {Iface("lo0", IFF_UP | IFF_RUNNING | IFF_LOOPBACK, 0x7F000001u)}));
  CHECK_FALSE(XNetHasLanInterface({}));
  // An interface that is down, or not running, does not count.
  CHECK_FALSE(XNetHasLanInterface({Iface("en0", IFF_UP, 0xC0A80014u)}));
  CHECK_FALSE(
      XNetHasLanInterface({Iface("en0", IFF_RUNNING | IFF_BROADCAST, 1)}));
  // A VPN tunnel alone is not a LAN.
  CHECK_FALSE(XNetHasLanInterface(
      {Iface("utun4", IFF_UP | IFF_RUNNING | IFF_POINTOPOINT, 0x0A000002u)}));
  // A cable between two Macs (self-assigned 169.254.x.x) is a LAN.
  CHECK(XNetHasLanInterface({Iface("en5", kUp, 0xA9FE1B2Au)}));
}

TEST_CASE("Local Network check: only EHOSTUNREACH to a LAN address starts it",
          "[kernel][xnet_local_network]") {
  XNetLocalNetworkMonitor monitor;
  const auto t0 = XNetLocalNetworkMonitor::Clock::now();
  // No route at all (a Mac without a network): never a permission question.
  CHECK_FALSE(monitor.OnSendFailure(ENETUNREACH, kBroadcast, t0));
  CHECK_FALSE(monitor.OnSendFailure(EHOSTDOWN, kLanPeer, t0));
  CHECK_FALSE(monitor.OnSendFailure(0, kLanPeer, t0));
  // Loopback (another copy on this Mac) is never blocked by the setting.
  CHECK_FALSE(monitor.OnSendFailure(EHOSTUNREACH, 0x7F000001u, t0));
  CHECK_FALSE(monitor.OnSendFailure(EHOSTUNREACH, 0, t0));
  // A peer's secure address whose mapping is gone (the peer just left).
  CHECK_FALSE(monitor.OnSendFailure(EHOSTUNREACH, 0x00A800F9u, t0));
  CHECK(monitor.OnSendFailure(EHOSTUNREACH, kBroadcast, t0));
  // One check at a time: later failed packets do not start another.
  CHECK(monitor.checking());
  CHECK_FALSE(monitor.OnSendFailure(EHOSTUNREACH, kLanPeer, t0));
}

TEST_CASE("Local Network check: a denial is confirmed, then shown once",
          "[kernel][xnet_local_network]") {
  XNetLocalNetworkMonitor monitor;
  auto now = XNetLocalNetworkMonitor::Clock::now();
  REQUIRE(monitor.OnSendFailure(EHOSTUNREACH, kBroadcast, now));
  auto verdict = monitor.OnProbe(MakeProbe(true, XNetLanPath::kDenied), now);
  CHECK(verdict.step == Step::kConfirmLater);
  CHECK_FALSE(monitor.noticed());
  now += XNetLocalNetworkMonitor::kConfirmDelay;
  verdict = monitor.OnProbe(MakeProbe(true, XNetLanPath::kDenied), now);
  CHECK(verdict.step == Step::kNotify);
  CHECK(monitor.noticed());
  CHECK_FALSE(monitor.checking());
  // Once per session: no further checks, however long the game keeps trying.
  now += std::chrono::minutes(10);
  CHECK_FALSE(monitor.OnSendFailure(EHOSTUNREACH, kBroadcast, now));
}

TEST_CASE("Local Network check: answering Allow at the prompt shows nothing",
          "[kernel][xnet_local_network]") {
  XNetLocalNetworkMonitor monitor;
  auto now = XNetLocalNetworkMonitor::Clock::now();
  REQUIRE(monitor.OnSendFailure(EHOSTUNREACH, kBroadcast, now));
  CHECK(monitor.OnProbe(MakeProbe(true, XNetLanPath::kDenied), now).step ==
        Step::kConfirmLater);
  now += XNetLocalNetworkMonitor::kConfirmDelay;
  const auto verdict =
      monitor.OnProbe(MakeProbe(true, XNetLanPath::kSatisfied), now);
  CHECK(verdict.step == Step::kDone);
  CHECK(verdict.reason == "not confirmed");
  CHECK_FALSE(monitor.noticed());
}

TEST_CASE("Local Network check: no notice without a network or a denial",
          "[kernel][xnet_local_network]") {
  auto now = XNetLocalNetworkMonitor::Clock::now();
  SECTION("no LAN interface (the path is not even asked)") {
    XNetLocalNetworkMonitor monitor;
    REQUIRE(monitor.OnSendFailure(EHOSTUNREACH, kBroadcast, now));
    // Denied with no LAN up: the setting is not what stops the game.
    const auto verdict =
        monitor.OnProbe(MakeProbe(false, XNetLanPath::kDenied), now);
    CHECK(verdict.step == Step::kDone);
    CHECK(verdict.reason == "no LAN interface");
    CHECK_FALSE(monitor.noticed());
  }
  SECTION("allowed: a peer that went away (ARP failed)") {
    XNetLocalNetworkMonitor monitor;
    REQUIRE(monitor.OnSendFailure(EHOSTUNREACH, kLanPeer, now));
    const auto verdict =
        monitor.OnProbe(MakeProbe(true, XNetLanPath::kSatisfied), now);
    CHECK(verdict.step == Step::kDone);
    CHECK(verdict.reason == "allowed");
    CHECK_FALSE(monitor.noticed());
    // That peer keeps failing: no new check before kRecheckInterval.
    CHECK_FALSE(monitor.OnSendFailure(EHOSTUNREACH, kLanPeer,
                                      now + std::chrono::seconds(1)));
    CHECK(monitor.OnSendFailure(
        EHOSTUNREACH, kLanPeer,
        now + XNetLocalNetworkMonitor::kRecheckInterval));
  }
  SECTION("no usable interface or no answer") {
    XNetLocalNetworkMonitor monitor;
    REQUIRE(monitor.OnSendFailure(EHOSTUNREACH, kBroadcast, now));
    CHECK(monitor.OnProbe(MakeProbe(true, XNetLanPath::kUnavailable), now)
              .step == Step::kDone);
    now += XNetLocalNetworkMonitor::kRecheckInterval;
    REQUIRE(monitor.OnSendFailure(EHOSTUNREACH, kBroadcast, now));
    CHECK(monitor.OnProbe(MakeProbe(true, XNetLanPath::kUnknown), now).step ==
          Step::kDone);
    CHECK_FALSE(monitor.noticed());
  }
}

TEST_CASE("Local Network check: turned off mid-session is caught later",
          "[kernel][xnet_local_network]") {
  XNetLocalNetworkMonitor monitor;
  auto now = XNetLocalNetworkMonitor::Clock::now();
  REQUIRE(monitor.OnSendFailure(EHOSTUNREACH, kLanPeer, now));
  CHECK(monitor.OnProbe(MakeProbe(true, XNetLanPath::kSatisfied), now).step ==
        Step::kDone);
  now += XNetLocalNetworkMonitor::kRecheckInterval;
  REQUIRE(monitor.OnSendFailure(EHOSTUNREACH, kBroadcast, now));
  CHECK(monitor.OnProbe(MakeProbe(true, XNetLanPath::kDenied), now).step ==
        Step::kConfirmLater);
  now += XNetLocalNetworkMonitor::kConfirmDelay;
  CHECK(monitor.OnProbe(MakeProbe(true, XNetLanPath::kDenied), now).step ==
        Step::kNotify);
}

TEST_CASE("Local Network notice names the setting",
          "[kernel][xnet_local_network]") {
  const std::string text = xam::XNetLocalNetworkNoticeText();
  CHECK(text.find("System Link") != std::string::npos);
  CHECK(text.find("Privacy & Security > Local Network") != std::string::npos);
  const std::string line = xam::XNetLocalNetworkLogLine(kBroadcast);
  CHECK(line.find("255.255.255.255") != std::string::npos);
  CHECK(line.find("local_network_denied") != std::string::npos);
}

TEST_CASE("Local Network path probe answers for loopback",
          "[kernel][xnet_local_network]") {
#if XE_PLATFORM_MAC
  // Loopback is never subject to the setting; no packet is sent.
  CHECK(xam::XNetProbeLanPath(0x7F000001u, 9,
                              std::chrono::milliseconds(2000)) ==
        XNetLanPath::kSatisfied);
#else
  CHECK(xam::XNetProbeLanPath(0x7F000001u, 9,
                              std::chrono::milliseconds(10)) ==
        XNetLanPath::kUnknown);
#endif
}

}  // namespace test
}  // namespace kernel
}  // namespace xe
#endif  // XE_PLATFORM_WIN32
