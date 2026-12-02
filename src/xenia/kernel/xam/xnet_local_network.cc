/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/xam/xnet_local_network.h"

#include <cerrno>

#include "third_party/fmt/include/fmt/format.h"
#include "xenia/base/platform.h"

#ifndef XE_PLATFORM_WIN32
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <sys/socket.h>
#endif

#if XE_PLATFORM_MAC
#include <Network/Network.h>
#include <dispatch/dispatch.h>
#endif

namespace xe {
namespace kernel {
namespace xam {

bool XNetHasLanInterface(const std::vector<XNetInterfaceInfo>& interfaces) {
#ifdef XE_PLATFORM_WIN32
  return !interfaces.empty();
#else
  for (const XNetInterfaceInfo& info : interfaces) {
    if (!info.ipv4 || (info.ipv4 >> 24) == 127) {
      continue;
    }
    if (!(info.flags & IFF_UP) || !(info.flags & IFF_RUNNING) ||
        (info.flags & IFF_LOOPBACK) || (info.flags & IFF_POINTOPOINT)) {
      continue;
    }
    return true;
  }
  return false;
#endif
}

std::vector<XNetInterfaceInfo> XNetListInterfaces() {
  std::vector<XNetInterfaceInfo> out;
#ifndef XE_PLATFORM_WIN32
  struct ifaddrs* list = nullptr;
  if (getifaddrs(&list) != 0 || !list) {
    return out;
  }
  for (auto* ifa = list; ifa; ifa = ifa->ifa_next) {
    if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) {
      continue;
    }
    XNetInterfaceInfo info;
    info.name = ifa->ifa_name ? ifa->ifa_name : "";
    info.flags = ifa->ifa_flags;
    info.ipv4 =
        ntohl(reinterpret_cast<sockaddr_in*>(ifa->ifa_addr)->sin_addr.s_addr);
    out.push_back(std::move(info));
  }
  freeifaddrs(list);
#endif
  return out;
}

const char* XNetLanPathName(XNetLanPath path) {
  switch (path) {
    case XNetLanPath::kSatisfied:
      return "satisfied";
    case XNetLanPath::kDenied:
      return "local_network_denied";
    case XNetLanPath::kUnavailable:
      return "unavailable";
    case XNetLanPath::kUnknown:
    default:
      return "unknown";
  }
}

XNetLanPath XNetProbeLanPath(uint32_t ipv4_host_order, uint16_t port,
                             std::chrono::milliseconds timeout) {
#if XE_PLATFORM_MAC
  // A UDP connection only evaluates its path: nothing is sent.
  const std::string host = fmt::format(
      "{}.{}.{}.{}", ipv4_host_order >> 24, (ipv4_host_order >> 16) & 0xFF,
      (ipv4_host_order >> 8) & 0xFF, ipv4_host_order & 0xFF);
  const std::string port_text = fmt::format("{}", port ? port : 9);
  nw_endpoint_t endpoint =
      nw_endpoint_create_host(host.c_str(), port_text.c_str());
  nw_parameters_t parameters = nw_parameters_create_secure_udp(
      NW_PARAMETERS_DISABLE_PROTOCOL, NW_PARAMETERS_DEFAULT_CONFIGURATION);
  nw_connection_t connection = nw_connection_create(endpoint, parameters);
  nw_release(endpoint);
  nw_release(parameters);
  if (!connection) {
    return XNetLanPath::kUnknown;
  }
  dispatch_queue_t queue =
      dispatch_queue_create("xnet.lan_path", DISPATCH_QUEUE_SERIAL);
  dispatch_semaphore_t answered = dispatch_semaphore_create(0);
  // Written on `queue`, read after the semaphore (or after the cancel below
  // drains the queue).
  __block XNetLanPath result = XNetLanPath::kUnknown;
  __block bool signalled = false;
  nw_connection_set_queue(connection, queue);
  nw_connection_set_state_changed_handler(
      connection, ^(nw_connection_state_t state, nw_error_t error) {
        if (signalled || (state != nw_connection_state_ready &&
                          state != nw_connection_state_waiting &&
                          state != nw_connection_state_failed)) {
          return;
        }
        nw_path_t path = nw_connection_copy_current_path(connection);
        if (path) {
          if (nw_path_get_status(path) == nw_path_status_satisfied) {
            result = XNetLanPath::kSatisfied;
          } else if (nw_path_get_unsatisfied_reason(path) ==
                     nw_path_unsatisfied_reason_local_network_denied) {
            result = XNetLanPath::kDenied;
          } else {
            result = XNetLanPath::kUnavailable;
          }
          nw_release(path);
        }
        signalled = true;
        dispatch_semaphore_signal(answered);
      });
  nw_connection_start(connection);
  dispatch_semaphore_wait(
      answered, dispatch_time(DISPATCH_TIME_NOW,
                              int64_t(timeout.count()) * NSEC_PER_MSEC));
  nw_connection_cancel(connection);
  // Drain the queue so `result` is final and the handler is done with it.
  __block XNetLanPath final_result = XNetLanPath::kUnknown;
  dispatch_sync(queue, ^{
    final_result = result;
    signalled = true;
  });
  nw_release(connection);
  dispatch_release(queue);
  dispatch_release(answered);
  return final_result;
#else
  (void)ipv4_host_order;
  (void)port;
  (void)timeout;
  return XNetLanPath::kUnknown;
#endif
}

bool XNetLocalNetworkMonitor::OnSendFailure(int error, uint32_t dst_host_order,
                                            Clock::time_point now) {
#ifdef XE_PLATFORM_WIN32
  (void)error;
  (void)dst_host_order;
  (void)now;
  return false;
#else
  // 0.x.y.z is a System Link peer's secure address, never a host on the
  // LAN: a send there failed because the peer's mapping is gone, not
  // because of the setting.
  if (error != EHOSTUNREACH || !dst_host_order ||
      (dst_host_order >> 24) == 127 || (dst_host_order >> 24) == 0) {
    return false;
  }
  std::lock_guard<std::mutex> lock(mutex_);
  if (noticed_ || checking_ || (have_next_check_ && now < next_check_)) {
    return false;
  }
  checking_ = true;
  denied_once_ = false;
  return true;
#endif
}

XNetLocalNetworkMonitor::Verdict XNetLocalNetworkMonitor::OnProbe(
    const Probe& probe, Clock::time_point now) {
  std::lock_guard<std::mutex> lock(mutex_);
  Verdict verdict;
  const bool denied =
      probe.lan_interface && probe.path == XNetLanPath::kDenied;
  if (noticed_) {
    verdict.reason = "already shown";
  } else if (denied && denied_once_) {
    noticed_ = true;
    verdict.step = Step::kNotify;
    verdict.reason = "denied";
  } else if (denied) {
    denied_once_ = true;
    verdict.step = Step::kConfirmLater;
    verdict.reason = "denied, confirming";
    return verdict;
  } else if (!probe.lan_interface) {
    verdict.reason = "no LAN interface";
  } else if (denied_once_) {
    verdict.reason = "not confirmed";
  } else if (probe.path == XNetLanPath::kSatisfied) {
    verdict.reason = "allowed";
  } else if (probe.path == XNetLanPath::kUnavailable) {
    verdict.reason = "no usable interface";
  } else {
    verdict.reason = "no answer";
  }
  checking_ = false;
  denied_once_ = false;
  have_next_check_ = true;
  next_check_ = now + kRecheckInterval;
  return verdict;
}

bool XNetLocalNetworkMonitor::noticed() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return noticed_;
}

bool XNetLocalNetworkMonitor::checking() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return checking_;
}

std::string XNetLocalNetworkNoticeTitle() {
  return "System Link: Local Network access is off";
}

std::string XNetLocalNetworkNoticeText() {
  return "macXenos can't reach your local network, so System Link\n"
         "can't find other Macs. Turn on Local Network for macXenos in\n"
         "System Settings > Privacy & Security > Local Network.";
}

std::string XNetLocalNetworkLogLine(uint32_t dst_host_order) {
  return fmt::format(
      "XNet: macOS Local Network access is off for macXenos: System Link "
      "can't reach other Macs (a send to {}.{}.{}.{} failed with "
      "EHOSTUNREACH; the system reports local_network_denied). Turn on "
      "Local Network for macXenos in System Settings > Privacy & Security > "
      "Local Network.",
      dst_host_order >> 24, (dst_host_order >> 16) & 0xFF,
      (dst_host_order >> 8) & 0xFF, dst_host_order & 0xFF);
}

}  // namespace xam
}  // namespace kernel
}  // namespace xe
