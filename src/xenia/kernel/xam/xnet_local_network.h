/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_XAM_XNET_LOCAL_NETWORK_H_
#define XENIA_KERNEL_XAM_XNET_LOCAL_NETWORK_H_

#include <chrono>
#include <cstdint>
#include <mutex>
#include <string>
#include <vector>

namespace xe {
namespace kernel {
namespace xam {

// macOS Local Network privacy (System Settings > Privacy & Security > Local
// Network). With it off for macXenos, a send to another LAN host or to
// 255.255.255.255 fails with EHOSTUNREACH, so System Link finds nothing.
// EHOSTUNREACH alone does not mean that: a send to a LAN host that has gone
// away fails the same way once ARP gives up (measured: errno 65, then 64), and
// a Mac without a network has no route at all. So a failed send only starts a
// check, and only the system's own answer counts:
//   - an up, running, non-loopback, non-point-to-point interface with an IPv4
//     address (else the Mac simply has no LAN), and
//   - Network.framework's path to the address that failed is unsatisfied with
//     nw_path_unsatisfied_reason_local_network_denied (allowed: satisfied;
//     no usable interface: not_available).
// The denial must hold on a second check kConfirmDelay later (a first launch
// shows macOS's own prompt, and until it is answered the system reports a
// denial; a player who answers Allow in that time sees nothing from
// macXenos), then the player gets one notice per session.

// The interface facts the check needs (getifaddrs).
struct XNetInterfaceInfo {
  std::string name;
  uint32_t flags = 0;        // IFF_*
  uint32_t ipv4 = 0;         // host byte order, 0 for none
};

// True if any interface could reach a LAN: up, running, not loopback, not
// point-to-point (VPN tunnels), with an IPv4 address.
bool XNetHasLanInterface(const std::vector<XNetInterfaceInfo>& interfaces);
// This Mac's interfaces (empty where getifaddrs is unavailable).
std::vector<XNetInterfaceInfo> XNetListInterfaces();

// What the system says about the path to one address.
enum class XNetLanPath {
  kUnknown,      // no answer (non-Mac host, or no state within the timeout)
  kSatisfied,    // allowed and routable
  kDenied,       // unsatisfied: local_network_denied
  kUnavailable,  // unsatisfied for another reason (no usable interface)
};
const char* XNetLanPathName(XNetLanPath path);
// Asks Network.framework (macOS) for the path to `ipv4_host_order`:`port`
// over UDP. Sends nothing. Blocks up to about `timeout`.
XNetLanPath XNetProbeLanPath(uint32_t ipv4_host_order, uint16_t port,
                             std::chrono::milliseconds timeout);

// Decides when to check and when to tell the player. Thread-safe.
class XNetLocalNetworkMonitor {
 public:
  using Clock = std::chrono::steady_clock;
  // A denial must still hold this long after it was first seen. While macOS's
  // first-launch prompt waits for an answer, sends fail and the path reads
  // local_network_denied exactly as after Don't Allow (measured: the prompt
  // was answered ~12 s after the first failed broadcast), so this outlasts a
  // player reading the prompt.
  static constexpr Clock::duration kConfirmDelay = std::chrono::seconds(15);
  // After a check that found no denial, failed sends wait this long before
  // starting another (a vanished peer fails every packet).
  static constexpr Clock::duration kRecheckInterval = std::chrono::seconds(30);

  // A send by the title failed with host `error` (errno) to
  // `dst_host_order`. True: start a check of that address now (the caller
  // then reports each probe to OnProbe until it says done). Only EHOSTUNREACH
  // to a LAN address counts (not loopback, not a 0.x.y.z secure address); never once the notice was shown, never
  // while a check runs, and at most every kRecheckInterval after a check that
  // found no denial.
  bool OnSendFailure(int error, uint32_t dst_host_order, Clock::time_point now);

  struct Probe {
    bool lan_interface = false;
    XNetLanPath path = XNetLanPath::kUnknown;
  };
  enum class Step {
    kDone,          // no denial (or the notice was already shown): stop
    kConfirmLater,  // denied once: probe again after kConfirmDelay
    kNotify,        // denied twice: show the notice (once per session)
  };
  struct Verdict {
    Step step = Step::kDone;
    // Why, for the log: "allowed", "no LAN interface", "denied, confirming",
    // "denied", "not confirmed", "no answer".
    std::string reason;
  };
  Verdict OnProbe(const Probe& probe, Clock::time_point now);

  bool noticed() const;
  bool checking() const;

 private:
  mutable std::mutex mutex_;
  bool checking_ = false;
  bool noticed_ = false;
  bool denied_once_ = false;
  bool have_next_check_ = false;
  Clock::time_point next_check_ = {};
};

// The on-screen notice and the log line.
std::string XNetLocalNetworkNoticeTitle();
std::string XNetLocalNetworkNoticeText();
std::string XNetLocalNetworkLogLine(uint32_t dst_host_order);

}  // namespace xam
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_XAM_XNET_LOCAL_NETWORK_H_
