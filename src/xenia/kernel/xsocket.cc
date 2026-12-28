/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2013 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "src/xenia/kernel/xsocket.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <map>
#include <vector>

#include "xenia/base/cvar.h"
#include "xenia/base/logging.h"
#include "xenia/base/memory.h"
#include "xenia/base/platform.h"
#include "xenia/cpu/thread_state.h"
#include "xenia/kernel/kernel_state.h"
#include "xenia/kernel/xam/xam_module.h"
#include "xenia/kernel/xam/xam_private.h"
#include "xenia/kernel/xam/xnet_local_network.h"
#include "xenia/kernel/xam/xnet_protocol.h"
#include "xenia/kernel/xevent.h"

#ifdef XE_PLATFORM_WIN32
// clang-format off
#include "xenia/base/platform_win.h"
#include <WS2tcpip.h>
#include <WinSock2.h>
// clang-format on
#else
#include <arpa/inet.h>
#include <net/if.h>
#if defined(__APPLE__) || defined(__FreeBSD__)
#include <net/if_dl.h>
#endif
#include <netinet/in.h>
#include <netinet/ip.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

DEFINE_bool(xnet_trace_packets, false,
            "Log every datagram a title sends or receives: guest and host "
            "address and port, length, result. For diagnosing System Link.",
            "Network");

DEFINE_string(xnet_trace_send_stack, "",
              "Diagnostic: when a datagram a title sends starts with these "
              "hex bytes (e.g. 8802), log the guest return addresses of the "
              "send (link register and the stack back chain), to find the "
              "title code that built it. Command line only.",
              "Network");

DEFINE_bool(xnet_overlapped_recv_queue, true,
            "A socket keeps every overlapped WSARecvFrom a title posts and "
            "completes them in order, one datagram each, as the console does "
            "(Forza Motorsport 2 posts two). false: one per socket, a new one "
            "cancels the one still pending.",
            "Network");

DEFINE_bool(xnet_overlapped_secure_from, true,
            "An overlapped WSARecvFrom names the sender as RecvFrom does: a "
            "peer the title has a key for but never looked up shows its "
            "secure 0.x.y.z address, as on a console (Halo Wars hosts read "
            "joins this way). false: always the sender's LAN address.",
            "Network");

DEFINE_bool(xnet_vdp_insecure_plain, true,
            "A VDP socket's datagram to a plain LAN address (not a System "
            "Link peer: a title answering a broadcast) goes without the "
            "2-byte game-data length, as a plain UDP payload. Call of Duty 4 "
            "needs it to list System Link games. false: sent as the title "
            "wrote it.",
            "Network");

DEFINE_bool(xnet_local_ephemeral_ports, true,
            "With --xnet_local_instance: a socket the game binds to port 0, "
            "or sends or connects from unbound, gets a port from this copy's "
            "own range, so the other copy knows which copy it came from; and "
            "a reply from a port this copy sent to names the copy it sent to. "
            "false: the OS picks the port and such packets show this Mac's "
            "own address.",
            "Network");

DEFINE_bool(xnet_drop_own_broadcasts, true,
            "A socket never receives the broadcasts it sent itself, as on "
            "an Xbox 360 (macOS loops each broadcast back to the sender). "
            "Other copies of macXenos on this Mac still get them. false: "
            "the title hears its own broadcasts, as before.",
            "Network");

DEFINE_bool(xnet_drop_duplicate_datagrams, true,
            "With --xnet_title_isolation: a socket drops a second copy of a "
            "game datagram it already delivered (same sender and sequence "
            "in its game tag). A Mac on the LAN through Wi-Fi and Ethernet "
            "receives every broadcast once per interface, and games listed "
            "it twice. false: every copy reaches the game.",
            "Network");

DEFINE_bool(xnet_drop_unmapped_secure_sends, true,
            "A datagram to a secure 0.x.y.z address that no longer maps to a "
            "peer (it just left) is dropped quietly and reported as sent. "
            "false: it goes out to the 0.x.y.z address itself and fails "
            "with EHOSTUNREACH.",
            "Network");

DEFINE_bool(xnet_overlapped_status, true,
            "An overlapped receive keeps the console's status in the title's "
            "OVERLAPPED: Internal reads STATUS_PENDING (0x103) from the post "
            "until it completes, then the result (0, or 0x8007xxxx for a "
            "Winsock error) with InternalHigh the byte count (without "
            "resetting a signaled event, as measured on an Xbox 360). Forza "
            "Motorsport 2 polls Internal instead of waiting. false: the "
            "OVERLAPPED is never written, as before.",
            "Network");

DEFINE_bool(xnet_console_reuseaddr_rules, true,
            "setsockopt(SO_REUSEADDR) on a socket where the title already "
            "turned it on fails with WSAEINVAL, as on an Xbox 360 (measured, "
            "tools/xamgen/corpus/xnet_sockopt_rules.py), and a second socket "
            "on a System Link port needs it. false: both succeed, as before.",
            "Network");

DEFINE_bool(xnet_console_sockbuf_rules, true,
            "Match an Xbox 360's SO_SNDBUF/SO_RCVBUF rules (measured, "
            "tools/xamgen/corpus/xnet_sockbuf.py): default 0x4000, SO_SNDBUF "
            "clamped to [1, 0xFC00] and SO_RCVBUF clamped to [0, 0xFC00], so "
            "values like 0 (Forza Motorsport 2) succeed instead of failing "
            "with WSAEINVAL on macOS. false: pass directly to the host.",
            "Network");

DEFINE_bool(xnet_event_select_rearm, true,
            "WSAEventSelect clears the event unless a selected condition "
            "(data, a connection, room to send) holds now, and "
            "WSAWaitForMultipleEvents re-checks the selected sockets while it "
            "waits, so the event follows the socket. Crackdown re-selects "
            "before every wait and never resets the event; with the event "
            "left set its System Link join spun on recv. false: the event is "
            "only ever set, by the select itself.",
            "Network");

DEFINE_bool(xnet_stream_wsa_errors, true,
            "recv and send on a TCP socket report the Winsock error when they "
            "fail (WSAEWOULDBLOCK with nothing to read on a non-blocking "
            "socket), as a console does. false: the previous call's error "
            "(often 0) is reported.",
            "Network");

DEFINE_bool(xnet_stream_secure_peers, true,
            "A TCP connection accepted on a secure socket names its peer by "
            "its secure address (0.x.y.z), as datagrams from it do. false: "
            "the peer's LAN address.",
            "Network");

namespace xe {
namespace kernel {

namespace {
// Sockets with a WSAEventSelect event (socket handle -> event handle), for
// WSAWaitForMultipleEvents (--xnet_event_select_rearm).
std::mutex event_select_mutex;
std::map<uint32_t, uint32_t> event_select_sockets;
}  // namespace

bool XSocketIsOwnBroadcast(uint32_t src_host_order, uint16_t src_port,
                           uint16_t own_port, bool broadcast_dst,
                           const std::vector<uint32_t>& local_addrs) {
  if (!broadcast_dst || !own_port || src_port != own_port) {
    return false;
  }
  if ((src_host_order >> 24) == 127) {
    return true;
  }
  return std::find(local_addrs.begin(), local_addrs.end(), src_host_order) !=
         local_addrs.end();
}

namespace {

// This Mac's IPv4 addresses (host order), refreshed at most every 2 s.
std::vector<uint32_t> LocalHostAddresses() {
  static std::mutex mutex;
  static std::vector<uint32_t> cached;
  static std::chrono::steady_clock::time_point stamp;
  static bool valid = false;
  std::lock_guard<std::mutex> lock(mutex);
  const auto now = std::chrono::steady_clock::now();
  if (!valid || now - stamp > std::chrono::seconds(2)) {
    cached.clear();
    for (const auto& info : xam::XNetListInterfaces()) {
      if (info.ipv4) {
        cached.push_back(info.ipv4);
      }
    }
    stamp = now;
    valid = true;
  }
  return cached;
}

// A received datagram's destination was a broadcast address.
bool IsBroadcastDestination(uint32_t dst_host_order) {
  return dst_host_order == 0xFFFFFFFFu || (dst_host_order & 0xFFu) == 0xFFu ||
         (dst_host_order >> 28) == 0xEu;
}

void TracePacket(const char* what, uint64_t fd, const N_XSOCKADDR_IN* guest,
                 const sockaddr_in& host, uint32_t len, int ret,
                 const uint8_t* data = nullptr, uint32_t if_index = 0) {
  if (!cvars::xnet_trace_packets) {
    return;
  }
  std::string hex;
  if (data && ret > 0) {
    static const char digits[] = "0123456789ABCDEF";
    for (int i = 0; i < std::min(ret, 128); ++i) {
      hex += digits[data[i] >> 4];
      hex += digits[data[i] & 0xF];
    }
  }
  const uint32_t g = guest ? uint32_t(guest->sin_addr) : 0;
  const uint16_t gp = guest ? uint16_t(guest->sin_port) : 0;
  const uint32_t h = ntohl(host.sin_addr.s_addr);
  std::string via;
#ifndef XE_PLATFORM_WIN32
  char if_name[IF_NAMESIZE] = {};
  if (if_index && if_indextoname(if_index, if_name)) {
    via = std::string(" if=") + if_name;
  }
#endif
  XELOGI("XNetTrace {} fd={} guest={}.{}.{}.{}:{} host={}.{}.{}.{}:{}{} len={} ret={} {}",
         what, fd, g >> 24, (g >> 16) & 0xFF, (g >> 8) & 0xFF, g & 0xFF, gp,
         h >> 24, (h >> 16) & 0xFF, (h >> 8) & 0xFF, h & 0xFF,
         ntohs(host.sin_port), via, len, ret, hex);
}

// Ports below 1024 need privileges on some hosts, so Bind moves them up by
// kPrivilegedPortShift. The guest must not see the move: a title that binds
// port 1000 and then sends to port 1000 on its own (or the broadcast) address
// expects that socket to receive it, and expects its own port back in
// recvfrom/getsockname/accept. These are the host ports Bind produced.
constexpr uint16_t kPrivilegedPortShift = 10000;
std::mutex remapped_ports_mutex;
// Host port -> the guest port a local socket asked for, for every bind Bind
// moved (and, with --xnet_local_instance, every bind).
std::map<uint16_t, uint16_t> remapped_ports;

// The UDP ports this title's own sockets are bound to. Bind lets the host share
// a System Link port so that another copy of macXenos can use it too, and the
// host then no longer refuses the title a second socket on it.
struct BoundDatagramPort {
  uint32_t addr;
  uint16_t port;
};
std::mutex bound_datagram_ports_mutex;
std::map<const XSocket*, BoundDatagramPort> bound_datagram_ports;

// Requires bound_datagram_ports_mutex.
bool IsDatagramPortTakenLocked(uint32_t addr, uint16_t port) {
  for (const auto& [socket, bound] : bound_datagram_ports) {
    if (bound.port == port && (bound.addr == addr || !bound.addr || !addr)) {
      return true;
    }
  }
  return false;
}

bool IsRemappedHostPort(uint16_t host_port) {
  std::lock_guard<std::mutex> lock(remapped_ports_mutex);
  return remapped_ports.count(host_port) != 0;
}

bool LookupRemappedHostPort(uint16_t host_port, uint16_t* guest_port) {
  std::lock_guard<std::mutex> lock(remapped_ports_mutex);
  auto it = remapped_ports.find(host_port);
  if (it == remapped_ports.end()) {
    return false;
  }
  *guest_port = it->second;
  return true;
}

// Guest destination port -> host port: a privileged port some local socket
// was moved from, or any privileged port on a loopback, broadcast, or XNet
// peer address (another macXenos instance made the same move).
uint16_t HostDestinationPort(uint16_t guest_port, uint32_t guest_addr,
                             bool resolved_xnet_peer) {
  if (!guest_port || guest_port >= 1024) {
    return guest_port;
  }
  const uint16_t shifted = uint16_t(guest_port + kPrivilegedPortShift);
  const bool loopback = (guest_addr >> 24) == 127;
  const bool broadcast = guest_addr == 0xFFFFFFFFu;
  if (loopback || broadcast || resolved_xnet_peer ||
      IsRemappedHostPort(shifted)) {
    return shifted;
  }
  return guest_port;
}

// A host port moved up by a same-Mac copy's offset, or 0 when it would not
// fit.
uint16_t AddLocalOffset(uint16_t host_port, uint32_t instance) {
  const uint32_t port =
      uint32_t(host_port) + xam::XNetLocalPortOffset(instance);
  return port <= 0xFFFFu ? uint16_t(port) : 0;
}

// Host port -> (copy, guest port) for every same-Mac copy port this copy has
// sent to, so a reply from that port names the copy and port the title sent
// to, also when this copy never bound that guest port itself (a client on a
// random port talking to the host's well-known port).
std::mutex local_peer_ports_mutex;
std::map<uint16_t, std::pair<uint32_t, uint16_t>> local_peer_ports;

void NoteLocalPeerPort(uint16_t host_port, uint32_t instance,
                       uint16_t guest_port) {
  std::lock_guard<std::mutex> lock(local_peer_ports_mutex);
  local_peer_ports[host_port] = {instance, guest_port};
}

uint32_t LookupLocalPeerPort(uint16_t host_port, uint16_t* guest_port) {
  std::lock_guard<std::mutex> lock(local_peer_ports_mutex);
  auto it = local_peer_ports.find(host_port);
  if (it == local_peer_ports.end()) {
    return 0;
  }
  *guest_port = it->second.second;
  return it->second.first;
}

// The copy whose ephemeral range holds host_port, else 0.
uint32_t LocalInstanceFromEphemeralPort(uint16_t host_port) {
  if (!xam::XNetLocalInstance() || !cvars::xnet_local_ephemeral_ports ||
      host_port < xam::kXNetLocalEphemeralBase) {
    return 0;
  }
  const uint32_t instance =
      uint32_t(host_port - xam::kXNetLocalEphemeralBase) /
          xam::kXNetLocalEphemeralSpan +
      1;
  return instance <= xam::kXNetLocalInstanceMax ? instance : 0;
}

// Host port seen in a peer or local address -> the port the guest asked for.
uint16_t GuestPort(uint16_t host_port) {
  uint16_t guest_port = 0;
  if (LookupRemappedHostPort(host_port, &guest_port)) {
    return guest_port;
  }
  if (host_port == uint16_t(1000 + kPrivilegedPortShift)) {
    return 1000;
  }
  return host_port;
}

// N_XSOCKADDR_IN holds the port and address as big-endian values; build a
// host sockaddr_in from them (network order, BSD sin_len set).
void ToNativeAddress(const N_XSOCKADDR_IN& in, sockaddr_in* out) {
  std::memset(out, 0, sizeof(*out));
#if XE_PLATFORM_MAC
  out->sin_len = sizeof(sockaddr_in);
#endif
  out->sin_family = AF_INET;
  uint32_t addr = uint32_t(in.sin_addr);
  if (const uint32_t instance = xam::XNetLocalInstanceFromGuestAddr(addr)) {
    // Another copy on this Mac: loopback, at that copy's ports (a port from
    // a copy's ephemeral range is already its host port).
    out->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    const uint16_t guest_port = uint16_t(in.sin_port);
    const uint16_t host_port =
        LocalInstanceFromEphemeralPort(guest_port)
            ? guest_port
            : AddLocalOffset(
                  HostDestinationPort(guest_port, INADDR_LOOPBACK, true),
                  instance);
    out->sin_port = htons(host_port);
    if (cvars::xnet_local_ephemeral_ports && host_port) {
      NoteLocalPeerPort(host_port, instance, guest_port);
    }
    return;
  }
  uint32_t resolved = 0;
  const bool is_xnet_peer = xam::XNetResolveVirtualToHostIP(addr, &resolved);
  if (is_xnet_peer) {
    addr = resolved;
  }
  out->sin_addr.s_addr = htonl(addr);
  out->sin_port =
      htons(HostDestinationPort(uint16_t(in.sin_port), addr, is_xnet_peer));
}

// With --xnet_local_instance, a packet from this Mac comes from one of the
// copies: the one whose offset puts its source port on a port this copy bound
// too (each copy runs the same game, so binds the same ports). Returns that
// copy (0 if none) and the guest port.
uint32_t LocalInstanceFromHostPort(uint16_t host_port, uint16_t* guest_port) {
  const uint32_t own = xam::XNetLocalInstance();
  if (!own) {
    return 0;
  }
  for (uint32_t instance = 1; instance <= xam::kXNetLocalInstanceMax;
       ++instance) {
    const int32_t candidate = int32_t(host_port) -
                              xam::XNetLocalPortOffset(instance) +
                              xam::XNetLocalPortOffset(own);
    if (candidate > 0 && candidate <= 0xFFFF &&
        LookupRemappedHostPort(uint16_t(candidate), guest_port)) {
      return instance;
    }
  }
  return 0;
}

void FromNativeAddress(const sockaddr_in& in, N_XSOCKADDR_IN* out,
                       bool allow_implicit_secure = false) {
  out->sin_family = 2;  // AF_INET
  uint32_t addr = ntohl(in.sin_addr.s_addr);
  std::memset(out->x_sin_zero, 0, sizeof(out->x_sin_zero));
  uint16_t local_guest_port = 0;
  if (xam::XNetLocalInstance() && xam::XNetIsLocalHostAddr(addr)) {
    uint32_t instance = LocalInstanceFromEphemeralPort(ntohs(in.sin_port));
    if (instance) {
      local_guest_port = ntohs(in.sin_port);
    } else {
      instance =
          LocalInstanceFromHostPort(ntohs(in.sin_port), &local_guest_port);
    }
    if (!instance && cvars::xnet_local_ephemeral_ports) {
      instance = LookupLocalPeerPort(ntohs(in.sin_port), &local_guest_port);
    }
    if (instance) {
      if (instance != xam::XNetLocalInstance()) {
        // Another copy on this Mac: the secure address once the title talks
        // securely (as XNetXnAddrToInAddr gives for its XNADDR), else its
        // alias.
        const uint32_t secure = xam::kXNetLocalSecureBase | instance;
        addr = (allow_implicit_secure && xam::XNetHasKeys()) ||
                       xam::XNetResolveVirtualToHostIP(secure, nullptr)
                   ? secure
                   : xam::kXNetLocalAliasBase | instance;
      }
      out->sin_addr = addr;
      out->sin_port = local_guest_port;
      return;
    }
  }
  uint32_t virt = 0;
  if (xam::XNetResolveHostToVirtualIP(addr, &virt, allow_implicit_secure)) {
    addr = virt;
  }
  out->sin_addr = addr;
  out->sin_port = GuestPort(ntohs(in.sin_port));
}

}  // namespace

// Translate socket options to native
// Note:
// SO_DONTLINGER = ~SO_LINGER
// SO_EXCLUSIVEADDRUSE = ~SO_REUSEADDR
// TODO: Check SO_DONTLINGER and SO_EXCLUSIVEADDRUSE usage on linux
const std::map<uint32_t, uint32_t> supported_socket_options = {
    {0x0004, SO_REUSEADDR}, {0x0020, SO_BROADCAST}, {0x0080, SO_LINGER},
    {0x1001, SO_SNDBUF},    {0x1002, SO_RCVBUF},    {0x1005, SO_SNDTIMEO},
    {0x1006, SO_RCVTIMEO},  {~0x0080, ~SO_LINGER},  {~0x0004, ~SO_REUSEADDR}};

// Translate socket TCP options to native
const std::map<uint32_t, uint32_t> supported_tcp_options = {
    {0x0001, TCP_NODELAY}};

// Translate socket levels to native
const std::map<uint32_t, uint32_t> supported_levels = {{0xFFFF, SOL_SOCKET},
                                                       {0x6, IPPROTO_TCP}};

// Translate ioctl commands to native
const std::map<uint32_t, uint32_t> supported_controls = {
    {0x8004667E, FIONBIO}, {0x4004667F, FIONREAD}};

XSocket::XSocket(KernelState* kernel_state)
    : XObject(kernel_state, kObjectType) {}

XSocket::XSocket(KernelState* kernel_state, uint64_t native_handle)
    : XObject(kernel_state, kObjectType), native_handle_(native_handle) {}

XSocket::~XSocket() { Close(); }

X_STATUS XSocket::Initialize(AddressFamily af, Type type, Protocol proto) {
  af_ = af;
  type_ = type;
  proto_ = proto;

  if (proto == Protocol::XE_IPPROTO_VDP) {
    // VDP is a layer on top of UDP.
    proto = Protocol::XE_IPPROTO_UDP;
  }

  native_handle_ = socket(af, type, proto);
  if (native_handle_ == -1) {
    return X_STATUS_UNSUCCESSFUL;
  }

#if defined(IP_RECVDSTADDR)
  if (af == AF_INET && type == SOCK_DGRAM) {
    int one = 1;
    setsockopt(native_handle_, IPPROTO_IP, IP_RECVDSTADDR, &one, sizeof(one));
#if defined(IP_RECVIF)
    setsockopt(native_handle_, IPPROTO_IP, IP_RECVIF, &one, sizeof(one));
#endif
  }
#endif

  return X_STATUS_SUCCESS;
}

X_STATUS XSocket::Close() {
  {
    std::lock_guard<std::mutex> lock(bound_datagram_ports_mutex);
    bound_datagram_ports.erase(this);
  }
  if (handle()) {
    std::lock_guard<std::mutex> lock(event_select_mutex);
    event_select_sockets.erase(handle());
  }
  CancelOverlappedIO();
  {
    std::unique_lock<std::mutex> lock(ov_mutex_);
    JoinOverlappedThreadLocked(lock);
  }
  if (native_handle_ == uint64_t(-1)) {
    return X_STATUS_SUCCESS;
  }
#if XE_PLATFORM_WIN32
  int ret = closesocket(native_handle_);
#else
  int ret = close(native_handle_);
#endif
  native_handle_ = uint64_t(-1);

  if (ret != 0) {
    last_wsa_error_ = GetLastWSAError();
    return X_STATUS_UNSUCCESSFUL;
  }

  return X_STATUS_SUCCESS;
}

X_STATUS XSocket::GetOption(uint32_t level, uint32_t optname, void* optval_ptr,
                            uint32_t* optlen) {
  last_wsa_error_ = 0;
  if (!optval_ptr || !optlen) {
    last_wsa_error_ = uint32_t(X_WSAError::X_WSAEFAULT);
    return X_STATUS_UNSUCCESSFUL;
  }

  const bool is_sol_socket = (level == 0xFFFF);
  const bool is_tcp = (level == 0x6);
  const bool is_bool_opt =
      (is_sol_socket && (optname == 0x0004 || optname == 0x0020)) ||
      (is_tcp && optname == 0x0001);
  const bool is_int_opt =
      is_sol_socket && (optname == 0x1001 || optname == 0x1002);
  const bool is_timeo_opt =
      is_sol_socket && (optname == 0x1005 || optname == 0x1006);
  const bool is_type_opt = is_sol_socket && optname == 0x1008;
  const bool is_linger_opt = is_sol_socket && optname == 0x0080;

  if (!is_bool_opt && !is_int_opt && !is_timeo_opt && !is_type_opt &&
      !is_linger_opt) {
    // Xbox 360 rejects SO_ERROR (0x1007), IP_TTL, IP_TOS and unknown options
    // with WSAENOPROTOOPT (0x273A) and zeroes a 4-byte output buffer.
    if (*optlen >= 4) {
      std::memset(optval_ptr, 0, 4);
    }
    last_wsa_error_ = uint32_t(X_WSAError::X_WSAENOPROTOOPT);
    return X_STATUS_UNSUCCESSFUL;
  }

  if (*optlen < 4) {
    last_wsa_error_ = uint32_t(X_WSAError::X_WSAEFAULT);
    return X_STATUS_UNSUCCESSFUL;
  }

  if (is_type_opt) {
    xe::store_and_swap<uint32_t>(optval_ptr, static_cast<uint32_t>(type_));
    *optlen = 4;
    return X_STATUS_SUCCESS;
  }

  int native_level = supported_levels.at(level);
  int native_optname = is_sol_socket ? supported_socket_options.at(optname)
                                     : supported_tcp_options.at(optname);

  if (is_int_opt && cvars::xnet_console_sockbuf_rules) {
    const uint32_t guest_val =
        (optname == 0x1001) ? guest_sndbuf_ : guest_rcvbuf_;
    xe::store_and_swap<uint32_t>(optval_ptr, guest_val);
    *optlen = 4;
    return X_STATUS_SUCCESS;
  }

  if (is_bool_opt || is_int_opt) {
    int host_val = 0;
    socklen_t host_len = sizeof(host_val);
    if (getsockopt(native_handle_, native_level, native_optname,
                   reinterpret_cast<char*>(&host_val), &host_len) < 0) {
      last_wsa_error_ = GetLastWSAError();
      return X_STATUS_UNSUCCESSFUL;
    }
    uint32_t guest_val =
        is_bool_opt ? (host_val ? 1u : 0u) : static_cast<uint32_t>(host_val);
    xe::store_and_swap<uint32_t>(optval_ptr, guest_val);
    *optlen = 4;
    return X_STATUS_SUCCESS;
  }

  if (is_timeo_opt) {
#ifdef XE_PLATFORM_WIN32
    int host_val = 0;
    socklen_t host_len = sizeof(host_val);
    if (getsockopt(native_handle_, native_level, native_optname,
                   reinterpret_cast<char*>(&host_val), &host_len) < 0) {
      last_wsa_error_ = GetLastWSAError();
      return X_STATUS_UNSUCCESSFUL;
    }
    xe::store_and_swap<uint32_t>(optval_ptr, static_cast<uint32_t>(host_val));
#else
    struct timeval tv = {};
    socklen_t tv_len = sizeof(tv);
    if (getsockopt(native_handle_, native_level, native_optname,
                   reinterpret_cast<char*>(&tv), &tv_len) < 0) {
      last_wsa_error_ = GetLastWSAError();
      return X_STATUS_UNSUCCESSFUL;
    }
    uint32_t ms = static_cast<uint32_t>(tv.tv_sec * 1000 + tv.tv_usec / 1000);
    xe::store_and_swap<uint32_t>(optval_ptr, ms);
#endif
    *optlen = 4;
    return X_STATUS_SUCCESS;
  }

  // SO_LINGER
  struct linger host_linger = {};
  socklen_t linger_len = sizeof(host_linger);
  if (getsockopt(native_handle_, native_level, native_optname,
                 reinterpret_cast<char*>(&host_linger), &linger_len) < 0) {
    last_wsa_error_ = GetLastWSAError();
    return X_STATUS_UNSUCCESSFUL;
  }
  auto* raw = static_cast<uint8_t*>(optval_ptr);
  xe::store_and_swap<uint16_t>(raw, static_cast<uint16_t>(host_linger.l_onoff));
  xe::store_and_swap<uint16_t>(raw + 2,
                               static_cast<uint16_t>(host_linger.l_linger));
  *optlen = 4;
  return X_STATUS_SUCCESS;
}

X_STATUS XSocket::SetOption(uint32_t level, uint32_t optname, void* optval_ptr,
                            uint32_t optlen) {
  last_wsa_error_ = 0;
  if (level == 0xFFFF && (optname == 0x5801 || optname == 0x5802)) {
    // Disable socket encryption
    secure_ = false;
    return X_STATUS_SUCCESS;
  }

  if (!supported_levels.contains(level)) {
    last_wsa_error_ = uint32_t(X_WSAError::X_WSAENOPROTOOPT);
    return X_STATUS_UNSUCCESSFUL;
  }
  int native_level = supported_levels.at(level);

  int native_optname = optname;
  if (level == 0xFFFF) {
    if (!supported_socket_options.contains(optname)) {
      last_wsa_error_ = uint32_t(X_WSAError::X_WSAENOPROTOOPT);
      return X_STATUS_UNSUCCESSFUL;
    }
    native_optname = supported_socket_options.at(optname);
  } else if (level == 0x6) {
    if (!supported_tcp_options.contains(optname)) {
      last_wsa_error_ = uint32_t(X_WSAError::X_WSAENOPROTOOPT);
      return X_STATUS_UNSUCCESSFUL;
    }
    native_optname = supported_tcp_options.at(optname);
  }

  // On Xbox 360, SO_BROADCAST with optlen == 0 succeeds as a no-op.
  if (level == 0xFFFF && optname == 0x0020 && optlen == 0) {
    return X_STATUS_SUCCESS;
  }

  // Translate guest option payloads (big-endian and Winsock/Xbox 360 widths)
  // into host-native layouts. Xbox 360/Winsock allows 1-byte boolean values
  // (e.g. F.E.A.R. 3 passes optlen=1 for SO_BROADCAST), whereas POSIX/macOS
  // setsockopt() requires a host-endian int (4 bytes) and fails with EINVAL
  // otherwise; timeouts are big-endian ms uint32_t rather than struct timeval.
  const void* native_optval = optval_ptr;
  socklen_t native_optlen = optlen;
  int int_val = 0;
#ifndef XE_PLATFORM_WIN32
  struct timeval tv_val = {};
  struct linger linger_val = {};
#endif

  if (optval_ptr) {
    const bool is_bool_opt =
        (level == 0xFFFF && (optname == 0x0004 || optname == 0x0020)) ||
        (level == 0x6 && optname == 0x0001);
    const bool is_int_opt =
        level == 0xFFFF && (optname == 0x1001 || optname == 0x1002);
    const bool is_timeo_opt =
        level == 0xFFFF && (optname == 0x1005 || optname == 0x1006);
    const bool is_linger_opt = level == 0xFFFF && optname == 0x0080;

    if (is_bool_opt && optlen == 1) {
      int_val = *static_cast<const uint8_t*>(optval_ptr) ? 1 : 0;
      native_optval = &int_val;
      native_optlen = sizeof(int_val);
    } else if ((is_bool_opt || is_int_opt) && optlen == 4) {
      int_val = static_cast<int>(xe::load_and_swap<uint32_t>(optval_ptr));
      native_optval = &int_val;
      native_optlen = sizeof(int_val);
    } else if (is_timeo_opt && optlen == 4) {
      const uint32_t ms = xe::load_and_swap<uint32_t>(optval_ptr);
#ifdef XE_PLATFORM_WIN32
      int_val = static_cast<int>(ms);
      native_optval = &int_val;
      native_optlen = sizeof(int_val);
#else
      tv_val.tv_sec = static_cast<decltype(tv_val.tv_sec)>(ms / 1000);
      tv_val.tv_usec = static_cast<decltype(tv_val.tv_usec)>((ms % 1000) * 1000);
      native_optval = &tv_val;
      native_optlen = sizeof(tv_val);
#endif
    } else if (is_linger_opt && optlen == 4) {
#ifndef XE_PLATFORM_WIN32
      const auto* raw = static_cast<const uint8_t*>(optval_ptr);
      linger_val.l_onoff = xe::load_and_swap<uint16_t>(raw);
      linger_val.l_linger = xe::load_and_swap<uint16_t>(raw + 2);
      native_optval = &linger_val;
      native_optlen = sizeof(linger_val);
#endif
    }
  }

  // Xbox 360: turning SO_REUSEADDR on where the title already turned it on
  // fails with WSAEINVAL (turning it off, or on once, succeeds). Only the
  // title's own calls count: Bind sets the host option by itself for shared
  // System Link ports.
  const bool reuseaddr_value =
      level == 0xFFFF && optname == 0x0004 && native_optval == &int_val;
  if (reuseaddr_value && int_val && guest_reuseaddr_ &&
      cvars::xnet_console_reuseaddr_rules) {
    last_wsa_error_ = uint32_t(X_WSAError::X_WSAEINVAL);
    return X_STATUS_UNSUCCESSFUL;
  }

  const bool sockbuf_value =
      level == 0xFFFF && (optname == 0x1001 || optname == 0x1002) &&
      native_optval == &int_val;
  if (sockbuf_value && cvars::xnet_console_sockbuf_rules) {
    // Measured on Xbox 360 (tools/xamgen/corpus/xnet_sockbuf.py):
    // SO_SNDBUF clamps signed input to [1, 0xFC00]; SO_RCVBUF clamps to
    // [0, 0xFC00]. Keep the host buffer at least 0x4000 so macOS neither
    // rejects <=0 with EINVAL nor rejects UDP sends with EMSGSIZE.
    const int min_val = (optname == 0x1001) ? 1 : 0;
    const int clamped = std::clamp(int_val, min_val, 0xFC00);
    if (optname == 0x1001) {
      guest_sndbuf_ = static_cast<uint32_t>(clamped);
    } else {
      guest_rcvbuf_ = static_cast<uint32_t>(clamped);
    }
    int_val = std::max(clamped, 0x4000);
  }

  int ret = setsockopt(native_handle_, native_level, native_optname,
                       static_cast<const char*>(native_optval), native_optlen);
  if (ret < 0) {
    last_wsa_error_ = GetLastWSAError();
    XELOGE("XSocket::SetOption: failed with error {:08X}", last_wsa_error_);
    return X_STATUS_UNSUCCESSFUL;
  }
  if (reuseaddr_value) {
    guest_reuseaddr_ = int_val != 0;
  }

  // On BSD/macOS, Winsock-style shared UDP binds (e.g. multiple instances on
  // one machine sharing System Link broadcast port 1000/3074) require
  // SO_REUSEPORT in addition to SO_REUSEADDR.
#ifdef SO_REUSEPORT
  if (level == 0xFFFF && optname == 0x0004 && type_ == SOCK_DGRAM) {
    setsockopt(native_handle_, SOL_SOCKET, SO_REUSEPORT,
               reinterpret_cast<const char*>(&int_val), sizeof(int_val));
  }
#endif

  // SO_BROADCAST
  if (level == 0xFFFF && optname == 0x0020) {
    broadcast_socket_ = (int_val != 0);
  }

  return X_STATUS_SUCCESS;
}

X_STATUS XSocket::IOControl(uint32_t cmd, uint8_t* arg_ptr) {
  last_wsa_error_ = 0;
#ifdef XE_PLATFORM_WIN32
  int ret = ioctlsocket(native_handle_, cmd, (u_long*)arg_ptr);
  if (ret < 0) {
    last_wsa_error_ = GetLastWSAError();
    return X_STATUS_UNSUCCESSFUL;
  }
  return X_STATUS_SUCCESS;
#else
  assert_false(!supported_controls.contains(cmd));

  // The request must stay an unsigned long: FIONBIO (0x8004667E) has the top
  // bit set, and narrowing it through `int` sign-extends to
  // 0xFFFFFFFF8004667E. Linux truncates the syscall argument to 32 bits so
  // that went unnoticed there, but XNU compares the full 64-bit value and
  // fails with ENXIO - Gears of War 2/3 then can't make their listen socket
  // non-blocking, UE3's Listen() fails and the campaign map reloads with
  // "?failed" (an empty persistent level: the black "void").
  unsigned long native_cmd = supported_controls.contains(cmd)
                                 ? supported_controls.at(cmd)
                                 : static_cast<unsigned long>(cmd);

  // The guest argument is a big-endian u_long; the host ioctl reads and
  // writes a native int, so swap on both sides (FIONBIO in, FIONREAD out).
  uint32_t value = xe::load_and_swap<uint32_t>(arg_ptr);
  if (cmd == 0x4004667F /* FIONREAD */ && type_ == SOCK_DGRAM) {
    // On macOS/BSD, FIONREAD on a SOCK_DGRAM socket includes the 16-byte
    // kernel sockaddr header in the queued byte count (e.g. 24 instead of 8).
    // Xbox 360 and Winsock report the exact datagram payload size. Peek the
    // next queued datagram without consuming it.
    DiscardUndeliverable();
    std::vector<uint8_t> peek_buf(65536);
    ssize_t peeked = recv(native_handle_, peek_buf.data(), peek_buf.size(),
                          MSG_PEEK | MSG_DONTWAIT);
    if (peeked < 0) {
      if (errno == EAGAIN || errno == EWOULDBLOCK) {
        value = 0;
      } else {
        last_wsa_error_ = GetLastWSAError();
        return X_STATUS_UNSUCCESSFUL;
      }
    } else {
      value = static_cast<uint32_t>(peeked);
      // The title's payload, without the game tag in front of it.
      if (xam::XNetTitleIsolation() && value >= xam::kXNetGameTagSize) {
        value -= uint32_t(xam::kXNetGameTagSize);
      }
    }
    xe::store_and_swap<uint32_t>(arg_ptr, value);
    return X_STATUS_SUCCESS;
  }

  int ret = ioctl(native_handle_, native_cmd, &value);

  if (ret < 0) {
    last_wsa_error_ = GetLastWSAError();
    return X_STATUS_UNSUCCESSFUL;
  }

  xe::store_and_swap<uint32_t>(arg_ptr, value);
  return X_STATUS_SUCCESS;
#endif
}

X_STATUS XSocket::EventSelect(uint32_t event_handle, uint32_t network_events) {
  last_wsa_error_ = 0;
  // Per Winsock WSAEventSelect semantics, associating (or clearing) an event
  // mask automatically places the socket into non-blocking mode.
  uint32_t nonblocking_be = xe::byte_swap<uint32_t>(1);
  X_STATUS status =
      IOControl(0x8004667E /* FIONBIO */,
                reinterpret_cast<uint8_t*>(&nonblocking_be));
  if (XFAILED(status)) {
    return status;
  }
  event_select_handle_ = network_events ? event_handle : X_INVALID_HANDLE_VALUE;
  event_select_mask_ = network_events;

  // Xbox 360 signals the event immediately when requested events (such as
  // FD_WRITE on a writable UDP socket or FD_READ when data is queued) are
  // already ready at the time WSAEventSelect is called; with
  // --xnet_event_select_rearm it also clears an event nothing makes ready.
  if (handle()) {
    std::lock_guard<std::mutex> lock(event_select_mutex);
    if (network_events && cvars::xnet_event_select_rearm) {
      event_select_sockets[handle()] = event_handle;
    } else {
      event_select_sockets.erase(handle());
    }
  }
  if (network_events && kernel_state_) {
    UpdateEventSelect(cvars::xnet_event_select_rearm);
  }
  return X_STATUS_SUCCESS;
}

bool XSocket::EventSelectReady() {
  const uint32_t mask = event_select_mask_;
#ifndef XE_PLATFORM_WIN32
  struct pollfd pfd = {};
  pfd.fd = static_cast<int>(native_handle_);
  if (cvars::xnet_event_select_rearm) {
    if (xam::XNetEventSelectWantsIn(mask)) pfd.events |= POLLIN;
    if (xam::XNetEventSelectWantsOut(mask)) pfd.events |= POLLOUT;
  } else {
    if (mask & xam::kXNetFdRead) pfd.events |= POLLIN;
    if (mask & xam::kXNetFdWrite) pfd.events |= POLLOUT;
  }
  if (!pfd.events || poll(&pfd, 1, 0) <= 0) {
    return false;
  }
  if (!cvars::xnet_event_select_rearm) {
    return ((mask & xam::kXNetFdRead) && (pfd.revents & POLLIN)) ||
           ((mask & xam::kXNetFdWrite) && (pfd.revents & POLLOUT));
  }
  return xam::XNetEventSelectReady(mask, (pfd.revents & POLLIN) != 0,
                                   (pfd.revents & POLLOUT) != 0,
                                   (pfd.revents & (POLLHUP | POLLERR)) != 0);
#else
  return (mask & xam::kXNetFdWrite) && type_ == SOCK_DGRAM;
#endif
}

bool XSocket::UpdateEventSelect(bool rearm) {
  if (!kernel_state_ || !event_select_mask_ ||
      event_select_handle_ == X_INVALID_HANDLE_VALUE) {
    return false;
  }
  const bool ready = EventSelectReady();
  const auto action = xam::XNetEventSelectEventAction(rearm, ready);
  if (action) {
    auto ev =
        kernel_state_->object_table()->LookupObject<XEvent>(event_select_handle_);
    if (ev) {
      if (*action) {
        ev->Set(0, false);
      } else {
        ev->Reset();
      }
    }
  }
  return ready;
}

bool XSocket::PollEventSelectFor(KernelState* kernel_state,
                                 const uint32_t* events, uint32_t count) {
  std::vector<uint32_t> sockets;
  {
    std::lock_guard<std::mutex> lock(event_select_mutex);
    for (const auto& [socket, event] : event_select_sockets) {
      if (std::find(events, events + count, event) != events + count) {
        sockets.push_back(socket);
      }
    }
  }
  bool any = false;
  for (const uint32_t socket_handle : sockets) {
    auto socket =
        kernel_state->object_table()->LookupObject<XSocket>(socket_handle);
    if (!socket) {
      std::lock_guard<std::mutex> lock(event_select_mutex);
      event_select_sockets.erase(socket_handle);
      continue;
    }
    any = true;
    // Only sets: a wait never clears what the title has not seen yet.
    if (socket->event_select_mask_ && socket->EventSelectReady()) {
      auto ev = kernel_state->object_table()->LookupObject<XEvent>(
          socket->event_select_handle_);
      if (ev) {
        ev->Set(0, false);
      }
    }
  }
  return any;
}

X_STATUS XSocket::Connect(N_XSOCKADDR* name, int name_len) {
  last_wsa_error_ = 0;
  EnsureLocalEphemeralBound();
  int ret;
  if (name->address_family == 2 && name_len >= 8) {
    // AF_INET: sa_data holds the big-endian port then the address.
    N_XSOCKADDR_IN in;
    in.sin_family = 2;
    in.sin_port = uint16_t((uint8_t(name->sa_data[0]) << 8) |
                           uint8_t(name->sa_data[1]));
    in.sin_addr = (uint32_t(uint8_t(name->sa_data[2])) << 24) |
                  (uint32_t(uint8_t(name->sa_data[3])) << 16) |
                  (uint32_t(uint8_t(name->sa_data[4])) << 8) |
                  uint32_t(uint8_t(name->sa_data[5]));
    sockaddr_in native;
    ToNativeAddress(in, &native);
    ret = connect(native_handle_, (sockaddr*)&native, sizeof(native));
#ifndef XE_PLATFORM_WIN32
    if (ret < 0) {
      const int connect_errno = errno;
      xam::XNetNoteLanSendFailure(connect_errno, ntohl(native.sin_addr.s_addr),
                                  ntohs(native.sin_port));
      errno = connect_errno;
    }
#endif
  } else {
    ret = connect(native_handle_, (sockaddr*)name, name_len);
  }
  if (ret < 0) {
#ifndef XE_PLATFORM_WIN32
    // POSIX non-blocking connect() reports EINPROGRESS, whereas Xbox 360 and
    // Winsock always report WSAEWOULDBLOCK (0x2733).
    if (errno == EINPROGRESS) {
      last_wsa_error_ = uint32_t(X_WSAError::X_WSAEWOULDBLOCK);
    } else {
      last_wsa_error_ = GetLastWSAError();
    }
#else
    last_wsa_error_ = GetLastWSAError();
#endif
    return X_STATUS_UNSUCCESSFUL;
  }

  return X_STATUS_SUCCESS;
}

X_STATUS XSocket::Bind(N_XSOCKADDR_IN* name, int name_len) {
  last_wsa_error_ = 0;
  // On Linux and Windows (when running under Wine), ports < 1024 require root
  // privileges. Remap to port + 10000 to avoid privilege issues.
  // Note: sin_port is xe::be<uint16_t> which automatically handles endianness,
  // so we use it directly without ntohs/htons.
  const uint16_t original_port = uint16_t(name->sin_port);
  uint16_t host_port = original_port;
  if (original_port && original_port < 1024) {
    host_port = uint16_t(original_port + kPrivilegedPortShift);
    XELOGW("XSocket::Bind: port {} requires privileges, remapping to port {}",
           original_port, host_port);
  }
  const uint32_t local_instance = xam::XNetLocalInstance();
  if (original_port && local_instance) {
    // Same-Mac copy N: its own ports, (N-1) * 100 up.
    const uint16_t offset_port = AddLocalOffset(host_port, local_instance);
    if (offset_port && offset_port != host_port) {
      XELOGI("XSocket::Bind: same-Mac copy {}: port {} on host port {}",
             local_instance, original_port, offset_port);
      host_port = offset_port;
    }
  }

  const uint32_t guest_addr = uint32_t(name->sin_addr);
  std::unique_lock<std::mutex> bound_ports_lock(bound_datagram_ports_mutex,
                                                std::defer_lock);
  if (type_ == SOCK_DGRAM && original_port) {
    bound_ports_lock.lock();
  }
  if (type_ == SOCK_DGRAM &&
      (broadcast_socket_ || original_port == 1000 || original_port == 3074)) {
    // The sharing is for other copies of macXenos. The title itself gets a
    // second socket on the port only if it asked for that: Star Trek and The
    // Darkness II open port 1000 twice and take success for an online session,
    // which then ends with "the connection to the host has been lost".
    if (original_port && !guest_reuseaddr_ &&
        cvars::xnet_console_reuseaddr_rules &&
        IsDatagramPortTakenLocked(guest_addr, host_port)) {
      last_wsa_error_ = uint32_t(X_WSAError::X_WSAEADDRINUSE);
      return X_STATUS_UNSUCCESSFUL;
    }
    int one = 1;
    setsockopt(native_handle_, SOL_SOCKET, SO_REUSEADDR,
               reinterpret_cast<const char*>(&one), sizeof(one));
#ifdef SO_REUSEPORT
    setsockopt(native_handle_, SOL_SOCKET, SO_REUSEPORT,
               reinterpret_cast<const char*>(&one), sizeof(one));
#endif
  }

  if (!original_port && local_instance && cvars::xnet_local_ephemeral_ports) {
    return BindLocalEphemeral(uint32_t(name->sin_addr))
               ? X_STATUS_SUCCESS
               : X_STATUS_UNSUCCESSFUL;
  }

  sockaddr_in native = {};
#if XE_PLATFORM_MAC
  native.sin_len = sizeof(sockaddr_in);
#endif
  native.sin_family = AF_INET;
  native.sin_addr.s_addr = htonl(uint32_t(name->sin_addr));
  native.sin_port = htons(host_port);
  int ret = bind(native_handle_, (sockaddr*)&native, sizeof(native));

  if (ret < 0) {
    last_wsa_error_ = GetLastWSAError();
    return X_STATUS_UNSUCCESSFUL;
  }
  if (bound_ports_lock) {
    bound_datagram_ports[this] = {guest_addr, host_port};
  }

  if (host_port != original_port || (original_port && local_instance)) {
    std::lock_guard<std::mutex> lock(remapped_ports_mutex);
    remapped_ports[host_port] = original_port;
  }
  bound_ = true;
  bound_port_ = host_port;

  return X_STATUS_SUCCESS;
}

bool XSocket::BindLocalEphemeral(uint32_t guest_addr) {
  const uint32_t instance = xam::XNetLocalInstance();
  const uint16_t first = uint16_t(xam::kXNetLocalEphemeralBase +
                                  (instance - 1) *
                                      xam::kXNetLocalEphemeralSpan);
  for (uint16_t i = 0; i < xam::kXNetLocalEphemeralSpan; ++i) {
    const uint16_t port = uint16_t(first + i);
    sockaddr_in native = {};
#if XE_PLATFORM_MAC
    native.sin_len = sizeof(sockaddr_in);
#endif
    native.sin_family = AF_INET;
    native.sin_addr.s_addr = htonl(guest_addr);
    native.sin_port = htons(port);
    if (bind(native_handle_, (sockaddr*)&native, sizeof(native)) == 0) {
      XELOGI("XSocket::Bind: same-Mac copy {}: port 0 on host port {}",
             instance, port);
      std::lock_guard<std::mutex> lock(remapped_ports_mutex);
      remapped_ports[port] = port;
      bound_ = true;
      bound_port_ = port;
      return true;
    }
#ifndef XE_PLATFORM_WIN32
    if (errno != EADDRINUSE) {
      return false;
    }
#endif
  }
  return false;
}

void XSocket::EnsureLocalEphemeralBound() {
  if (!bound_ && xam::XNetLocalInstance() &&
      cvars::xnet_local_ephemeral_ports) {
    BindLocalEphemeral(INADDR_ANY);
  }
}

X_STATUS XSocket::Listen(int backlog) {
  int ret = listen(native_handle_, backlog);
  if (ret < 0) {
    return X_STATUS_UNSUCCESSFUL;
  }

  return X_STATUS_SUCCESS;
}

object_ref<XSocket> XSocket::Accept(N_XSOCKADDR* name, int* name_len) {
  sockaddr n_sockaddr;
  socklen_t n_name_len = sizeof(sockaddr);
  uintptr_t ret = accept(native_handle_, &n_sockaddr, &n_name_len);
  if (ret == -1) {
    std::memset(name, 0, *name_len);
    *name_len = 0;
    return nullptr;
  }

  if (n_sockaddr.sa_family == AF_INET) {
    N_XSOCKADDR_IN in;
    FromNativeAddress(*reinterpret_cast<sockaddr_in*>(&n_sockaddr), &in,
                      cvars::xnet_stream_secure_peers && secure_);
    name->address_family = 2;
    // sa_data: big-endian port, then the big-endian address.
    const uint16_t port = uint16_t(in.sin_port);
    const uint32_t addr = uint32_t(in.sin_addr);
    std::memset(name->sa_data, 0, sizeof(name->sa_data));
    name->sa_data[0] = char(port >> 8);
    name->sa_data[1] = char(port);
    name->sa_data[2] = char(addr >> 24);
    name->sa_data[3] = char(addr >> 16);
    name->sa_data[4] = char(addr >> 8);
    name->sa_data[5] = char(addr);
    *name_len = sizeof(N_XSOCKADDR_IN);
  } else {
    std::memcpy(name, &n_sockaddr, n_name_len);
    *name_len = n_name_len;
  }

  // Create a kernel object to represent the new socket, and copy parameters
  // over.
  auto socket = object_ref<XSocket>(new XSocket(kernel_state_, ret));
  socket->af_ = af_;
  socket->type_ = type_;
  socket->proto_ = proto_;

  return socket;
}

int XSocket::Shutdown(int how) { return shutdown(native_handle_, how); }

int XSocket::Recv(uint8_t* buf, uint32_t buf_len, uint32_t flags) {
  if (type_ == SOCK_DGRAM && xam::XNetTitleIsolation()) {
    // A connected UDP socket: the same tag rules as recvfrom.
    return RecvFrom(buf, buf_len, flags, nullptr, nullptr);
  }
  const int ret =
      int(recv(native_handle_, reinterpret_cast<char*>(buf), buf_len, flags));
  if (ret < 0 && cvars::xnet_stream_wsa_errors) {
    last_wsa_error_ = GetLastWSAError();
  }
  return ret;
}

int XSocket::ReceiveDatagram(uint8_t* buf, uint32_t buf_len, int flags,
                             sockaddr_in* from, uint32_t* from_len,
                             bool* broadcast_dst, uint32_t* if_index) {
  *broadcast_dst = false;
  if (if_index) {
    *if_index = 0;
  }
#if defined(IP_RECVDSTADDR)
  struct iovec iov = {};
  iov.iov_base = buf;
  iov.iov_len = buf_len;
  alignas(struct cmsghdr) uint8_t cbuf[CMSG_SPACE(sizeof(struct in_addr)) +
                                       CMSG_SPACE(64)] = {};
  struct msghdr msg = {};
  msg.msg_name = from;
  msg.msg_namelen = *from_len;
  msg.msg_iov = &iov;
  msg.msg_iovlen = 1;
  msg.msg_control = cbuf;
  msg.msg_controllen = sizeof(cbuf);
  const int ret =
      static_cast<int>(recvmsg(static_cast<int>(native_handle_), &msg, flags));
  *from_len = msg.msg_namelen;
  if (ret >= 0) {
    for (struct cmsghdr* cm = CMSG_FIRSTHDR(&msg); cm != nullptr;
         cm = CMSG_NXTHDR(&msg, cm)) {
      if (cm->cmsg_level == IPPROTO_IP && cm->cmsg_type == IP_RECVDSTADDR &&
          cm->cmsg_len >= CMSG_LEN(sizeof(struct in_addr))) {
        struct in_addr dst = {};
        std::memcpy(&dst, CMSG_DATA(cm), sizeof(dst));
        *broadcast_dst = IsBroadcastDestination(ntohl(dst.s_addr));
      }
#if defined(IP_RECVIF) && (defined(__APPLE__) || defined(__FreeBSD__))
      if (if_index && cm->cmsg_level == IPPROTO_IP &&
          cm->cmsg_type == IP_RECVIF &&
          cm->cmsg_len >= CMSG_LEN(offsetof(struct sockaddr_dl, sdl_index) +
                                   sizeof(uint16_t))) {
        struct sockaddr_dl sdl = {};
        std::memcpy(&sdl, CMSG_DATA(cm),
                    std::min<size_t>(sizeof(sdl),
                                     cm->cmsg_len - CMSG_LEN(0)));
        *if_index = sdl.sdl_index;
      }
#endif
    }
  }
  return ret;
#else
  socklen_t len = socklen_t(*from_len);
  const int ret =
      recvfrom(native_handle_, reinterpret_cast<char*>(buf), buf_len, flags,
               reinterpret_cast<sockaddr*>(from), &len);
  *from_len = uint32_t(len);
  return ret;
#endif
}

uint16_t XSocket::OwnHostPort() {
  if (bound_port_) {
    return bound_port_;
  }
  if (!own_port_cache_) {
    sockaddr_in local = {};
    socklen_t len = sizeof(local);
    if (getsockname(native_handle_, reinterpret_cast<sockaddr*>(&local),
                    &len) == 0 &&
        local.sin_family == AF_INET) {
      own_port_cache_ = ntohs(local.sin_port);
    }
  }
  return own_port_cache_;
}

bool XSocket::IsOwnBroadcast(const sockaddr_in& from, bool broadcast_dst) {
  if (!cvars::xnet_drop_own_broadcasts || !broadcast_dst ||
      from.sin_family != AF_INET) {
    return false;
  }
  const uint16_t own_port = OwnHostPort();
  const uint16_t src_port = ntohs(from.sin_port);
  if (!own_port || src_port != own_port) {
    return false;
  }
  return XSocketIsOwnBroadcast(ntohl(from.sin_addr.s_addr), src_port, own_port,
                               broadcast_dst, LocalHostAddresses());
}

void XSocket::TagDatagram(const uint8_t* payload, uint32_t len,
                          std::vector<uint8_t>* out) {
  out->resize(xam::kXNetGameTagSize + len);
  xam::XNetGameTag tag;
  tag.title_id = xam::XNetGameTagTitle();
  tag.sender = xam::XNetGameTagSender();
  tag.sequence = xam::XNetNextGameTagSequence();
  xam::EncodeXNetGameTag(tag, out->data());
  if (len) {
    std::memcpy(out->data() + xam::kXNetGameTagSize, payload, len);
  }
}

XSocket::Arrival XSocket::CheckGameTag(const uint8_t* data, int n,
                                       const sockaddr_in& from,
                                       bool consume) {
  const uint32_t src = ntohl(from.sin_addr.s_addr);
  xam::XNetGameTag tag;
  if (n < 0 || !xam::DecodeXNetGameTag(data, size_t(n), &tag)) {
    xam::XNetNoteUntaggedDatagram(src, ntohs(from.sin_port), OwnHostPort());
    return Arrival::kUntagged;
  }
  if (tag.title_id != xam::XNetGameTagTitle()) {
    xam::XNetNoteOtherTitleDatagram(src, tag.title_id);
    return Arrival::kOtherTitle;
  }
  // The same datagram again: a Mac on the LAN through two interfaces hears
  // every broadcast once on each.
  if (!cvars::xnet_drop_duplicate_datagrams) {
    return Arrival::kDeliver;
  }
  std::lock_guard<std::mutex> lock(duplicate_mutex_);
  if (duplicates_.Seen(tag.sender, tag.sequence)) {
    static std::atomic<bool> logged{false};
    if (!logged.exchange(true)) {
      XELOGI("XNet: dropped a second copy of a game datagram from "
             "{}.{}.{}.{} (a Mac on the LAN through two interfaces hears "
             "each broadcast twice); logged once",
             src >> 24, (src >> 16) & 0xFF, (src >> 8) & 0xFF, src & 0xFF);
    }
    return Arrival::kDuplicate;
  }
  if (consume) {
    duplicates_.Accept(tag.sender, tag.sequence);
  }
  return Arrival::kDeliver;
}

const char* XSocket::ArrivalName(Arrival arrival) {
  switch (arrival) {
    case Arrival::kUntagged:
      return "drop-untagged";
    case Arrival::kOtherTitle:
      return "drop-title";
    case Arrival::kDuplicate:
      return "drop-dup";
    default:
      return "deliver";
  }
}

bool XSocket::DiscardUndeliverable() {
#ifndef XE_PLATFORM_WIN32
  const bool tags = xam::XNetTitleIsolation();
  if (type_ != SOCK_DGRAM || (!cvars::xnet_drop_own_broadcasts && !tags)) {
    return true;
  }
  {
    // While overlapped receives are posted, their worker reads this socket
    // and drops own broadcasts itself; peeking and discarding here too
    // could throw away a datagram the worker took in between.
    std::lock_guard<std::mutex> g(ov_mutex_);
    if (ov_worker_running_) {
      return true;
    }
  }
  for (;;) {
    uint8_t head[xam::kXNetGameTagSize] = {};
    sockaddr_in from = {};
    uint32_t from_len = sizeof(from);
    bool broadcast_dst = false;
    uint32_t if_index = 0;
    const int n = ReceiveDatagram(head, sizeof(head), MSG_PEEK | MSG_DONTWAIT,
                                  &from, &from_len, &broadcast_dst, &if_index);
    if (n < 0) {
      // EAGAIN: nothing queued. Anything else is left for the title's call.
      return errno != EAGAIN && errno != EWOULDBLOCK;
    }
    if (IsOwnBroadcast(from, broadcast_dst)) {
      TracePacket("drop-own", native_handle_, nullptr, from, 0, n, nullptr,
                  if_index);
    } else if (!tags) {
      return true;
    } else {
      // Only looked at: the title's own read takes (and records) it.
      const Arrival arrival = CheckGameTag(head, n, from, false);
      if (arrival == Arrival::kDeliver) {
        return true;
      }
      TracePacket(ArrivalName(arrival), native_handle_, nullptr, from, 0, n,
                  nullptr, if_index);
    }
    recv(native_handle_, head, sizeof(head), MSG_DONTWAIT);
  }
#else
  return true;
#endif
}

int XSocket::RecvFrom(uint8_t* buf, uint32_t buf_len, uint32_t flags,
                      N_XSOCKADDR_IN* from, uint32_t* from_len) {
  // Pop from secure packets first
  // TODO(DrChat): Enable when I commit XNet
  /*
  {
    std::lock_guard<std::mutex> lock(incoming_packet_mutex_);
    if (incoming_packets_.size()) {
      packet* pkt = (packet*)incoming_packets_.front();
      int data_len = pkt->data_len;
      std::memcpy(buf, pkt->data, std::min((uint32_t)pkt->data_len, buf_len));

      from->sin_family = 2;
      from->sin_addr = pkt->src_ip;
      from->sin_port = pkt->src_port;

      incoming_packets_.pop();
      uint8_t* pkt_ui8 = (uint8_t*)pkt;
      delete[] pkt_ui8;

      return data_len;
    }
  }
  */

  sockaddr_in nfrom = {};
  socklen_t nfromlen = sizeof(sockaddr_in);
  bool is_broadcast_dst = false;
  uint32_t recv_if = 0;
  int ret = -1;
  // --xnet_title_isolation: the datagram arrives with the game tag in front;
  // read it whole into `wire` and hand the title what follows the tag.
  const bool tags = type_ == SOCK_DGRAM && xam::XNetTitleIsolation();
  std::vector<uint8_t> wire;
  if (tags) {
    wire.resize(size_t(buf_len) + xam::kXNetGameTagSize);
  }
  // Repeats when --xnet_version_mismatch=refuse drops the datagram (a peer at
  // another networking version), or when it is this socket's own broadcast
  // (a console never hears those): the title never sees it, and a
  // non-blocking socket then reports WSAEWOULDBLOCK as for an empty queue.
  for (;;) {
    nfrom = {};
    nfromlen = sizeof(sockaddr_in);
    is_broadcast_dst = false;
    if (tags) {
      ret = ReceiveDatagram(wire.data(), uint32_t(wire.size()), int(flags),
                            &nfrom, &nfromlen, &is_broadcast_dst, &recv_if);
    } else if (type_ == SOCK_DGRAM) {
      ret = ReceiveDatagram(buf, buf_len, int(flags), &nfrom, &nfromlen,
                            &is_broadcast_dst, &recv_if);
    } else {
      ret = recvfrom(native_handle_, reinterpret_cast<char*>(buf), buf_len,
                     flags, (sockaddr*)&nfrom, &nfromlen);
    }
    if (ret >= 0 && type_ == SOCK_DGRAM &&
        IsOwnBroadcast(nfrom, is_broadcast_dst)) {
      TracePacket("drop-own", native_handle_, nullptr, nfrom, buf_len, ret,
                  nullptr, recv_if);
#ifndef XE_PLATFORM_WIN32
      if (flags & MSG_PEEK) {
        uint8_t discard = 0;
        recv(native_handle_, &discard, sizeof(discard), MSG_DONTWAIT);
      }
#endif
      continue;
    }
    if (tags && ret >= 0) {
      const Arrival arrival =
          CheckGameTag(wire.data(), ret, nfrom, !(flags & MSG_PEEK));
      if (arrival != Arrival::kDeliver) {
        TracePacket(ArrivalName(arrival), native_handle_, nullptr, nfrom,
                    buf_len, ret, nullptr, recv_if);
#ifndef XE_PLATFORM_WIN32
        if (flags & MSG_PEEK) {
          uint8_t discard = 0;
          recv(native_handle_, &discard, sizeof(discard), MSG_DONTWAIT);
        }
#endif
        continue;
      }
      ret -= int(xam::kXNetGameTagSize);
      if (ret > 0) {
        std::memcpy(buf, wire.data() + xam::kXNetGameTagSize, size_t(ret));
      }
    }
    if (from && ret >= 0) {
      FromNativeAddress(nfrom, from, secure_ && !is_broadcast_dst);
      TracePacket("recv", native_handle_, from, nfrom, buf_len, ret, buf,
                  recv_if);
      // A secure (0.x.y.z) peer: the networking version check counts guest
      // traffic as a session too (a host that never looks the peer up), and
      // may refuse it.
      const uint32_t from_addr = uint32_t(from->sin_addr);
      if (from_addr && !(from_addr >> 24)) {
        if (type_ != SOCK_DGRAM) {
          xam::XNetNotePeerTraffic(from_addr);
        } else if (!xam::XNetFilterPeerDatagram(from_addr, false)) {
          continue;
        }
      }
    }
    break;
  }

  if (from_len) {
    *from_len = nfromlen;
  }

  return ret;
}

int XSocket::Send(const uint8_t* buf, uint32_t buf_len, uint32_t flags) {
  if (type_ == SOCK_DGRAM && xam::XNetTitleIsolation()) {
    // A connected UDP socket: tagged like sendto.
    std::vector<uint8_t> wire;
    TagDatagram(buf, buf_len, &wire);
    const int ret = int(send(native_handle_,
                             reinterpret_cast<const char*>(wire.data()),
                             wire.size(), flags));
    return ret < 0 ? ret : int(buf_len);
  }
  const int ret = int(send(native_handle_, reinterpret_cast<const char*>(buf),
                           buf_len, flags));
  if (ret < 0 && cvars::xnet_stream_wsa_errors) {
    last_wsa_error_ = GetLastWSAError();
  }
  return ret;
}

bool XSocket::VdpGoesPlain(uint32_t to_addr, const uint8_t* buf,
                           uint32_t buf_len) {
  // A plain LAN unicast: not a secure 0.x.y.z peer, loopback or broadcast.
  const bool lan_unicast = (to_addr >> 24) != 0 && (to_addr >> 24) != 127 &&
                           to_addr != 0xFFFFFFFFu && (to_addr & 0xFFu) != 0xFFu;
  return lan_unicast && buf && buf_len >= 2 &&
         xe::load_and_swap<uint16_t>(buf) <= buf_len - 2;
}

// --xnet_trace_send_stack: the guest call stack of a send whose payload
// starts with the given bytes. Frames chain through [r1]; a caller's return
// address is 8 bytes below its frame.
void XNetTraceGuestStack(Memory* memory, const char* what) {
  auto* thread_state = cpu::ThreadState::Get();
  if (!thread_state) {
    return;
  }
  auto* ctx = thread_state->context();
  std::string chain = fmt::format("lr {:08X}", uint32_t(ctx->lr));
  uint32_t sp = uint32_t(ctx->r[1]);
  for (int depth = 0; depth < 16 && sp; ++depth) {
    const uint32_t caller_sp = xe::load_and_swap<uint32_t>(
        memory->TranslateVirtual<const uint8_t*>(sp));
    if (!caller_sp || caller_sp <= sp || caller_sp - sp > 0x100000) {
      break;
    }
    chain += fmt::format(" {:08X}", xe::load_and_swap<uint32_t>(
                                        memory->TranslateVirtual<const uint8_t*>(
                                            caller_sp - 8)));
    sp = caller_sp;
  }
  XELOGI("XNetTrace {}-stack sp {:08X} {}", what, uint32_t(ctx->r[1]), chain);
}

static void TraceSendStack(Memory* memory, const uint8_t* buf,
                           uint32_t buf_len) {
  const std::string& prefix_hex = cvars::xnet_trace_send_stack;
  if (prefix_hex.empty() || prefix_hex.size() % 2 ||
      buf_len < prefix_hex.size() / 2) {
    return;
  }
  for (size_t i = 0; i < prefix_hex.size() / 2; ++i) {
    if (std::stoul(prefix_hex.substr(i * 2, 2), nullptr, 16) != buf[i]) {
      return;
    }
  }
  XNetTraceGuestStack(memory, "send");
}

int XSocket::SendTo(uint8_t* buf, uint32_t buf_len, uint32_t flags,
                    N_XSOCKADDR_IN* to, uint32_t to_len) {
  if (!cvars::xnet_trace_send_stack.empty() && kernel_state_) {
    TraceSendStack(kernel_state_->memory(), buf, buf_len);
  }
  // Send 2 copies of the packet: One to XNet (for network security) and an
  // unencrypted copy for other Xenia hosts.
  // TODO(DrChat): Enable when I commit XNet.
  /*
  auto xam = kernel_state()->GetKernelModule<xam::XamModule>("xam.xex");
  auto xnet = xam->xnet();
  if (xnet) {
    xnet->SendPacket(this, to, buf, buf_len);
  }
  */

  // A secure (0.x.y.z) peer: counted for the networking version check, and
  // with --xnet_version_mismatch=refuse a peer at another version gets
  // nothing (reported as sent: UDP never promises delivery).
  if (to && type_ == SOCK_DGRAM) {
    const uint32_t to_addr = uint32_t(to->sin_addr);
    if (to_addr && !(to_addr >> 24) &&
        !xam::XNetFilterPeerDatagram(to_addr, true)) {
      return int(buf_len);
    }
    // A secure address no longer mapped to anyone (the peer just left, or
    // the title unregistered it): there is no host to send to. Dropped
    // quietly as sent, instead of going out to the 0.x.y.z address itself
    // (EHOSTUNREACH) (--xnet_drop_unmapped_secure_sends).
    if (cvars::xnet_drop_unmapped_secure_sends && to_addr && !(to_addr >> 24) &&
        !xam::XNetLocalInstanceFromGuestAddr(to_addr) &&
        !xam::XNetResolveVirtualToHostIP(to_addr, nullptr)) {
      sockaddr_in nowhere = {};
      nowhere.sin_addr.s_addr = htonl(to_addr);
      nowhere.sin_port = htons(uint16_t(to->sin_port));
      TracePacket("drop-unmapped", native_handle_, to, nowhere, buf_len,
                  int(buf_len));
      static std::atomic<bool> logged{false};
      if (!logged.exchange(true)) {
        XELOGI("XSocket: dropped a send to {}.{}.{}.{}, a secure address no "
               "longer mapped to a peer (it left); logged once",
               to_addr >> 24, (to_addr >> 16) & 0xFF, (to_addr >> 8) & 0xFF,
               to_addr & 0xFF);
      }
      return int(buf_len);
    }
  }

  // A VDP datagram starts with the big-endian length of its game data. That
  // framing belongs to the secure link between consoles; to a plain LAN
  // address (a peer the title only knows from a broadcast it answered) the
  // datagram goes without it, as a plain UDP payload. Call of Duty 4
  // answers its System Link "getinfo" broadcast from its VDP socket to the
  // client's UDP socket, and the client ignores an "infoResponse" that
  // starts with the length.
  const int reported_len = int(buf_len);
  if (cvars::xnet_vdp_insecure_plain && proto_ == Protocol::XE_IPPROTO_VDP &&
      to && type_ == SOCK_DGRAM) {
    const uint32_t to_addr = uint32_t(to->sin_addr);
    if (VdpGoesPlain(to_addr, buf, buf_len)) {
      if (!vdp_plain_logged_) {
        vdp_plain_logged_ = true;
        XELOGI("XSocket: VDP datagram to LAN address {}.{}.{}.{} sent without "
               "its 2-byte game-data length (not a System Link peer)",
               to_addr >> 24, (to_addr >> 16) & 0xFF, (to_addr >> 8) & 0xFF,
               to_addr & 0xFF);
      }
      buf += 2;
      buf_len -= 2;
    }
  }

  // --xnet_title_isolation: the game tag goes in front (traces still show
  // the title's own payload).
  const uint8_t* payload = buf;
  const uint32_t payload_len = buf_len;
  std::vector<uint8_t> tagged;
  if (type_ == SOCK_DGRAM && xam::XNetTitleIsolation()) {
    TagDatagram(buf, buf_len, &tagged);
    buf = tagged.data();
    buf_len = uint32_t(tagged.size());
  }

  EnsureLocalEphemeralBound();
  sockaddr_in nto;
  if (to) {
    ToNativeAddress(*to, &nto);
  }

  if (to && uint32_t(to->sin_addr) == 0xFFFFFFFFu && type_ == SOCK_DGRAM) {
    xam::XNetNoteGameBroadcast();
  }
  if (to && uint32_t(to->sin_addr) == 0xFFFFFFFFu && xam::XNetLocalInstance()) {
    // Same-Mac copies listen at their own offsets: a broadcast goes to each.
    const uint16_t base_port = ntohs(nto.sin_port);
    int best = -1;
    int first_errno = 0;
    for (uint32_t instance = 1; instance <= xam::kXNetLocalInstanceMax;
         ++instance) {
      const uint16_t port = AddLocalOffset(base_port, instance);
      if (!port) {
        continue;
      }
      sockaddr_in copy_to = nto;
      copy_to.sin_port = htons(port);
      int r = sendto(native_handle_, reinterpret_cast<char*>(buf), buf_len,
                     flags, (sockaddr*)&copy_to, sizeof(copy_to));
#ifndef XE_PLATFORM_WIN32
      int send_errno = r < 0 ? errno : 0;
#endif
      TracePacket("send-bcast", native_handle_, to, copy_to, payload_len,
                  r < 0 ? r : int(payload_len), payload);
#ifndef XE_PLATFORM_WIN32
      if (r < 0) {
        xam::XNetNoteLanSendFailure(send_errno, 0xFFFFFFFFu, port);
      }
      if (r < 0 &&
          (send_errno == ENETUNREACH || send_errno == EHOSTUNREACH)) {
        if (cvars::xnet_drop_own_broadcasts && port == OwnHostPort()) {
          // A console never hears its own broadcast: no loopback copy to
          // this socket's own port (other copies' ports still get one).
          r = int(buf_len);
          send_errno = 0;
        } else {
          copy_to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
          r = sendto(native_handle_, reinterpret_cast<char*>(buf), buf_len,
                     flags, (sockaddr*)&copy_to, sizeof(copy_to));
          send_errno = r < 0 ? errno : 0;
        }
      }
      if (r < 0 && !first_errno) {
        first_errno = send_errno;
      }
#endif
      best = std::max(best, r);
    }
#ifndef XE_PLATFORM_WIN32
    if (best < 0 && first_errno) {
      errno = first_errno;
    }
#endif
    return best < 0 ? best : reported_len;
  }

  int ret = sendto(native_handle_, reinterpret_cast<char*>(buf), buf_len, flags,
                   to ? (sockaddr*)&nto : nullptr, to ? sizeof(nto) : 0);
#ifndef XE_PLATFORM_WIN32
  const int send_errno = ret < 0 ? errno : 0;
#endif
  if (to) {
    TracePacket("send", native_handle_, to, nto, payload_len,
                ret < 0 ? ret : int(payload_len), payload);
  }
  if (ret >= 0) {
    // The title sent its whole datagram (a VDP one without its length, or
    // with the game tag in front, included).
    ret = reported_len;
  }
#ifndef XE_PLATFORM_WIN32
  if (ret < 0 && to) {
    xam::XNetNoteLanSendFailure(send_errno, ntohl(nto.sin_addr.s_addr),
                                ntohs(nto.sin_port));
  }
  if (ret < 0 && to && uint32_t(to->sin_addr) == 0xFFFFFFFFu &&
      (send_errno == ENETUNREACH || send_errno == EHOSTUNREACH)) {
    // Offline host fallback: deliver local broadcast to loopback; but not
    // to this socket's own port (a console never hears its own broadcast).
    if (cvars::xnet_drop_own_broadcasts &&
        ntohs(nto.sin_port) == OwnHostPort()) {
      return reported_len;
    }
    nto.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    ret = sendto(native_handle_, reinterpret_cast<char*>(buf), buf_len, flags,
                 (sockaddr*)&nto, sizeof(nto));
    return ret < 0 ? ret : reported_len;
  }
  if (ret < 0) {
    errno = send_errno;
  }
#endif
  return ret;
}

bool XSocket::QueuePacket(uint32_t src_ip, uint16_t src_port,
                          const uint8_t* buf, size_t len) {
  packet* pkt = reinterpret_cast<packet*>(new uint8_t[sizeof(packet) + len]);
  pkt->src_ip = src_ip;
  pkt->src_port = src_port;

  pkt->data_len = (uint16_t)len;
  std::memcpy(pkt->data, buf, len);

  std::lock_guard<std::mutex> lock(incoming_packet_mutex_);
  incoming_packets_.push((uint8_t*)pkt);

  // TODO: Limit on number of incoming packets?
  return true;
}

X_STATUS XSocket::GetSockName(uint8_t* buf, int* buf_len) {
  last_wsa_error_ = 0;
  sockaddr_storage ss = {};
  socklen_t len = sizeof(ss);
  int ret = getsockname(native_handle_, (sockaddr*)&ss, &len);
  if (ret < 0) {
    last_wsa_error_ = GetLastWSAError();
    return X_STATUS_UNSUCCESSFUL;
  }

  if (ss.ss_family == AF_INET && *buf_len >= int(sizeof(XSOCKADDR_IN))) {
    // The guest layout: big-endian family, port and address.
    N_XSOCKADDR_IN in;
    FromNativeAddress(*reinterpret_cast<sockaddr_in*>(&ss), &in);
    XSOCKADDR_IN guest = {};
    guest.sin_family = in.sin_family;
    guest.sin_port = uint16_t(in.sin_port);
    guest.sin_addr = uint32_t(in.sin_addr);
    std::memcpy(buf, &guest, sizeof(guest));
    *buf_len = sizeof(guest);
    return X_STATUS_SUCCESS;
  }

  const int copy = std::min<int>(*buf_len, int(len));
  std::memcpy(buf, &ss, copy);
  *buf_len = copy;
  return X_STATUS_SUCCESS;
}

X_STATUS XSocket::GetPeerName(uint8_t* buf, int* buf_len) {
  last_wsa_error_ = 0;
  sockaddr_storage ss = {};
  socklen_t len = sizeof(ss);
  int ret = getpeername(native_handle_, (sockaddr*)&ss, &len);
  if (ret < 0) {
    last_wsa_error_ = GetLastWSAError();
    return X_STATUS_UNSUCCESSFUL;
  }

  if (ss.ss_family == AF_INET && *buf_len >= int(sizeof(XSOCKADDR_IN))) {
    N_XSOCKADDR_IN in;
    FromNativeAddress(*reinterpret_cast<sockaddr_in*>(&ss), &in);
    XSOCKADDR_IN guest = {};
    guest.sin_family = in.sin_family;
    guest.sin_port = uint16_t(in.sin_port);
    guest.sin_addr = uint32_t(in.sin_addr);
    std::memcpy(buf, &guest, sizeof(guest));
    *buf_len = sizeof(guest);
    return X_STATUS_SUCCESS;
  }

  const int copy = std::min<int>(*buf_len, int(len));
  std::memcpy(buf, &ss, copy);
  *buf_len = copy;
  return X_STATUS_SUCCESS;
}

void XSocket::JoinOverlappedThreadLocked(std::unique_lock<std::mutex>& lock) {
  if (!ov_thread_.joinable()) {
    return;
  }
  std::thread t = std::move(ov_thread_);
  lock.unlock();
  if (t.joinable()) {
    t.join();
  }
  lock.lock();
}

// XWSAOVERLAPPED: Internal (+0), InternalHigh (+4), Offset (+8), OffsetHigh
// (+0xC), hEvent (+0x10). A console keeps the NT status of the operation in
// Internal (STATUS_PENDING while it runs, then HRESULT_FROM_WIN32 of the
// Winsock result) and the byte count in InternalHigh, as Windows does; Xenia
// Edge writes them the same way.
void XSocket::WriteOverlappedStatus(KernelState* ks, uint32_t ov_guest_addr,
                                    uint32_t internal, uint32_t internal_high,
                                    uint32_t flags, bool with_count) {
  if (!cvars::xnet_overlapped_status || !ks || !ov_guest_addr) {
    return;
  }
  EncodeOverlappedStatus(ks->memory()->TranslateVirtual<uint8_t*>(ov_guest_addr),
                         internal, internal_high, flags, with_count);
}

void XSocket::EncodeOverlappedStatus(uint8_t* ov, uint32_t internal,
                                     uint32_t internal_high, uint32_t flags,
                                     bool with_count) {
  if (with_count) {
    xe::store_and_swap<uint32_t>(ov + 0x4, internal_high);
    xe::store_and_swap<uint32_t>(ov + 0x8, flags);
  }
  // Internal last: a title polling it sees the count already in place.
  std::atomic_thread_fence(std::memory_order_release);
  xe::store_and_swap<uint32_t>(ov + 0x0, internal);
}

uint32_t XSocket::OverlappedInternalFor(uint32_t wsa_error) {
  return wsa_error ? (0x80070000u | (wsa_error & 0xFFFFu)) : 0u;
}

X_STATUS XSocket::StartOverlappedRecvFrom(uint32_t ov_guest_addr,
                                          uint32_t event_handle,
                                          uint32_t buf_guest_addr,
                                          uint32_t buf_len,
                                          uint32_t from_guest_addr,
                                          uint32_t fromlen_guest_addr) {
  last_wsa_error_ = 0;
  std::unique_lock<std::mutex> lock(ov_mutex_);
  if (!cvars::xnet_overlapped_recv_queue) {
    // One receive per socket: a new one cancels the one still pending.
    CancelPendingOverlappedLocked(kernel_state_);
  }
  auto same = [ov_guest_addr](const OverlappedRecvState& ov) {
    return ov.ov_guest_addr == ov_guest_addr;
  };
  OverlappedRecvState ov;
  ov.ov_guest_addr = ov_guest_addr;
  ov.event_handle = event_handle;
  ov.buf_guest_addr = buf_guest_addr;
  ov.buf_len = buf_len;
  ov.from_guest_addr = from_guest_addr;
  ov.fromlen_guest_addr = fromlen_guest_addr;
  ov.active = true;

  // Still pending: the new post takes its place in the queue. Forza
  // Motorsport 2 re-posts both of its receives on every poll.
  auto pend = std::find_if(ov_pending_.begin(), ov_pending_.end(), same);
  if (pend != ov_pending_.end()) {
    *pend = ov;
    last_wsa_error_ = uint32_t(X_WSAError::X_WSA_IO_PENDING);
    return X_STATUS_PENDING;
  }
  // Completed but never read: on a console the datagram would still be
  // waiting in the socket, so the new post gets it at once.
  auto done = std::find_if(ov_done_.rbegin(), ov_done_.rend(), same);
  if (cvars::xnet_overlapped_recv_queue && done != ov_done_.rend() &&
      !done->read_by_title && !done->data.empty()) {
    OverlappedRecvState again = ov;
    again.data = std::move(done->data);
    again.from = done->from;
    ov_done_.erase(std::next(done).base());
    DeliverOverlappedLocked(kernel_state_, std::move(again));
    last_wsa_error_ = uint32_t(X_WSAError::X_WSA_IO_PENDING);
    return X_STATUS_PENDING;
  }
  // A reused OVERLAPPED forgets what it held before.
  ov_done_.erase(std::remove_if(ov_done_.begin(), ov_done_.end(), same),
                 ov_done_.end());
  // In progress from here: Internal reads pending until a datagram completes
  // it. Measured on Xbox 360 (tools/xamgen/corpus/xnet_overlapped_status.py):
  // posting does not reset an already-signaled hEvent.
  if (cvars::xnet_overlapped_status) {
    WriteOverlappedStatus(kernel_state_, ov_guest_addr, kStatusPending, 0, 0,
                          true);
  }
  ov_pending_.push_back(ov);

  if (!ov_worker_running_) {
    ov_worker_running_ = true;
    JoinOverlappedThreadLocked(lock);  // a worker that has just finished
    StartOverlappedWorkerLocked();
  }
  last_wsa_error_ = uint32_t(X_WSAError::X_WSA_IO_PENDING);
  return X_STATUS_PENDING;
}

// Posted receives complete in post order, one datagram each, as on the
// console: Forza Motorsport 2 keeps two posted on its discovery socket, and
// with one receive per socket the second cancelled the first and the
// host's answers never reached the title.
void XSocket::StartOverlappedWorkerLocked() {
  const uint64_t fd = native_handle_;
  KernelState* ks = kernel_state_;
  ov_thread_ = std::thread([this, fd, ks]() {
    std::vector<uint8_t> tmp(65536);
    while (true) {
      {
        std::lock_guard<std::mutex> g(ov_mutex_);
        if (ov_pending_.empty()) {
          ov_worker_running_ = false;
          ov_cv_.notify_all();
          return;
        }
      }
#ifndef XE_PLATFORM_WIN32
      struct pollfd pfd = {};
      pfd.fd = static_cast<int>(fd);
      pfd.events = POLLIN;
      int pr = poll(&pfd, 1, 2);
      if (pr <= 0) {
        continue;
      }
      if (pfd.revents & (POLLNVAL | POLLERR)) {
        std::lock_guard<std::mutex> g(ov_mutex_);
        CancelPendingOverlappedLocked(ks);
        ov_worker_running_ = false;
        return;
      }
#endif
      sockaddr_in nfrom = {};
      socklen_t nfromlen = sizeof(nfrom);
      bool implicit_secure = false;
      size_t payload_offset = 0;
      uint32_t recv_if = 0;
#ifndef XE_PLATFORM_WIN32
      bool is_broadcast_dst = false;
      ssize_t n = ReceiveDatagram(tmp.data(), uint32_t(tmp.size()),
                                  MSG_DONTWAIT, &nfrom, &nfromlen,
                                  &is_broadcast_dst, &recv_if);
      if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
        continue;
      }
      // This socket's own broadcast, looped back by the host: a console
      // never hears it, so no posted receive takes it.
      if (n >= 0 && type_ == SOCK_DGRAM &&
          IsOwnBroadcast(nfrom, is_broadcast_dst)) {
        TracePacket("drop-own", fd, nullptr, nfrom, 0, int(n), nullptr,
                    recv_if);
        continue;
      }
      // --xnet_title_isolation: another game's datagram, or one without a
      // game tag, never completes a receive; this title's loses its tag.
      if (n >= 0 && type_ == SOCK_DGRAM && xam::XNetTitleIsolation()) {
        const Arrival arrival = CheckGameTag(tmp.data(), int(n), nfrom, true);
        if (arrival != Arrival::kDeliver) {
          TracePacket(ArrivalName(arrival), fd, nullptr, nfrom, 0, int(n),
                      nullptr, recv_if);
          continue;
        }
        payload_offset = xam::kXNetGameTagSize;
        n -= ssize_t(payload_offset);
      }
      // As RecvFrom: a unicast from a peer the title never looked up shows
      // its secure address once the title has a key (a host sees its
      // joiner as 0.x.y.z, as on a console), a broadcast its LAN address.
      implicit_secure = cvars::xnet_overlapped_secure_from && secure_ &&
                        !is_broadcast_dst;
#else
      fd_set rfds;
      FD_ZERO(&rfds);
      FD_SET(static_cast<SOCKET>(fd), &rfds);
      timeval tv = {0, 2000};
      int pr = select(0, &rfds, nullptr, nullptr, &tv);
      if (pr <= 0) {
        continue;
      }
      int n = recvfrom(fd, reinterpret_cast<char*>(tmp.data()),
                       static_cast<int>(tmp.size()), 0,
                       reinterpret_cast<sockaddr*>(&nfrom), &nfromlen);
#endif
      // A secure (0.x.y.z) peer: the networking version check's first-packet
      // hook and session count, as in RecvFrom; a refused datagram is
      // skipped and the receive keeps waiting.
      if (n >= 0 && type_ == SOCK_DGRAM) {
        N_XSOCKADDR_IN peer_in;
        FromNativeAddress(nfrom, &peer_in, implicit_secure);
        const uint32_t peer_addr = uint32_t(peer_in.sin_addr);
        if (peer_addr && !(peer_addr >> 24) &&
            !xam::XNetFilterPeerDatagram(peer_addr, false)) {
          continue;
        }
      }
      std::lock_guard<std::mutex> g(ov_mutex_);
      if (ov_pending_.empty()) {
        continue;  // cancelled while it arrived: dropped
      }
      OverlappedRecvState ov = ov_pending_.front();
      ov_pending_.pop_front();
      if (n < 0) {
        ov.wsa_error = GetLastWSAError();
        FinishOverlappedLocked(ks, std::move(ov));
        continue;
      }
      N_XSOCKADDR_IN in;
      FromNativeAddress(nfrom, &in, implicit_secure);
      TracePacket("recv-ov", fd, &in, nfrom, ov.buf_len, int(n),
                  tmp.data() + payload_offset, recv_if);
      ov.from.sin_family = in.sin_family;
      ov.from.sin_port = uint16_t(in.sin_port);
      ov.from.sin_addr = uint32_t(in.sin_addr);
      ov.data.assign(tmp.begin() + payload_offset,
                     tmp.begin() + payload_offset + n);
      DeliverOverlappedLocked(ks, std::move(ov));
    }
  });
}

// Copies a received datagram (ov.data, ov.from) into the title's buffers
// and completes the receive.
void XSocket::DeliverOverlappedLocked(KernelState* ks,
                                      OverlappedRecvState&& ov) {
  const uint32_t received = uint32_t(ov.data.size());
  const uint32_t copy_len = std::min(received, ov.buf_len);
  if (ks && ov.buf_guest_addr && copy_len) {
    std::memcpy(ks->memory()->TranslateVirtual(ov.buf_guest_addr),
                ov.data.data(), copy_len);
  }
  if (ks && ov.from_guest_addr) {
    std::memcpy(ks->memory()->TranslateVirtual(ov.from_guest_addr), &ov.from,
                sizeof(ov.from));
  }
  if (ks && ov.fromlen_guest_addr) {
    xe::store_and_swap<uint32_t>(
        ks->memory()->TranslateVirtual(ov.fromlen_guest_addr),
        uint32_t(sizeof(XSOCKADDR_IN)));
  }
  ov.bytes_transferred = copy_len;
  if (received > ov.buf_len) {
    ov.flags = 0x8000u;  // MSG_PARTIAL
    ov.wsa_error = uint32_t(X_WSAError::X_WSAEMSGSIZE);
  } else {
    ov.flags = 0;
    ov.wsa_error = 0;
  }
  FinishOverlappedLocked(ks, std::move(ov));
}

void XSocket::FinishOverlappedLocked(KernelState* ks,
                                     OverlappedRecvState&& ov) {
  ov.completed = true;
  // A failed receive leaves the count and flags as they were; a datagram
  // larger than the buffer (WSAEMSGSIZE) reports what was copied.
  const bool with_count =
      !ov.wsa_error || ov.wsa_error == uint32_t(X_WSAError::X_WSAEMSGSIZE);
  WriteOverlappedStatus(
      ks, ov.ov_guest_addr,
      OverlappedInternalFor(ov.wsa_error),
      ov.bytes_transferred, ov.flags, with_count);
  if (ks && ov.event_handle) {
    auto ev = ks->object_table()->LookupObject<XEvent>(ov.event_handle);
    if (ev) ev->Set(0, false);
  }
  ov_done_.push_back(std::move(ov));
  // Results stay readable until the OVERLAPPED is posted again; keep the
  // newest few in case a title never reads some.
  constexpr size_t kMaxDone = 64;
  if (ov_done_.size() > kMaxDone) {
    ov_done_.erase(ov_done_.begin());
  }
  ov_cv_.notify_all();
}

void XSocket::CancelPendingOverlappedLocked(KernelState* ks) {
  while (!ov_pending_.empty()) {
    OverlappedRecvState ov = ov_pending_.front();
    ov_pending_.pop_front();
    ov.wsa_error = uint32_t(X_WSAError::X_WSAECANCELLED);
    FinishOverlappedLocked(ks, std::move(ov));
  }
}

bool XSocket::GetOverlappedResult(uint32_t ov_guest_addr,
                                  uint32_t* bytes_transferred, bool wait,
                                  uint32_t* flags, uint32_t* out_wsa_error) {
  std::unique_lock<std::mutex> lock(ov_mutex_);
  auto pending = [this, ov_guest_addr]() {
    return std::any_of(ov_pending_.begin(), ov_pending_.end(),
                       [ov_guest_addr](const OverlappedRecvState& ov) {
                         return ov.ov_guest_addr == ov_guest_addr;
                       });
  };
  if (pending()) {
    if (!wait) {
      if (out_wsa_error) {
        *out_wsa_error = uint32_t(X_WSAError::X_WSA_IO_INCOMPLETE);
      }
      return false;
    }
    ov_cv_.wait(lock, [&pending]() { return !pending(); });
  }
  auto it = std::find_if(ov_done_.rbegin(), ov_done_.rend(),
                         [ov_guest_addr](const OverlappedRecvState& ov) {
                           return ov.ov_guest_addr == ov_guest_addr;
                         });
  if (it == ov_done_.rend()) {
    if (out_wsa_error) *out_wsa_error = uint32_t(X_WSAError::X_WSAEINVAL);
    return false;
  }
  const uint32_t err = it->wsa_error;
  const uint32_t xfer = it->bytes_transferred;
  const uint32_t flg = it->flags;
  it->read_by_title = true;
  it->data.clear();
  it->data.shrink_to_fit();
  if (err != 0) {
    if (err == uint32_t(X_WSAError::X_WSAEMSGSIZE)) {
      if (bytes_transferred) *bytes_transferred = xfer;
      if (flags) *flags = flg;
    }
    if (out_wsa_error) *out_wsa_error = err;
    return false;
  }
  if (bytes_transferred) *bytes_transferred = xfer;
  if (flags) *flags = flg;
  if (out_wsa_error) *out_wsa_error = 0;
  return true;
}

X_STATUS XSocket::CancelOverlappedIO() {
  std::unique_lock<std::mutex> lock(ov_mutex_);
  CancelPendingOverlappedLocked(kernel_state_);
  JoinOverlappedThreadLocked(lock);  // the worker stops with nothing pending
  return X_STATUS_SUCCESS;
}

uint32_t XSocket::GetLastWSAError() {
#ifdef XE_PLATFORM_WIN32
  return WSAGetLastError();
#else
  // Titles compare against the Winsock codes the console returns; the raw
  // POSIX errno means nothing to them. Modern Warfare 2 polls a non-blocking
  // socket, got 35 (EAGAIN on macOS) instead of WSAEWOULDBLOCK, reported
  // "Failed to recvfrom() socket, error UNKNOWN ERROR" and relaunched itself
  // until the hop cap.
  const int error = errno;
  switch (error) {
    case EINTR: return 10004;         // WSAEINTR
    case EBADF: return 10009;         // WSAEBADF
    case EACCES: return 10013;        // WSAEACCES
    case EFAULT: return 10014;        // WSAEFAULT
    case EINVAL: return 10022;        // WSAEINVAL
    case EMFILE: return 10024;        // WSAEMFILE
#if EAGAIN != EWOULDBLOCK
    case EAGAIN:
#endif
    case EWOULDBLOCK: return 10035;   // WSAEWOULDBLOCK
    case EINPROGRESS: return 10036;   // WSAEINPROGRESS
    case EALREADY: return 10037;      // WSAEALREADY
    case ENOTSOCK: return 10038;      // WSAENOTSOCK
    case EDESTADDRREQ: return 10039;  // WSAEDESTADDRREQ
    case EMSGSIZE: return 10040;      // WSAEMSGSIZE
    case EPROTOTYPE: return 10041;    // WSAEPROTOTYPE
    case ENOPROTOOPT: return 10042;   // WSAENOPROTOOPT
    case EPROTONOSUPPORT: return 10043;  // WSAEPROTONOSUPPORT
    case ESOCKTNOSUPPORT: return 10044;  // WSAESOCKTNOSUPPORT
    case EOPNOTSUPP: return 10045;    // WSAEOPNOTSUPP
    case EPFNOSUPPORT: return 10046;  // WSAEPFNOSUPPORT
    case EAFNOSUPPORT: return 10047;  // WSAEAFNOSUPPORT
    case EADDRINUSE: return 10048;    // WSAEADDRINUSE
    case EADDRNOTAVAIL: return 10049; // WSAEADDRNOTAVAIL
    case ENETDOWN: return 10050;      // WSAENETDOWN
    case ENETUNREACH: return 10051;   // WSAENETUNREACH
    case ENETRESET: return 10052;     // WSAENETRESET
    case ECONNABORTED: return 10053;  // WSAECONNABORTED
    case ECONNRESET: return 10054;    // WSAECONNRESET
    case ENOBUFS: return 10055;       // WSAENOBUFS
    case EISCONN: return 10056;       // WSAEISCONN
    case ENOTCONN: return 10057;      // WSAENOTCONN
    case ESHUTDOWN: return 10058;     // WSAESHUTDOWN
    case ETOOMANYREFS: return 10059;  // WSAETOOMANYREFS
    case ETIMEDOUT: return 10060;     // WSAETIMEDOUT
    case ECONNREFUSED: return 10061;  // WSAECONNREFUSED
    case ELOOP: return 10062;         // WSAELOOP
    case ENAMETOOLONG: return 10063;  // WSAENAMETOOLONG
    case EHOSTDOWN: return 10064;     // WSAEHOSTDOWN
    case EHOSTUNREACH: return 10065;  // WSAEHOSTUNREACH
    default: return uint32_t(error);
  }
#endif
}

}  // namespace kernel
}  // namespace xe
