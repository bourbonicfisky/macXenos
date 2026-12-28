/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2022 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <random>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "xenia/base/cvar.h"
#include "xenia/base/logging.h"
#include "xenia/emulator.h"
#include "xenia/kernel/kernel_state.h"
#include "xenia/kernel/util/shim_utils.h"
#include "xenia/kernel/xam/xam_module.h"
#include "xenia/kernel/xam/xam_private.h"
#include "xenia/kernel/xam/xnet_local_network.h"
#include "xenia/kernel/xam/xnet_protocol.h"
#include "xenia/kernel/xboxkrnl/xboxkrnl_error.h"
#include "xenia/kernel/xboxkrnl/xboxkrnl_memory.h"
#include "xenia/kernel/xboxkrnl/xboxkrnl_threading.h"
#include "xenia/kernel/xevent.h"
#include "xenia/kernel/xsocket.h"
#include "xenia/kernel/xthread.h"
#include "xenia/ui/imgui_host_notification.h"
#include "xenia/ui/window.h"
#include "xenia/ui/windowed_app_context.h"
#include "xenia/xbox.h"

#ifdef XE_PLATFORM_WIN32
// NOTE: must be included last as it expects windows.h to already be included.
#define _WINSOCK_DEPRECATED_NO_WARNINGS  // inet_addr
#include <winsock2.h>                    // NOLINT(build/include_order)
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#if defined(__APPLE__) || defined(__FreeBSD__)
#include <net/if_dl.h>
#endif
#include <netinet/in.h>
#include <netinet/ip.h>
#include <poll.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>
#include <climits>
#endif

DEFINE_bool(xnet_resolve_own_address, true,
            "XNetXnAddrToInAddr resolves the console's own XNADDR (what "
            "XNetGetTitleXnAddr and a hosted session report) to its address, "
            "and XNetQosListen succeeds. A title that hosts a local or "
            "system-link session looks itself up this way (Shadowrun). false "
            "restores the old stubs, which fail both.",
            "Network");

DEFINE_bool(xnet_console_link, true,
            "Report the network the way a wired Xbox 360 does (measured on "
            "the console, tools/xamgen/corpus/xnet.py): XNetGetTitleXnAddr "
            "returns DHCP|GATEWAY|DNS (0x68), XNetGetEthernetLinkStatus an "
            "active 100 Mbit full-duplex link (0x0B), and a new live listener "
            "is not told the link went down. Otherwise EA's DirtySock "
            "(Madden NFL 06) never sees a usable link and polls "
            "XNetGetTitleXnAddr on every tick. false restores the old "
            "static-address, no-link reports.",
            "Network");

DEFINE_string(xnet_lan_ip, "",
              "Override IPv4 address reported by XNetGetTitleXnAddr (empty = "
              "auto-detect active LAN interface, fallback 127.0.0.1).",
              "Network");

DEFINE_bool(xnet_follow_address_changes, true,
            "Follow this Mac's LAN address while running (a DHCP lease "
            "renewed to another address, as a rotating private Wi-Fi "
            "address does; the network going away and coming back): log the "
            "change, report the new address from then on, and tell known "
            "macXenos peers, which then send to the new address. A session "
            "in progress may drop. false: no watching and no telling peers "
            "(the address is still read when a game asks for it).",
            "Network");

DEFINE_transient_string(
    xnet_lan_ip_test_file, "",
    "Testing: a file holding the IPv4 address System Link reports, read "
    "again every second, so a test can change the address while running "
    "(command line only). Empty: the real address.",
    "Network");

DEFINE_string(xnet_mac_address, "",
              "Override 6-byte MAC address (XX:XX:XX:XX:XX:XX) reported in "
              "XNADDR.abEnet (empty = auto-detect active LAN interface MAC).",
              "Network");

DEFINE_bool(xnet_synthesize_peer_xnaddr, true,
            "XNetInAddrToXnAddr answers for a peer this copy has only "
            "received from (no XNetXnAddrToInAddr of its own yet) with the "
            "XNADDR that peer reports: its LAN address and the MAC macXenos "
            "derives for it. A console learns it from the key exchange; "
            "Halo: Reach refuses a System Link join when the lookup fails. "
            "false restores WSAEINVAL for such peers.",
            "Network");

DECLARE_bool(xnet_trace_packets);
DECLARE_bool(xnet_event_select_rearm);
DECLARE_string(xnet_trace_send_stack);
DECLARE_bool(xnet_overlapped_status);

DEFINE_bool(xnet_one_inaddr_per_peer, true,
            "XNetXnAddrToInAddr gives a console the same address whatever "
            "key it is mapped with (Halo Wars maps its host with the party "
            "key and then the game key). false: a new address per key.",
            "Network");

DEFINE_bool(xnet_session_keys, true,
            "A System Link session's key exchange key from XSessionCreate "
            "counts as registered with XNet, as on a console: a title that "
            "never calls XNetRegisterKey can still map the host "
            "(XNetXnAddrToInAddr with the session ID) and listen for QoS. "
            "Gears of War 2 and 3 and Shadowrun need it to join. false: only "
            "keys from XNetRegisterKey count (the joiner hangs or fails).",
            "Network");

DEFINE_bool(xnet_connect_status_from_traffic, true,
            "XNetGetConnectStatus reports a peer CONNECTED once secure "
            "traffic from it has arrived, as a console does, even if the "
            "title never looked it up. Far Cry 2's host answers a join "
            "request only then. false: such a peer reads LOST (never looked "
            "up) or its lookup status.",
            "Network");

DEFINE_bool(xnet_peer_hello, true,
            "XNetConnect also tells the peer's macXenos this console's XNADDR "
            "(one datagram to its QoS port), the part of a console's key "
            "exchange a title can see: the peer's XNetInAddrToXnAddr then "
            "knows this console before its own lookup. The hello also carries "
            "this copy's System Link networking version, so copies notice a "
            "peer running a different version. false: no hello and no "
            "version check.",
            "Network");

DEFINE_uint32(xnet_qos_port, 3075,
              "UDP port for macXenos LAN XNetQosListen / XNetQosLookup "
              "discovery and RTT probing.",
              "Network");

DEFINE_bool(xnet_local_network_notice, true,
            "When a System Link send fails because macOS Local Network "
            "access is off for macXenos (System Settings > Privacy & "
            "Security > Local Network), log it and tell the player once per "
            "session. Checked only after a title's LAN send fails, and only "
            "the system's own answer counts (a Mac without a network, or a "
            "peer that went away, gets no notice). false: no check.",
            "Network");

DEFINE_uint32(
    xnet_local_instance, 0,
    "System Link between copies of macXenos on one Mac. 0 (default): one "
    "copy per Mac. 1-4: this copy's number; give every copy its own. Copies "
    "share the Mac's address, so copy N binds the game's ports (N-1)*100 "
    "above the usual ones, reports a MAC address that carries N, and sends "
    "System Link broadcasts to every copy's ports. Copy 1 keeps the usual "
    "ports.",
    "Network");

namespace xe {
namespace kernel {
namespace xam {

// https://github.com/G91/TitanOffLine/blob/1e692d9bb9dfac386d08045ccdadf4ae3227bb5e/xkelib/xam/xamNet.h
enum {
  XNCALLER_INVALID = 0x0,
  XNCALLER_TITLE = 0x1,
  XNCALLER_SYSAPP = 0x2,
  XNCALLER_XBDM = 0x3,
  XNCALLER_TEST = 0x4,
  NUM_XNCALLER_TYPES = 0x4,
};

// https://github.com/pmrowla/hl2sdk-csgo/blob/master/common/xbox/xboxstubs.h
typedef struct {
  // FYI: IN_ADDR should be in network-byte order.
  in_addr ina;                   // IP address (zero if not static/DHCP)
  in_addr inaOnline;             // Online IP address (zero if not online)
  xe::be<uint16_t> wPortOnline;  // Online port
  uint8_t abEnet[6];             // Ethernet MAC address
  uint8_t abOnline[20];          // Online identification
} XNADDR;
static_assert(sizeof(XNADDR) == kXNetHelloXnAddrSize);

struct XNDNS {
  xe::be<int32_t> status;
  xe::be<uint32_t> cina;
  in_addr aina[8];
};
static_assert_size(XNDNS, 0x28);

struct XNQOSINFO {
  uint8_t flags;
  uint8_t reserved;
  xe::be<uint16_t> probes_xmit;
  xe::be<uint16_t> probes_recv;
  xe::be<uint16_t> data_len;
  xe::be<uint32_t> data_ptr;
  xe::be<uint16_t> rtt_min_in_msecs;
  xe::be<uint16_t> rtt_med_in_msecs;
  xe::be<uint32_t> up_bits_per_sec;
  xe::be<uint32_t> down_bits_per_sec;
};
static_assert_size(XNQOSINFO, 0x18);

struct XNQOS {
  xe::be<uint32_t> count;
  xe::be<uint32_t> count_pending;
  XNQOSINFO info[1];
};

struct Xsockaddr_t {
  xe::be<uint16_t> sa_family;
  char sa_data[14];
};
static_assert_size(XNQOS, 0x20);

struct X_WSADATA {
  xe::be<uint16_t> version;
  xe::be<uint16_t> version_high;
  char description[256 + 1];
  char system_status[128 + 1];
  xe::be<uint16_t> max_sockets;
  xe::be<uint16_t> max_udpdg;
  xe::be<uint32_t> vendor_info_ptr;
};
static_assert_size(X_WSADATA, 0x190);

struct XAUTH_SETTINGS {
  xe::be<uint32_t> SizeOfStruct;
  xe::be<uint32_t> Flags;
  xe::be<uint32_t> title_buffer;
};
static_assert_size(XAUTH_SETTINGS, 0xC);

struct XWSABUF {
  xe::be<uint32_t> len;
  xe::be<uint32_t> buf_ptr;
};

struct XWSAOVERLAPPED {
  xe::be<uint32_t> internal;
  xe::be<uint32_t> internal_high;
  union {
    struct {
      xe::be<uint32_t> low;
      xe::be<uint32_t> high;
    } offset;  // must be named to avoid GCC error
    xe::be<uint32_t> pointer;
  };
  xe::be<uint32_t> event_handle;
};

#pragma pack(push, 4)
struct X_PERFORMANCE_COUNTERS {
  xe::be<uint32_t> unk1;  // 0x0, sz:0x4
  xe::be<uint32_t> unk2;  // 0x4, sz:0x4
  xe::be<uint32_t> unk3;  // 0x8, sz:0x4
  xe::be<uint64_t>
      unk4;  // 0xC, sz:0x8, set to 0 by NetDll_XHttpResetPerfCounters
  xe::be<uint64_t>
      unk5;  // 0x14, sz:0x8, set to 0 by NetDll_XHttpResetPerfCounters
};
static_assert_size(X_PERFORMANCE_COUNTERS, 0x1C);
#pragma pack(pop)

struct X_HTTP_OBJECT {
  xe::be<uint32_t> caller_type;  // 0x0, sz:0x4, 1 - title
  xe::be<uint32_t> refcount;     // 0x4, sz:0x4
  xe::be<uint32_t> unk2;         // 0x8, sz:0x4
  xe::be<uint32_t>
      unk3;  // 0xc, sz:0x4, set to 0 by xeNetDll_XHttpGetPerfCounters &
             // NetDll_XHttpResetPerfCounters
  X_PERFORMANCE_COUNTERS perf;  // 0x10, sz:0x1c
};
static_assert_size(X_HTTP_OBJECT, 0x2C);

void LoadSockaddr(const uint8_t* ptr, sockaddr* out_addr) {
  out_addr->sa_family = xe::load_and_swap<uint16_t>(ptr + 0);
  switch (out_addr->sa_family) {
    case AF_INET: {
      auto in_addr = reinterpret_cast<sockaddr_in*>(out_addr);
      in_addr->sin_port = xe::load_and_swap<uint16_t>(ptr + 2);
      // Maybe? Depends on type.
      in_addr->sin_addr.s_addr = *(uint32_t*)(ptr + 4);
      break;
    }
    default:
      assert_unhandled_case(out_addr->sa_family);
      break;
  }
}

void StoreSockaddr(const sockaddr& addr, uint8_t* ptr) {
  switch (addr.sa_family) {
    case AF_UNSPEC:
      std::memset(ptr, 0, sizeof(addr));
      break;
    case AF_INET: {
      auto& in_addr = reinterpret_cast<const sockaddr_in&>(addr);
      xe::store_and_swap<uint16_t>(ptr + 0, in_addr.sin_family);
      xe::store_and_swap<uint16_t>(ptr + 2, in_addr.sin_port);
      // Maybe? Depends on type.
      xe::store_and_swap<uint32_t>(ptr + 4, in_addr.sin_addr.s_addr);
      break;
    }
    default:
      assert_unhandled_case(addr.sa_family);
      break;
  }
}

// https://github.com/joolswills/mameox/blob/master/MAMEoX/Sources/xbox_Network.cpp#L136
struct XNetStartupParams {
  uint8_t cfgSizeOfStruct;
  uint8_t cfgFlags;
  uint8_t cfgSockMaxDgramSockets;
  uint8_t cfgSockMaxStreamSockets;
  uint8_t cfgSockDefaultRecvBufsizeInK;
  uint8_t cfgSockDefaultSendBufsizeInK;
  uint8_t cfgKeyRegMax;
  uint8_t cfgSecRegMax;
  uint8_t cfgQosDataLimitDiv4;
  uint8_t cfgQosProbeTimeoutInSeconds;
  uint8_t cfgQosProbeRetries;
  uint8_t cfgQosSrvMaxSimultaneousResponses;
  uint8_t cfgQosPairWaitTimeInSeconds;
};
static_assert_size(XNetStartupParams, 0xD);

// What XNetGetOpt(XNET_OPTID_STARTUP_PARAMS) reads on the console after
// XNetStartup with every setting 0: XAM's defaults in force.
static const XNetStartupParams kXNetDefaultStartupParams = {
    sizeof(XNetStartupParams), 0, 8, 32, 16, 16, 8, 32, 64, 2, 3, 8, 2};

XNetStartupParams xnet_startup_params = kXNetDefaultStartupParams;

static void EnsureLanIdentityMonitor();

dword_result_t NetDll_XNetStartup_entry(dword_t caller,
                                        pointer_t<XNetStartupParams> params) {
  xnet_startup_params = kXNetDefaultStartupParams;
  if (params) {
    assert_true(params->cfgSizeOfStruct == sizeof(XNetStartupParams));
    // A setting left 0 takes XAM's default, which XNetGetOpt then reports.
    const uint8_t* in = reinterpret_cast<const uint8_t*>(params.host_address());
    uint8_t* out = reinterpret_cast<uint8_t*>(&xnet_startup_params);
    out[1] = in[1];
    for (size_t i = 2; i < sizeof(XNetStartupParams); ++i) {
      if (in[i]) {
        out[i] = in[i];
      }
    }
  }

  auto xam = kernel_state()->GetKernelModule<XamModule>("xam.xex");
  // Watch this Mac's LAN address while the title networks.
  EnsureLanIdentityMonitor();

  /*
  if (!xam->xnet()) {
    auto xnet = new XNet(kernel_state());
    xnet->Initialize();

    xam->set_xnet(xnet);
  }
  */

  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetStartup, kNetworking, kImplemented);

// https://github.com/jogolden/testdev/blob/master/xkelib/syssock.h#L46
dword_result_t NetDll_XNetStartupEx_entry(dword_t caller,
                                          pointer_t<XNetStartupParams> params,
                                          dword_t versionReq) {
  // versionReq
  // MW3, Ghosts: 0x20501400

  return NetDll_XNetStartup_entry(caller, params);
}
DECLARE_XAM_EXPORT1(NetDll_XNetStartupEx, kNetworking, kImplemented);

// XNet in-memory session/key/peer/QoS state (matches Xbox 360 control-plane
// semantics for System Link and LAN sessions; cleared on XNetCleanup).
struct XNetPeerEntry {
  XNADDR xnaddr = {};
  std::array<uint8_t, 8> xnkid = {};
  uint32_t connect_status = 0;  // XNET_CONNECT_STATUS_IDLE
};
struct XNetQosListenerEntry {
  bool enabled = false;
  std::vector<uint8_t> data;
  uint32_t bits_per_sec = 0;
  uint32_t requests_received = 0;
  uint32_t requests_answered = 0;
  uint32_t data_bytes_sent = 0;
};
struct XNetQosLookupTask {
  std::atomic<bool> cancel{false};
  std::thread worker;
};

static std::mutex xnet_state_mutex;
static std::map<std::array<uint8_t, 8>, std::array<uint8_t, 16>> xnet_keys;
// Keys of live XSessionCreate sessions (--xnet_session_keys).
static XNetSessionKeys xnet_session_keys;
static std::map<uint32_t, XNetPeerEntry> xnet_peers;
static std::map<uint32_t, uint32_t> xnet_learned_hosts;
// Secure (0.x.y.z) peers that sent this console a datagram: XNetGetConnectStatus
// reports them CONNECTED (--xnet_connect_status_from_traffic).
static std::set<uint32_t> xnet_heard_peers;
// XNADDRs peers announced with a hello, by the IN_ADDR inbound packets from
// that peer get (same keying as xnet_peers).
static std::map<uint32_t, XNetPeerEntry> xnet_hello_peers;
// Peers' System Link networking versions (xnet_protocol.h), same keys.
static XNetPeerVersionTable xnet_peer_versions;
// Where to resend a hello that asked a peer for its version (same keys), until
// it is resent once (XNetPeerVersionTable::kResend).
struct XNetPendingHello {
  XNADDR xnaddr = {};
  std::array<uint8_t, 8> xnkid = {};
};
static std::map<uint32_t, XNetPendingHello> xnet_pending_hellos;
static std::map<std::array<uint8_t, 8>, XNetQosListenerEntry>
    xnet_qos_listeners;
static std::map<uint32_t, std::unique_ptr<XNetQosLookupTask>>
    xnet_qos_lookups;
static uint32_t xnet_next_virtual_ip = 1;  // 0.0.0.1, 0.0.0.2, ...
// Peers whose LAN address changed (--xnet_follow_address_changes): their hello
// named the old one. Under xnet_state_mutex.
static XNetMovedHosts xnet_moved_hosts;

// Senders of untagged or other-title datagrams already logged, older peers
// already shown, and peers asked for their version because they sent
// untagged datagrams (by the IN_ADDR their hello is keyed with). For the life
// of the process.
static std::mutex xnet_foreign_mutex;
static std::set<std::pair<uint32_t, uint32_t>> xnet_foreign_logged;
static std::set<uint32_t> xnet_older_peers_shown;
static std::set<uint32_t> xnet_untagged_peers;
// Discovery probes (XNetNoteGameBroadcast): when the last went out, and how
// many did.
static std::chrono::steady_clock::time_point xnet_discovery_probe_at;
static uint32_t xnet_discovery_probes = 0;

static void ShowOlderPeerNotice(uint32_t peer_ip, uint32_t peer_version);

static std::string Ipv4String(uint32_t ip) {
  return fmt::format("{}.{}.{}.{}", ip >> 24, (ip >> 16) & 0xFF,
                     (ip >> 8) & 0xFF, ip & 0xFF);
}


// Lightweight LAN QoS UDP protocol for macXenos <-> macXenos XNetQosListen /
// XNetQosLookup exchange.
constexpr uint8_t kQosMagic[4] = {'X', 'Q', 'O', 'S'};
constexpr uint8_t kQosVersion = 1;
constexpr uint8_t kQosTypeReq = 0;
constexpr uint8_t kQosTypeRsp = 1;
// XNetConnect -> the peer's QoS port: the sender's XNADDR (after the header)
// and its networking version (see xnet_protocol.h).
constexpr uint8_t kQosTypeHello = kXNetHelloType;
static_assert(kQosVersion == kXNetHelloFrameVersion);
constexpr size_t kQosHeaderSize = 26;  // 4+1+1+2+4+8+6
constexpr uint32_t kMaxQosDataBytes = 1024;
// From networking v2 (--xnet_title_isolation) a request names the title:
// 'XMXT' and the title ID (big-endian) after the header. A request has no
// payload, so a v1 responder never reads it; a v2 responder ignores another
// title's requests.
constexpr uint8_t kQosTitleMagic[4] = {'X', 'M', 'X', 'T'};
constexpr size_t kQosTitleExtensionSize = 8;

static std::mutex xnet_qos_responder_mutex;
static std::atomic<bool> xnet_qos_responder_stop{false};
static std::thread xnet_qos_responder_thread;

static void FillTitleXnAddrInternal(XNADDR* addr_ptr);
static XNetLanIdentity DetectLanIdentityNow();

// This Mac's LAN identity (xnet_protocol.h XNetLanIdentityTracker), read at
// most once a second; the monitor thread (--xnet_follow_address_changes) reads
// it every second while a title uses XNet, so a change is noticed even while
// the game is idle.
static std::mutex xnet_identity_mutex;
static XNetLanIdentityTracker xnet_identity_tracker;
static std::chrono::steady_clock::time_point xnet_identity_stamp;
static std::mutex xnet_identity_monitor_mutex;
static std::condition_variable xnet_identity_monitor_cv;
static bool xnet_identity_monitor_stop = false;
static std::thread xnet_identity_monitor_thread;
// Changes seen by any thread, handled (logged, announced) by the monitor
// thread only: a reader may hold xnet_state_mutex, which announcing takes.
static std::vector<XNetLanIdentityTracker::Change> xnet_identity_changes;
static void OnLanIdentityChanged(const XNetLanIdentityTracker::Change& change);
static void EnsureLanIdentityMonitor();

static XNetLanIdentity CurrentLanIdentity() {
  const auto now = std::chrono::steady_clock::now();
  std::optional<XNetLanIdentityTracker::Change> change;
  XNetLanIdentity identity;
  {
    std::lock_guard<std::mutex> lock(xnet_identity_mutex);
    if (xnet_identity_tracker.known() &&
        now - xnet_identity_stamp < std::chrono::seconds(1)) {
      return xnet_identity_tracker.current();
    }
    change = xnet_identity_tracker.Update(DetectLanIdentityNow());
    xnet_identity_stamp = now;
    identity = xnet_identity_tracker.current();
    if (change && cvars::xnet_follow_address_changes) {
      xnet_identity_changes.push_back(*change);
    }
  }
  if (change && cvars::xnet_follow_address_changes) {
    EnsureLanIdentityMonitor();
    xnet_identity_monitor_cv.notify_all();
  }
  return identity;
}

// An XNADDR this process reported before its address changed (a title may
// still hold it, Shadowrun looks its own host address up).
static bool WasOwnIdentity(const XNADDR& addr) {
  std::array<uint8_t, 6> mac;
  std::memcpy(mac.data(), addr.abEnet, 6);
  std::lock_guard<std::mutex> lock(xnet_identity_mutex);
  return xnet_identity_tracker.WasOwn(ntohl(addr.ina.s_addr), mac);
}

static void EnsureLanIdentityMonitor() {
  if (!cvars::xnet_follow_address_changes) {
    return;
  }
  std::lock_guard<std::mutex> lock(xnet_identity_monitor_mutex);
  if (xnet_identity_monitor_thread.joinable()) {
    return;
  }
  xnet_identity_monitor_stop = false;
  xnet_identity_monitor_thread = std::thread([]() {
    std::unique_lock<std::mutex> lock(xnet_identity_monitor_mutex);
    while (!xnet_identity_monitor_stop) {
      lock.unlock();
      CurrentLanIdentity();
      std::vector<XNetLanIdentityTracker::Change> changes;
      {
        std::lock_guard<std::mutex> identity_lock(xnet_identity_mutex);
        changes.swap(xnet_identity_changes);
      }
      for (const auto& change : changes) {
        OnLanIdentityChanged(change);
      }
      lock.lock();
      xnet_identity_monitor_cv.wait_for(lock, std::chrono::seconds(1), []() {
        if (xnet_identity_monitor_stop) {
          return true;
        }
        std::lock_guard<std::mutex> identity_lock(xnet_identity_mutex);
        return !xnet_identity_changes.empty();
      });
    }
  });
}

static void StopLanIdentityMonitor() {
  std::thread to_join;
  {
    std::lock_guard<std::mutex> lock(xnet_identity_monitor_mutex);
    xnet_identity_monitor_stop = true;
    to_join = std::move(xnet_identity_monitor_thread);
  }
  xnet_identity_monitor_cv.notify_all();
  if (to_join.joinable()) {
    to_join.join();
  }
}

uint32_t XNetLocalInstance() {
  const uint32_t instance = cvars::xnet_local_instance;
  return instance <= kXNetLocalInstanceMax ? instance : 0;
}

uint16_t XNetLocalPortOffset(uint32_t instance) {
  if (!XNetLocalInstance() || instance < 1 ||
      instance > kXNetLocalInstanceMax) {
    return 0;
  }
  return uint16_t((instance - 1) * kXNetLocalPortStride);
}

uint32_t XNetLocalInstanceFromGuestAddr(uint32_t guest_addr) {
  if (!XNetLocalInstance()) {
    return 0;
  }
  const uint32_t base = guest_addr & ~0xFFu;
  const uint32_t instance = guest_addr & 0xFFu;
  if ((base != kXNetLocalAliasBase && base != kXNetLocalSecureBase) ||
      instance < 1 || instance > kXNetLocalInstanceMax) {
    return 0;
  }
  return instance;
}

// The LAN address this copy reports, host order (CurrentLanIdentity: read at
// most once a second; it runs per packet on the same-Mac path).
static uint32_t OwnLanIpCached() { return CurrentLanIdentity().ip; }

bool XNetIsLocalHostAddr(uint32_t host_ip) {
  return host_ip == INADDR_LOOPBACK || host_ip == OwnLanIpCached();
}

// The same-Mac copy an XNADDR names (see DetectLanIdentity), else 0.
static uint32_t LocalInstanceFromXnAddr(const XNADDR& addr) {
  if (!XNetLocalInstance()) {
    return 0;
  }
  const uint32_t ip = ntohl(addr.ina.s_addr);
  if (ip != OwnLanIpCached() || addr.abEnet[0] != 0x02 ||
      addr.abEnet[1] < 0x58 || addr.abEnet[1] > 0x57 + kXNetLocalInstanceMax ||
      addr.abEnet[2] != uint8_t(ip >> 24) ||
      addr.abEnet[3] != uint8_t(ip >> 16) ||
      addr.abEnet[4] != uint8_t(ip >> 8) || addr.abEnet[5] != uint8_t(ip)) {
    return 0;
  }
  return uint32_t(addr.abEnet[1] - 0x57);
}

// A key XNet holds, or (--xnet_session_keys) a live XSessionCreate session,
// whose key a console registers: then a unicast from a peer the title never
// looked up comes from its secure address. Caller holds xnet_state_mutex.
static bool HaveAnyXnetKeyLocked() {
  return !xnet_keys.empty() ||
         (cvars::xnet_session_keys && xnet_session_keys.live_sessions() > 0);
}

bool XNetHasKeys() {
  std::lock_guard<std::mutex> lock(xnet_state_mutex);
  return HaveAnyXnetKeyLocked();
}

static bool IsZeroMac(const uint8_t mac[6]) {
  return (mac[0] | mac[1] | mac[2] | mac[3] | mac[4] | mac[5]) == 0;
}

static void StopQosResponder() {
  std::thread to_join;
  {
    std::lock_guard<std::mutex> lock(xnet_qos_responder_mutex);
    xnet_qos_responder_stop.store(true);
    if (xnet_qos_responder_thread.joinable()) {
      to_join = std::move(xnet_qos_responder_thread);
    }
  }
  if (to_join.joinable()) {
    to_join.join();
  }
}

static uint32_t DeterministicVirtualIP(uint32_t host_ip_host_order);

// How a peer is named in logs and notices: its LAN address, and which copy
// for another copy on this Mac.
static std::string PeerLabel(const XNADDR& peer) {
  const uint32_t ip = ntohl(peer.ina.s_addr);
  std::string label = fmt::format("{}.{}.{}.{}", ip >> 24, (ip >> 16) & 0xFF,
                                  (ip >> 8) & 0xFF, ip & 0xFF);
  if (const uint32_t instance = LocalInstanceFromXnAddr(peer)) {
    label += fmt::format(" (copy {})", instance);
  }
  return label;
}

// Shows a peer's version difference to the user (the table decides when:
// once a game joins that peer, once per peer and version).
static void ShowPeerVersionNotice(const XNetPeerVersionTable::Notice& notice) {
  XELOGW("XNet: notice for {}: v{} vs v{}{}", notice.peer, notice.peer_version,
         notice.our_version, notice.refused ? " (refused)" : "");
  KernelState* ks = kernel_state();
  Emulator* emulator = ks ? ks->emulator() : nullptr;
  ui::Window* window = emulator ? emulator->display_window() : nullptr;
  ui::ImGuiDrawer* drawer = emulator ? emulator->imgui_drawer() : nullptr;
  if (!window || !drawer) {
    return;
  }
  window->app_context().CallInUIThread(
      [drawer, title = XNetVersionNoticeTitle(notice),
       text = XNetVersionNoticeText(notice)]() {
        XELOGI("XNet: notice shown: {}", title);
        new xe::ui::HostNotificationWindow(drawer, title, text, 0);
      });
}

// macOS Local Network privacy (xnet_local_network.h): one check at a time,
// one notice per session. Never destroyed: a check thread may still be
// waiting when the process exits.
static XNetLocalNetworkMonitor& xnet_local_network_monitor =
    *new XNetLocalNetworkMonitor();

static void ShowLocalNetworkNotice() {
  KernelState* ks = kernel_state();
  Emulator* emulator = ks ? ks->emulator() : nullptr;
  ui::Window* window = emulator ? emulator->display_window() : nullptr;
  ui::ImGuiDrawer* drawer = emulator ? emulator->imgui_drawer() : nullptr;
  if (!window || !drawer) {
    return;
  }
  window->app_context().CallInUIThread([drawer]() {
    XELOGI("XNet: notice shown: {}", XNetLocalNetworkNoticeTitle());
    new xe::ui::HostNotificationWindow(drawer, XNetLocalNetworkNoticeTitle(),
                                       XNetLocalNetworkNoticeText(), 0);
  });
}

void XNetNoteLanSendFailure(int error, uint32_t dst_host_order,
                            uint16_t port) {
  if (!cvars::xnet_local_network_notice) {
    return;
  }
  using Clock = XNetLocalNetworkMonitor::Clock;
  if (!xnet_local_network_monitor.OnSendFailure(error, dst_host_order,
                                                Clock::now())) {
    return;
  }
  XELOGI(
      "XNet: a send to {}.{}.{}.{}:{} failed with EHOSTUNREACH; checking "
      "macOS Local Network access",
      dst_host_order >> 24, (dst_host_order >> 16) & 0xFF,
      (dst_host_order >> 8) & 0xFF, dst_host_order & 0xFF, port);
  // Off the title's thread: the probe waits on Network.framework, and a
  // denial is confirmed kConfirmDelay later. Detached: it holds nothing of
  // the kernel's, and the notice looks the kernel up only when it is shown.
  std::thread([dst_host_order, port]() {
    for (;;) {
      XNetLocalNetworkMonitor::Probe probe;
      probe.lan_interface = XNetHasLanInterface(XNetListInterfaces());
      if (probe.lan_interface) {
        probe.path = XNetProbeLanPath(dst_host_order, port,
                                      std::chrono::milliseconds(2000));
      }
      const auto verdict =
          xnet_local_network_monitor.OnProbe(probe, Clock::now());
      XELOGI("XNet: Local Network check: LAN interface {}, path {}: {}",
             probe.lan_interface ? "up" : "none", XNetLanPathName(probe.path),
             verdict.reason);
      if (verdict.step ==
          XNetLocalNetworkMonitor::Step::kConfirmLater) {
        std::this_thread::sleep_for(XNetLocalNetworkMonitor::kConfirmDelay);
        continue;
      }
      if (verdict.step == XNetLocalNetworkMonitor::Step::kNotify) {
        XELOGW("{}", XNetLocalNetworkLogLine(dst_host_order));
        ShowLocalNetworkNotice();
      }
      return;
    }
  }).detach();
}

// A peer's version was learned (hello, or silence): log a difference once
// (browsing too), and show it if a game already joined that peer.
static void ReportPeerVersion(const XNetPeerVersionTable::Update& update) {
  if (update.log) {
    XELOGW("{}", XNetVersionLogLine(*update.log));
    if (!update.notice) {
      XELOGI("XNet: no notice for {} yet: no game has joined it",
             update.log->peer);
    }
  }
  if (update.notice) {
    ShowPeerVersionNotice(*update.notice);
  }
}

// Tells the peer's macXenos (its QoS responder) this console's XNADDR, as a
// console's key exchange does before the first secure packet, and this
// copy's networking version.
static std::vector<uint8_t> BuildPeerHello(const std::array<uint8_t, 8>& kid,
                                           uint8_t flags,
                                           uint32_t previous_ip) {
  XNADDR own = {};
  FillTitleXnAddrInternal(&own);
  XNetHello hello;
  hello.xnkid = kid;
  std::memcpy(hello.xnaddr.data(), &own, sizeof(own));
  hello.protocol_version = XNetAdvertisedProtocolVersion();
  // Version 0 (only by --xnet_protocol_version_override) sends the
  // unversioned hello of early 1.2 builds.
  hello.versioned = hello.protocol_version != 0;
  hello.flags = flags;
  hello.build = XNetLocalBuildName();
  hello.title_id = XNetGameTagTitle();
  hello.previous_ip = previous_ip;
  return EncodeXNetHello(hello);
}

static void SendHelloTo(const std::vector<uint8_t>& msg, const sockaddr_in& to,
                        bool broadcast) {
#ifdef XE_PLATFORM_WIN32
  SOCKET fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if (fd == INVALID_SOCKET) return;
#else
  int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  if (fd < 0) return;
#endif
  if (broadcast) {
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, reinterpret_cast<const char*>(&one),
               sizeof(one));
  }
  sendto(fd, reinterpret_cast<const char*>(msg.data()), int(msg.size()), 0,
         reinterpret_cast<const sockaddr*>(&to), sizeof(to));
#ifdef XE_PLATFORM_WIN32
  closesocket(fd);
#else
  close(fd);
#endif
}

static void SendPeerHello(const XNADDR& peer, const std::array<uint8_t, 8>& kid,
                          uint8_t flags, uint32_t previous_ip = 0) {
  sockaddr_in to = {};
#if XE_PLATFORM_MAC
  to.sin_len = sizeof(sockaddr_in);
#endif
  to.sin_family = AF_INET;
  if (const uint32_t instance = LocalInstanceFromXnAddr(peer)) {
    to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    to.sin_port =
        htons(uint16_t(cvars::xnet_qos_port + XNetLocalPortOffset(instance)));
  } else {
    uint32_t ip = ntohl(peer.ina.s_addr);
    {
      std::lock_guard<std::mutex> lock(xnet_state_mutex);
      ip = xnet_moved_hosts.Resolve(ip);
    }
    to.sin_addr.s_addr = htonl(ip);
    to.sin_port = htons(uint16_t(cvars::xnet_qos_port));
  }
  if (!to.sin_addr.s_addr) {
    return;
  }
  SendHelloTo(BuildPeerHello(kid, flags, previous_ip), to, false);
}

// This Mac's address changed (CurrentLanIdentity): tell every peer this copy
// knows, and the LAN (copies whose QoS port is open), with a hello naming the
// old address, so they send to the new one. Same-Mac copies share the address
// and notice the change themselves.
static void AnnounceAddressChange(uint32_t previous_ip, uint32_t current_ip) {
  std::vector<std::pair<XNADDR, std::array<uint8_t, 8>>> targets;
  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    std::set<uint32_t> seen;
    auto add = [&](const XNADDR& addr, const std::array<uint8_t, 8>& kid) {
      const uint32_t ip = ntohl(addr.ina.s_addr);
      // This Mac's own addresses (same-Mac copies) are skipped.
      if (!ip || (ip >> 24) == 127 || ip == previous_ip || ip == current_ip ||
          !seen.insert(xnet_moved_hosts.Resolve(ip)).second) {
        return;
      }
      targets.emplace_back(addr, kid);
    };
    for (const auto& [key, entry] : xnet_peers) {
      add(entry.xnaddr, entry.xnkid);
    }
    for (const auto& [key, entry] : xnet_hello_peers) {
      add(entry.xnaddr, entry.xnkid);
    }
    for (const auto& [key, ip] : xnet_learned_hosts) {
      XNADDR addr = {};
      addr.ina.s_addr = htonl(ip);
      add(addr, {});
    }
  }
  for (const auto& [addr, kid] : targets) {
    SendPeerHello(addr, kid, 0, previous_ip);
  }
  sockaddr_in to = {};
#if XE_PLATFORM_MAC
  to.sin_len = sizeof(sockaddr_in);
#endif
  to.sin_family = AF_INET;
  to.sin_addr.s_addr = htonl(INADDR_BROADCAST);
  to.sin_port = htons(uint16_t(cvars::xnet_qos_port));
  SendHelloTo(BuildPeerHello({}, 0, previous_ip), to, true);
  XELOGI("XNet: told {} known peer{} and the LAN (QoS port {}) about the new "
         "address",
         targets.size(), targets.size() == 1 ? "" : "s",
         uint32_t(cvars::xnet_qos_port));
}

static void OnLanIdentityChanged(const XNetLanIdentityTracker::Change& change) {
  using Kind = XNetLanIdentityTracker::Change::Kind;
  const auto ip_text = [](uint32_t ip) {
    return fmt::format("{}.{}.{}.{}", ip >> 24, (ip >> 16) & 0xFF,
                       (ip >> 8) & 0xFF, ip & 0xFF);
  };
  switch (change.kind) {
    case Kind::kChanged:
      XELOGW("XNet: this Mac's LAN address changed from {} to {} ({}); a "
             "System Link session in progress may drop, the next one uses "
             "the new address",
             ip_text(change.before.ip), ip_text(change.after.ip),
             change.after.interface_name);
      break;
    case Kind::kLost:
      XELOGW("XNet: this Mac has no LAN address now (was {} on {}); System "
             "Link waits for the network to come back",
             ip_text(change.before.ip), change.before.interface_name);
      return;
    case Kind::kBack:
      XELOGW("XNet: this Mac has a LAN address again: {} ({}){}",
             ip_text(change.after.ip), change.after.interface_name,
             change.previous_lan_ip
                 ? fmt::format(", was {} before the network went away",
                               ip_text(change.previous_lan_ip))
                 : std::string(", the same as before"));
      break;
  }
  if (change.previous_lan_ip && cvars::xnet_peer_hello) {
    AnnounceAddressChange(change.previous_lan_ip, change.after.ip);
  }
}

// A peer's hello (see kQosTypeHello): remember its XNADDR under the IN_ADDR
// its packets arrive with here, and its networking version. `from_ip` is the
// datagram's source (host order).
static void NotePeerHello(const uint8_t* msg, size_t length, uint32_t from_ip) {
  XNetHello hello;
  if (!DecodeXNetHello(msg, length, &hello)) {
    return;
  }
  XNADDR peer = {};
  std::memcpy(&peer, hello.xnaddr.data(), sizeof(peer));
  const uint32_t peer_ip = ntohl(peer.ina.s_addr);
  if (XNetTitleIsolation() && hello.has_v2_tail && hello.title_id &&
      XNetGameTagTitle() && hello.title_id != XNetGameTagTitle()) {
    // Another game's copy: nothing of it is this game's business (its
    // datagrams never reach this game either). Answer, so it learns this
    // copy's version, but record nothing.
    XNetNoteOtherTitleDatagram(peer_ip ? peer_ip : from_ip, hello.title_id);
    if ((hello.flags & kXNetHelloWantReply) &&
        !(hello.flags & kXNetHelloIsReply)) {
      SendPeerHello(peer, hello.xnkid, kXNetHelloIsReply);
    }
    return;
  }
  uint32_t in_addr = 0;
  if (const uint32_t instance = LocalInstanceFromXnAddr(peer)) {
    if (instance == XNetLocalInstance()) {
      return;
    }
    in_addr = kXNetLocalSecureBase | instance;
  } else if (peer_ip && !XNetIsLocalHostAddr(peer_ip)) {
    // Keyed by the address the peer reports, not the datagram's source: a
    // Mac with two interfaces on the LAN may send from the other one.
    in_addr = DeterministicVirtualIP(peer_ip);
  } else {
    return;
  }
  XNetPeerEntry entry;
  entry.xnaddr = peer;
  entry.xnkid = hello.xnkid;
  bool fresh;
  // A peer whose address changed names the old one: what this copy sends to
  // the old address goes to the new one from now on, and its packets from
  // the new one keep the address the title knows it by.
  const bool moved = cvars::xnet_follow_address_changes &&
                     hello.has_v2_tail && hello.previous_ip &&
                     hello.previous_ip != peer_ip &&
                     !XNetLocalInstanceFromGuestAddr(in_addr);
  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    fresh = !xnet_hello_peers.contains(in_addr);
    xnet_hello_peers[in_addr] = entry;
    if (moved) {
      xnet_moved_hosts.Note(hello.previous_ip, peer_ip);
      for (auto& [key, host_ip] : xnet_learned_hosts) {
        if (host_ip == hello.previous_ip) {
          host_ip = peer_ip;
        }
      }
    }
  }
  if (moved) {
    XELOGI("XNet: the macXenos at {} moved to {}; traffic for it follows",
           Ipv4String(hello.previous_ip), Ipv4String(peer_ip));
  }
  const std::string label = PeerLabel(peer);
  const uint32_t our_version = XNetAdvertisedProtocolVersion();
  const auto known_before = xnet_peer_versions.SourceOf(in_addr);
  const auto update = xnet_peer_versions.OnHello(
      in_addr, label, hello, our_version, XNetPeerVersionTable::Clock::now(),
      XNetVersionMismatchPolicy());
  if (fresh ||
      known_before != XNetPeerVersionTable::Source::kVersionedHello) {
    XELOGI("XNet hello: {:08X} is {} MAC={:02X}:{:02X}:{:02X}:{:02X}:{:02X}:"
           "{:02X}, System Link networking v{}{}{}",
           in_addr, label, peer.abEnet[0], peer.abEnet[1], peer.abEnet[2],
           peer.abEnet[3], peer.abEnet[4], peer.abEnet[5],
           hello.protocol_version,
           hello.versioned ? ", macXenos " : " (unversioned hello)",
           hello.versioned ? hello.build : std::string());
  }
  ReportPeerVersion(update);
  // A peer asked because it sent untagged game datagrams: an older
  // macXenos, which can't play with this one.
  if (XNetTitleIsolation() &&
      !XNetVersionsCanPlay(hello.versioned ? hello.protocol_version : 0,
                           our_version)) {
    // Asked because it sent untagged game datagrams, or it answers a
    // discovery probe (a hosting copy keeps its QoS port open).
    bool asked = false;
    {
      std::lock_guard<std::mutex> lock(xnet_foreign_mutex);
      asked = xnet_untagged_peers.contains(in_addr) ||
              (xnet_discovery_probes && (hello.flags & kXNetHelloIsReply));
    }
    if (asked) {
      ShowOlderPeerNotice(peer_ip,
                          hello.versioned ? hello.protocol_version : 0);
    }
  }
  // A Mac on the LAN twice (Wi-Fi and Ethernet) may send its game packets
  // from the address it does not report: its version also goes under the
  // address the hello came from, so its traffic is not taken for a silent
  // (version 0) peer.
  // (The difference was already logged under the reported address; a
  // notice comes from whichever address the game's session runs on.)
  if (from_ip && !XNetIsLocalHostAddr(from_ip) &&
      DeterministicVirtualIP(from_ip) != in_addr) {
    auto alias_update = xnet_peer_versions.OnHello(
        DeterministicVirtualIP(from_ip), label, hello, our_version,
        XNetPeerVersionTable::Clock::now(), XNetVersionMismatchPolicy());
    alias_update.log.reset();
    ReportPeerVersion(alias_update);
  }
  // A peer that does not know our version yet asks for it; a reply is never
  // answered, so two copies exchange at most one hello each way per connect.
  if ((hello.flags & kXNetHelloWantReply) &&
      !(hello.flags & kXNetHelloIsReply)) {
    SendPeerHello(peer, hello.xnkid, kXNetHelloIsReply);
  }
}

// The title started talking to a peer (its first XNetXnAddrToInAddr, its
// first secure packet, XNetConnect, or a lookup of a peer it has only received
// from). True when the peer's version is still unknown: the hello sent now
// asks for one back (resent once after XNetPeerVersionTable::kResend), and
// without one in XNetPeerVersionTable::kGrace the peer counts as version 0.
// Call without xnet_state_mutex held.
static bool NotePeerSession(uint32_t in_addr, const XNADDR& peer,
                            const std::array<uint8_t, 8>& kid) {
  if (!xnet_peer_versions.OnSession(in_addr, PeerLabel(peer),
                                    XNetPeerVersionTable::Clock::now())) {
    return false;
  }
  std::lock_guard<std::mutex> lock(xnet_state_mutex);
  xnet_pending_hellos[in_addr] = XNetPendingHello{peer, kid};
  return true;
}

static void EnsureQosResponderStarted();

void XNetNotePeerTraffic(uint32_t guest_addr) {
  if (!cvars::xnet_peer_hello || xnet_peer_versions.Tracking(guest_addr)) {
    return;
  }
  // Address the peer the way XNetInAddrToXnAddr does for a peer known only
  // from its packets: same-Mac copy N 02:(57+N):<IPv4>, another Mac 02:58.
  XNADDR peer = {};
  std::array<uint8_t, 8> kid = {};
  uint32_t peer_ip = 0;
  uint8_t mac_id = 0;
  if (const uint32_t instance = XNetLocalInstanceFromGuestAddr(guest_addr)) {
    if (instance == XNetLocalInstance()) {
      return;  // this copy itself: never asked (its own hello is ignored)
    }
    peer_ip = OwnLanIpCached();
    mac_id = uint8_t(0x57 + instance);
  }
  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    if (xnet_keys.size() == 1) {
      kid = xnet_keys.begin()->first;
    }
    if (auto it = xnet_peers.find(guest_addr); it != xnet_peers.end()) {
      peer = it->second.xnaddr;
      kid = it->second.xnkid;
      peer_ip = 0;
    } else if (!peer_ip) {
      if (auto lit = xnet_learned_hosts.find(guest_addr);
          lit != xnet_learned_hosts.end()) {
        peer_ip = lit->second;
        mac_id = 0x58;
      }
    }
  }
  if (peer_ip) {
    peer.ina.s_addr = htonl(peer_ip);
    peer.abEnet[0] = 0x02;
    peer.abEnet[1] = mac_id;
    peer.abEnet[2] = uint8_t(peer_ip >> 24);
    peer.abEnet[3] = uint8_t(peer_ip >> 16);
    peer.abEnet[4] = uint8_t(peer_ip >> 8);
    peer.abEnet[5] = uint8_t(peer_ip);
  }
  if (!peer.ina.s_addr) {
    return;
  }
  EnsureQosResponderStarted();
  if (NotePeerSession(guest_addr, peer, kid)) {
    SendPeerHello(peer, kid, kXNetHelloWantReply);
  }
}

static void ExpirePeerVersions() {
  for (const uint32_t key :
       xnet_peer_versions.DueForResend(XNetPeerVersionTable::Clock::now())) {
    XNetPendingHello pending;
    {
      std::lock_guard<std::mutex> lock(xnet_state_mutex);
      auto it = xnet_pending_hellos.find(key);
      if (it == xnet_pending_hellos.end()) {
        continue;
      }
      pending = it->second;
      xnet_pending_hellos.erase(it);
    }
    XELOGD("XNet hello: no answer from {:08X} yet, asking again", key);
    SendPeerHello(pending.xnaddr, pending.xnkid, kXNetHelloWantReply);
  }
  for (const auto& update : xnet_peer_versions.Expire(
           XNetPeerVersionTable::Clock::now(), XNetAdvertisedProtocolVersion(),
           XNetVersionMismatchPolicy())) {
    ReportPeerVersion(update);
  }
}

bool XNetFilterPeerDatagram(uint32_t guest_addr, bool outbound) {
  if (!outbound) {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    xnet_heard_peers.insert(guest_addr);
  }
  if (!cvars::xnet_peer_hello) {
    return true;  // no hello, no versions: nothing to decide on
  }
  XNetNotePeerTraffic(guest_addr);
  const auto traffic = xnet_peer_versions.OnTraffic(
      guest_addr, outbound, XNetPeerVersionTable::Clock::now(),
      XNetAdvertisedProtocolVersion(), XNetVersionMismatchPolicy());
  if (traffic.closed_window && cvars::xnet_trace_packets) {
    XELOGI("XNetTrace window {:08X}: {} sent, {} received in {} s{}",
           guest_addr, traffic.closed_window->first,
           traffic.closed_window->second,
           std::chrono::duration_cast<std::chrono::seconds>(
               XNetPeerVersionTable::kSessionWindow)
               .count(),
           xnet_peer_versions.Joined(guest_addr) ? " (session)" : "");
  }
  if (traffic.first_drop) {
    if (traffic.drop == XNetPeerVersionTable::Drop::kMismatch) {
      XELOGW("XNet: refusing game traffic with {:08X} (v{}, this copy v{}; "
             "xnet_version_mismatch = refuse)",
             guest_addr, xnet_peer_versions.Version(guest_addr).value_or(0),
             XNetAdvertisedProtocolVersion());
    } else {
      XELOGI("XNet: holding game traffic with {:08X} until its version is "
             "known (xnet_version_mismatch = refuse)",
             guest_addr);
    }
  }
  if (traffic.joined_now) {
    const auto version = xnet_peer_versions.Version(guest_addr);
    XELOGI("XNet: game session with {:08X} ({}; {})", guest_addr,
           traffic.drop != XNetPeerVersionTable::Drop::kNone
               ? "join attempt, refused"
               : traffic.one_way ? "join attempt, unanswered"
                                 : "datagrams both ways",
           version ? fmt::format("v{}", *version)
                   : std::string("version still unknown"));
  }
  if (traffic.notice) {
    ShowPeerVersionNotice(*traffic.notice);
  }
  return traffic.deliver;
}

uint32_t XNetGameTagTitle() {
  // The running title never changes within a process (a title that launches
  // another starts a new one); read once it is known.
  static std::atomic<uint32_t> cached{0};
  uint32_t title = cached.load(std::memory_order_relaxed);
  if (title) {
    return title;
  }
  KernelState* ks = kernel_state();
  title = ks ? ks->title_id() : 0;
  if (title) {
    cached.store(title, std::memory_order_relaxed);
  }
  return title;
}

uint32_t XNetGameTagSender() {
  static const uint32_t sender = []() {
    std::random_device device;
    uint32_t value = 0;
    while (!value) {
      value = device();
    }
    return value;
  }();
  return sender;
}

uint32_t XNetNextGameTagSequence() {
  static std::atomic<uint32_t> sequence{0};
  return sequence.fetch_add(1, std::memory_order_relaxed) + 1;
}


// Privileged guest ports (below 1024) are bound 10000 up (XSocket::Bind),
// plus a same-Mac copy's offset: only macXenos sends to or from these.
static bool IsMacXenosShiftedPort(uint16_t port) {
  return port > 10000 &&
         port < 10000 + 1024 + kXNetLocalInstanceMax * kXNetLocalPortStride;
}

// An older macXenos (v0/v1: untagged game datagrams) can't play with this
// copy: say so once per peer address, whatever the policy.
static void ShowOlderPeerNotice(uint32_t peer_ip, uint32_t peer_version) {
  {
    std::lock_guard<std::mutex> lock(xnet_foreign_mutex);
    if (!xnet_older_peers_shown.insert(peer_ip).second) {
      return;
    }
  }
  const std::string label = Ipv4String(peer_ip);
  const uint32_t ours = XNetAdvertisedProtocolVersion();
  XELOGW("{}", XNetOlderPeerLogLine(label, peer_version, ours));
  KernelState* ks = kernel_state();
  Emulator* emulator = ks ? ks->emulator() : nullptr;
  ui::Window* window = emulator ? emulator->display_window() : nullptr;
  ui::ImGuiDrawer* drawer = emulator ? emulator->imgui_drawer() : nullptr;
  if (!window || !drawer) {
    return;
  }
  window->app_context().CallInUIThread(
      [drawer, title = XNetOlderPeerNoticeTitle(),
       text = XNetOlderPeerNoticeText(label, peer_version, ours)]() {
        XELOGI("XNet: notice shown: {}", title);
        new xe::ui::HostNotificationWindow(drawer, title, text, 0);
      });
}

void XNetNoteGameBroadcast() {
  if (!XNetTitleIsolation() || !cvars::xnet_peer_hello ||
      XNetLocalInstance()) {
    return;
  }
  const auto now = std::chrono::steady_clock::now();
  {
    std::lock_guard<std::mutex> lock(xnet_foreign_mutex);
    if (xnet_discovery_probes >= 10 ||
        (xnet_discovery_probes &&
         now - xnet_discovery_probe_at < std::chrono::seconds(30))) {
      return;
    }
    ++xnet_discovery_probes;
    xnet_discovery_probe_at = now;
  }
  EnsureQosResponderStarted();
  sockaddr_in to = {};
#if XE_PLATFORM_MAC
  to.sin_len = sizeof(sockaddr_in);
#endif
  to.sin_family = AF_INET;
  to.sin_addr.s_addr = htonl(INADDR_BROADCAST);
  to.sin_port = htons(uint16_t(cvars::xnet_qos_port));
  SendHelloTo(BuildPeerHello({}, kXNetHelloWantReply, 0), to, true);
}

void XNetNoteOtherTitleDatagram(uint32_t src, uint32_t title_id) {
  {
    std::lock_guard<std::mutex> lock(xnet_foreign_mutex);
    if (xnet_foreign_logged.size() > 512 ||
        !xnet_foreign_logged.insert({src, title_id}).second) {
      return;
    }
  }
  XELOGI("XNet: ignoring System Link traffic from {} for another game "
         "(title {:08X}); this game is {:08X}",
         Ipv4String(src), title_id, XNetGameTagTitle());
}

void XNetNoteUntaggedDatagram(uint32_t src, uint16_t src_port,
                              uint16_t own_port) {
  {
    std::lock_guard<std::mutex> lock(xnet_foreign_mutex);
    // Title 0 never tags anything: the untagged slot of this sender.
    if (xnet_foreign_logged.size() > 512 ||
        !xnet_foreign_logged.insert({src, 0}).second) {
      return;
    }
  }
  const bool macxenos_port =
      IsMacXenosShiftedPort(own_port) || IsMacXenosShiftedPort(src_port);
  XELOGI("XNet: dropped a datagram without a game tag from {}:{} (port {}): "
         "{}",
         Ipv4String(src), src_port, own_port,
         macxenos_port ? "an older macXenos (System Link networking v1 or "
                         "earlier)"
                       : "an older macXenos, or another program");
  if (!src || (src >> 24) == 127 || XNetIsLocalHostAddr(src)) {
    return;  // another copy on this Mac: logged only
  }
  if (macxenos_port) {
    ShowOlderPeerNotice(src, 0);
  }
  if (!cvars::xnet_peer_hello) {
    return;
  }
  // Ask it for its version: an older macXenos answers a hello that wants a
  // reply (v1 does; v0 builds may not), and then it is told about too.
  XNADDR peer = {};
  peer.ina.s_addr = htonl(src);
  peer.abEnet[0] = 0x02;
  peer.abEnet[1] = 0x58;
  peer.abEnet[2] = uint8_t(src >> 24);
  peer.abEnet[3] = uint8_t(src >> 16);
  peer.abEnet[4] = uint8_t(src >> 8);
  peer.abEnet[5] = uint8_t(src);
  {
    std::lock_guard<std::mutex> lock(xnet_foreign_mutex);
    xnet_untagged_peers.insert(DeterministicVirtualIP(src));
  }
  EnsureQosResponderStarted();
  SendPeerHello(peer, {}, kXNetHelloWantReply);
}

static void EnsureQosResponderStarted() {
  std::lock_guard<std::mutex> lock(xnet_qos_responder_mutex);
  if (xnet_qos_responder_thread.joinable()) {
    return;
  }
  xnet_qos_responder_stop.store(false);
  const uint16_t qos_port =
      uint16_t(cvars::xnet_qos_port + XNetLocalPortOffset(XNetLocalInstance()));
  xnet_qos_responder_thread = std::thread([qos_port]() {
#ifdef XE_PLATFORM_WIN32
    SOCKET fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (fd == INVALID_SOCKET) return;
#else
    int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (fd < 0) return;
#endif
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&one),
               sizeof(one));
#ifdef SO_REUSEPORT
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, reinterpret_cast<const char*>(&one),
               sizeof(one));
#endif
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, reinterpret_cast<const char*>(&one),
               sizeof(one));

    sockaddr_in bind_addr = {};
#if XE_PLATFORM_MAC
    bind_addr.sin_len = sizeof(sockaddr_in);
#endif
    bind_addr.sin_family = AF_INET;
    bind_addr.sin_addr.s_addr = htonl(INADDR_ANY);
    bind_addr.sin_port = htons(qos_port);
    if (bind(fd, reinterpret_cast<sockaddr*>(&bind_addr), sizeof(bind_addr)) <
        0) {
      XELOGW("XNet QoS responder: bind UDP port {} failed", qos_port);
#ifdef XE_PLATFORM_WIN32
      closesocket(fd);
#else
      close(fd);
#endif
      return;
    }

    std::vector<uint8_t> buf(2048);
    while (!xnet_qos_responder_stop.load()) {
      ExpirePeerVersions();
#ifndef XE_PLATFORM_WIN32
      struct pollfd pfd = {};
      pfd.fd = fd;
      pfd.events = POLLIN;
      if (poll(&pfd, 1, 20) <= 0) continue;
#else
      fd_set rfds;
      FD_ZERO(&rfds);
      FD_SET(fd, &rfds);
      timeval tv = {0, 20000};
      if (select(0, &rfds, nullptr, nullptr, &tv) <= 0) continue;
#endif
      sockaddr_in from = {};
      socklen_t from_len = sizeof(from);
      auto n = recvfrom(fd, reinterpret_cast<char*>(buf.data()),
                        static_cast<int>(buf.size()), 0,
                        reinterpret_cast<sockaddr*>(&from), &from_len);
      if (n < static_cast<decltype(n)>(kQosHeaderSize)) continue;
      if (std::memcmp(buf.data(), kQosMagic, 4) != 0) continue;
      if (buf[4] == kQosVersion && buf[5] == kQosTypeHello) {
        if (cvars::xnet_peer_hello) {
          NotePeerHello(buf.data(), size_t(n), ntohl(from.sin_addr.s_addr));
        }
        continue;
      }
      if (buf[4] != kQosVersion || buf[5] != kQosTypeReq) continue;

      if (XNetTitleIsolation() &&
          n >= static_cast<decltype(n)>(kQosHeaderSize +
                                        kQosTitleExtensionSize) &&
          std::memcmp(buf.data() + kQosHeaderSize, kQosTitleMagic, 4) == 0 &&
          xe::load_and_swap<uint32_t>(buf.data() + kQosHeaderSize + 4) !=
              XNetGameTagTitle()) {
        continue;  // another game's QoS probe
      }

      std::array<uint8_t, 8> kid{};
      std::memcpy(kid.data(), buf.data() + 12, 8);
      const uint8_t* target_mac = buf.data() + 20;

      XNADDR own = {};
      FillTitleXnAddrInternal(&own);
      if (!IsZeroMac(target_mac) &&
          std::memcmp(target_mac, own.abEnet, 6) != 0) {
        continue;
      }

      std::vector<uint8_t> rsp;
      {
        std::lock_guard<std::mutex> g(xnet_state_mutex);
        auto it = xnet_qos_listeners.find(kid);
        if (it == xnet_qos_listeners.end() || !it->second.enabled) {
          continue;
        }
        auto& entry = it->second;
        entry.requests_received++;
        entry.requests_answered++;
        const uint16_t dlen =
            uint16_t(std::min<size_t>(entry.data.size(), kMaxQosDataBytes));
        entry.data_bytes_sent += dlen;

        rsp.resize(kQosHeaderSize + dlen);
        std::memcpy(rsp.data(), kQosMagic, 4);
        rsp[4] = kQosVersion;
        rsp[5] = kQosTypeRsp;
        xe::store_and_swap<uint16_t>(rsp.data() + 6, dlen);
        std::memcpy(rsp.data() + 8, buf.data() + 8, 4);  // echo seq
        std::memcpy(rsp.data() + 12, kid.data(), 8);
        std::memcpy(rsp.data() + 20, own.abEnet, 6);
        if (dlen) {
          std::memcpy(rsp.data() + kQosHeaderSize, entry.data.data(), dlen);
        }
      }
      sendto(fd, reinterpret_cast<const char*>(rsp.data()),
             static_cast<int>(rsp.size()), 0,
             reinterpret_cast<sockaddr*>(&from), from_len);
    }

#ifdef XE_PLATFORM_WIN32
    closesocket(fd);
#else
    close(fd);
#endif
  });
}

static void CancelAndJoinAllQosLookups() {
  std::map<uint32_t, std::unique_ptr<XNetQosLookupTask>> tasks;
  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    tasks.swap(xnet_qos_lookups);
  }
  for (auto& kv : tasks) {
    if (kv.second) {
      kv.second->cancel.store(true);
      if (kv.second->worker.joinable()) {
        kv.second->worker.join();
      }
    }
  }
}

struct XNetAtExitGuard {
  ~XNetAtExitGuard() {
    CancelAndJoinAllQosLookups();
    StopQosResponder();
    StopLanIdentityMonitor();
  }
};
static XNetAtExitGuard xnet_atexit_guard;

static uint32_t DeterministicVirtualIP(uint32_t host_ip_host_order) {
  // Xbox 360 secure IN_ADDRs have top octet 0x00 (0.x.y.z). Deriving
  // 0.<b2>.<b3>.<b4> from the remote LAN IPv4 address ensures inbound unicast
  // packets on a secure socket yield the exact same virtual IN_ADDR that
  // XNetXnAddrToInAddr() subsequently assigns.
  const uint32_t v = host_ip_host_order & 0x00FFFFFFu;
  return v ? v : 1u;
}

bool XNetResolveVirtualToHostIP(uint32_t guest_ip_host_order,
                                uint32_t* host_ip_host_order) {
  std::lock_guard<std::mutex> lock(xnet_state_mutex);
  auto it = xnet_peers.find(guest_ip_host_order);
  if (it != xnet_peers.end()) {
    const uint32_t peer_ip =
        xnet_moved_hosts.Resolve(ntohl(it->second.xnaddr.ina.s_addr));
    if (host_ip_host_order) {
      *host_ip_host_order = peer_ip ? peer_ip : INADDR_LOOPBACK;
    }
    return true;
  }
  auto lit = xnet_learned_hosts.find(guest_ip_host_order);
  if (lit != xnet_learned_hosts.end()) {
    if (host_ip_host_order) {
      *host_ip_host_order = lit->second;
    }
    return true;
  }
  return false;
}

bool XNetResolveHostToVirtualIP(uint32_t host_ip_host_order,
                                uint32_t* guest_ip_host_order,
                                bool allow_implicit_secure) {
  // Same-Mac copies share this address: XSocket tells them apart by port.
  if (XNetLocalInstance() && XNetIsLocalHostAddr(host_ip_host_order)) {
    return false;
  }
  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    for (const auto& kv : xnet_peers) {
      const uint32_t peer_ip =
          xnet_moved_hosts.Resolve(ntohl(kv.second.xnaddr.ina.s_addr));
      if (peer_ip != 0 && peer_ip == host_ip_host_order) {
        if (guest_ip_host_order) {
          *guest_ip_host_order = kv.first;
        }
        return true;
      }
    }
    if (!allow_implicit_secure || !HaveAnyXnetKeyLocked() ||
        host_ip_host_order == 0 || (host_ip_host_order >> 24) == 127 ||
        host_ip_host_order == 0xFFFFFFFFu) {
      return false;
    }
  }

  XNADDR own = {};
  FillTitleXnAddrInternal(&own);
  const uint32_t own_ip = ntohl(own.ina.s_addr);
  if (host_ip_host_order == own_ip) {
    return false;
  }

  std::lock_guard<std::mutex> lock(xnet_state_mutex);
  if (!HaveAnyXnetKeyLocked()) {
    return false;
  }
  const uint32_t v_ip = DeterministicVirtualIP(host_ip_host_order);
  xnet_learned_hosts[v_ip] = host_ip_host_order;
  if (guest_ip_host_order) {
    *guest_ip_host_order = v_ip;
  }
  return true;
}

static std::array<uint8_t, 8> ReadXnkid(const void* ptr) {
  std::array<uint8_t, 8> id{};
  if (ptr) {
    std::memcpy(id.data(), ptr, 8);
  }
  return id;
}

static std::string XnkidString(const std::array<uint8_t, 8>& kid) {
  return fmt::format("{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}",
                     kid[0], kid[1], kid[2], kid[3], kid[4], kid[5], kid[6],
                     kid[7]);
}

// Whether XNet holds a key for this ID. With --xnet_session_keys, a live
// XSessionCreate session's key counts too: it is lent to XNet the first time
// a lookup needs it (a title that registers its own keys never gets here).
// Caller holds xnet_state_mutex.
static bool HasXnetKeyLocked(const std::array<uint8_t, 8>& kid) {
  if (xnet_keys.contains(kid)) {
    return true;
  }
  if (!cvars::xnet_session_keys) {
    return false;
  }
  auto key = xnet_session_keys.Find(kid);
  if (!key) {
    return false;
  }
  xnet_keys[kid] = *key;
  xnet_session_keys.MarkPromoted(kid);
  XELOGI("XNet: session {} registered from XSessionCreate (the title did not "
         "call XNetRegisterKey)",
         XnkidString(kid));
  return true;
}

void XNetNoteSessionKey(const uint8_t* session_info) {
  // XSESSION_INFO: XNKID sessionID (8), XNADDR hostAddress (0x24), XNKEY
  // keyExchangeKey (0x10).
  if (!session_info) {
    return;
  }
  std::array<uint8_t, 8> kid;
  std::array<uint8_t, 16> key;
  std::memcpy(kid.data(), session_info, 8);
  std::memcpy(key.data(), session_info + 0x2C, 16);
  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    xnet_session_keys.Note(kid, key);
  }
  if (cvars::xnet_session_keys && cvars::xnet_peer_hello) {
    // As XNetRegisterKey: the session's peers say hello to the QoS port.
    EnsureQosResponderStarted();
  }
}

void XNetForgetSessionKey() {
  std::lock_guard<std::mutex> lock(xnet_state_mutex);
  if (auto kid = xnet_session_keys.Forget()) {
    xnet_keys.erase(*kid);
    xnet_qos_listeners.erase(*kid);
    XELOGI("XNet: session {} deleted, its key unregistered",
           XnkidString(*kid));
  }
}

dword_result_t NetDll_XNetCleanup_entry(dword_t caller, lpvoid_t params) {
  CancelAndJoinAllQosLookups();
  StopQosResponder();
  std::lock_guard<std::mutex> lock(xnet_state_mutex);
  xnet_keys.clear();
  xnet_session_keys.Clear();
  xnet_peers.clear();
  xnet_learned_hosts.clear();
  xnet_heard_peers.clear();
  xnet_moved_hosts.Clear();
  xnet_hello_peers.clear();
  xnet_pending_hellos.clear();
  xnet_peer_versions.Reset();
  xnet_qos_listeners.clear();
  xnet_next_virtual_ip = 1;
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetCleanup, kNetworking, kImplemented);

// Offline Xbox 360 returns 0 for XNetLogonGetTitleID (0x80151802 for NAT/state).
dword_result_t XNetLogonGetTitleID_entry(dword_t caller, lpvoid_t params) {
  return 0;
}
DECLARE_XAM_EXPORT1(XNetLogonGetTitleID, kNetworking, kImplemented);

dword_result_t XNetLogonGetNatType_entry() { return 0x80151802; }
DECLARE_XAM_EXPORT1(XNetLogonGetNatType, kNetworking, kStub);

dword_result_t XNetLogonGetState_entry() { return 0x80151802; }
DECLARE_XAM_EXPORT1(XNetLogonGetState, kNetworking, kStub);

void XNetLogonGetExtendedStatus_entry(lpdword_t status_ptr, lpdword_t hr_ptr) {
  if (status_ptr) {
    *status_ptr = 0;
  }
  if (hr_ptr) {
    *hr_ptr = 0;
  }
}
DECLARE_XAM_EXPORT1(XNetLogonGetExtendedStatus, kNetworking, kImplemented);

// Not logged on to Live: the console zeroes the ID and returns
// 0x80151802 (tools/xamgen/corpus/xnet.py).
dword_result_t XNetLogonGetMachineID_entry(lpqword_t machine_id_ptr) {
  if (machine_id_ptr) {
    *machine_id_ptr = 0;
  }
  return 0x80151802;
}
DECLARE_XAM_EXPORT1(XNetLogonGetMachineID, kNetworking, kStub);

dword_result_t NetDll_XNetGetOpt_entry(dword_t one, dword_t option_id,
                                       lpvoid_t buffer_ptr,
                                       lpdword_t buffer_size) {
  assert_true(one == 1);
  switch (option_id) {
    case 1:
      if (*buffer_size < sizeof(XNetStartupParams)) {
        *buffer_size = sizeof(XNetStartupParams);
        return uint32_t(X_WSAError::X_WSAEMSGSIZE);
      }
      std::memcpy(buffer_ptr, &xnet_startup_params, sizeof(XNetStartupParams));
      // The console writes back the size it filled.
      *buffer_size = sizeof(XNetStartupParams);
      return 0;
    default:
      XELOGE("NetDll_XNetGetOpt: option {} unimplemented",
             static_cast<uint32_t>(option_id));
      return uint32_t(X_WSAError::X_WSAEINVAL);
  }
}
DECLARE_XAM_EXPORT1(NetDll_XNetGetOpt, kNetworking, kSketchy);

dword_result_t NetDll_XNetRandom_entry(dword_t caller, lpvoid_t buffer_ptr,
                                       dword_t length) {
  uint8_t* buffer_data_ptr = buffer_ptr.as<uint8_t*>();

  if (buffer_data_ptr == nullptr || length == 0) {
    return X_ERROR_SUCCESS;
  }

  std::random_device rnd;
  std::mt19937_64 gen(rnd());
  std::uniform_int_distribution<int> dist(0,
                                          std::numeric_limits<uint8_t>::max());

  std::generate(buffer_data_ptr, buffer_data_ptr + length,
                [&]() { return static_cast<uint8_t>(dist(gen)); });

  return X_ERROR_SUCCESS;
}
DECLARE_XAM_EXPORT1(NetDll_XNetRandom, kNetworking, kImplemented);

dword_result_t NetDll_WSAStartup_entry(dword_t caller, word_t version,
                                       pointer_t<X_WSADATA> data_ptr) {
  // TODO(benvanik): abstraction layer needed.
  int ret = 0;

#ifdef XE_PLATFORM_WIN32
  WSADATA wsaData = {};

  ret = WSAStartup(version, &wsaData);
#endif

  if (data_ptr) {
    data_ptr.Zero();

#ifdef XE_PLATFORM_WIN32
    data_ptr->version = wsaData.wVersion;
    data_ptr->version_high = wsaData.wHighVersion;
#else
    data_ptr->version = version.value();
    data_ptr->version_high = 0x0202;
#endif
  }

  // DEBUG
  /*
  auto xam = kernel_state()->GetKernelModule<XamModule>("xam.xex");
  if (!xam->xnet()) {
    auto xnet = new XNet(kernel_state());
    xnet->Initialize();

    xam->set_xnet(xnet);
  }
  */

  return ret;
}
DECLARE_XAM_EXPORT1(NetDll_WSAStartup, kNetworking, kImplemented);

dword_result_t NetDll_WSAStartupEx_entry(dword_t caller, word_t version,
                                         pointer_t<X_WSADATA> data_ptr,
                                         dword_t versionReq) {
  return NetDll_WSAStartup_entry(caller, version, data_ptr);
}
DECLARE_XAM_EXPORT1(NetDll_WSAStartupEx, kNetworking, kImplemented);

dword_result_t NetDll_WSACleanup_entry(dword_t caller) {
  // This does nothing. Xenia needs WSA running.
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_WSACleanup, kNetworking, kImplemented);

// Instead of using dedicated storage for WSA error like on OS.
// Xbox shares space between normal error codes and WSA errors.
// This under the hood returns directly value received from RtlGetLastError.
dword_result_t NetDll_WSAGetLastError_entry() {
  uint32_t last_error = XThread::GetLastError();
  XELOGD("NetDll_WSAGetLastError: {}", last_error);
  return last_error;
}
DECLARE_XAM_EXPORT1(NetDll_WSAGetLastError, kNetworking, kImplemented);

dword_result_t NetDll_WSARecvFrom_entry(
    dword_t caller, dword_t socket_handle, pointer_t<XWSABUF> buffers_ptr,
    dword_t buffer_count, lpdword_t num_bytes_recv, lpdword_t flags_ptr,
    pointer_t<XSOCKADDR_IN> from_addr, lpdword_t from_len_ptr,
    pointer_t<XWSAOVERLAPPED> overlapped_ptr, lpvoid_t completion_routine_ptr) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }
  if (!buffers_ptr || buffer_count == 0) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAEINVAL));
    return -1;
  }

  const uint32_t buf0_len = buffers_ptr[0].len;
  const uint32_t buf0_addr = buffers_ptr[0].buf_ptr;
  const uint32_t flags_in = flags_ptr ? uint32_t(*flags_ptr) : 0u;

  if (overlapped_ptr) {
    const uint32_t ev_handle = overlapped_ptr->event_handle;
    X_STATUS status = socket->StartOverlappedRecvFrom(
        overlapped_ptr.guest_address(), ev_handle, buf0_addr, buf0_len,
        from_addr ? from_addr.guest_address() : 0u,
        from_len_ptr ? from_len_ptr.guest_address() : 0u);
    if (status == X_STATUS_PENDING) {
      XThread::SetLastError(uint32_t(X_WSAError::X_WSA_IO_PENDING));
      return -1;
    }
    XThread::SetLastError(socket->last_wsa_error());
    return -1;
  }

  // Synchronous UDP/VDP WSARecvFrom: Xbox 360 fills buffers[0]; if the
  // datagram exceeds buffers[0].len (even when buffer_count > 1), it copies
  // buffers[0].len bytes, sets flags |= 0x8000 (MSG_PARTIAL), populates from
  // and *num_bytes_recv, and fails with WSAEMSGSIZE (0x2738).
  std::vector<uint8_t> tmp(65536);
  N_XSOCKADDR_IN nfrom = {};
  uint32_t nfrom_len = sizeof(N_XSOCKADDR_IN);
  int ret = socket->RecvFrom(tmp.data(), uint32_t(tmp.size()), flags_in,
                             from_addr ? &nfrom : nullptr,
                             from_len_ptr ? &nfrom_len : nullptr);
  if (ret < 0) {
    XThread::SetLastError(XSocket::GetLastWSAError());
    return -1;
  }

  const uint32_t received = static_cast<uint32_t>(ret);
  const uint32_t copy_len = std::min(received, buf0_len);
  if (copy_len && buf0_addr) {
    std::memcpy(kernel_memory()->TranslateVirtual(buf0_addr), tmp.data(),
                copy_len);
  }
  if (from_addr) {
    from_addr->sin_family = nfrom.sin_family;
    from_addr->sin_port = uint16_t(nfrom.sin_port);
    from_addr->sin_addr = uint32_t(nfrom.sin_addr);
    std::memset(from_addr->x_sin_zero, 0, sizeof(from_addr->x_sin_zero));
  }
  if (from_len_ptr) {
    *from_len_ptr = sizeof(XSOCKADDR_IN);
  }
  if (num_bytes_recv) {
    *num_bytes_recv = copy_len;
  }
  if (received > buf0_len) {
    if (flags_ptr) {
      *flags_ptr = flags_in | 0x8000u;  // MSG_PARTIAL
    }
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAEMSGSIZE));
    return -1;
  }
  if (flags_ptr) {
    *flags_ptr = 0;
  }
  return 0;
}
DECLARE_XAM_EXPORT2(NetDll_WSARecvFrom, kNetworking, kImplemented,
                    kHighFrequency);

dword_result_t NetDll_WSAGetOverlappedResult_entry(
    dword_t caller, dword_t socket_handle,
    pointer_t<XWSAOVERLAPPED> overlapped_ptr, lpdword_t transfer_ptr,
    dword_t wait, lpdword_t flags_ptr) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return 0;
  }
  if (!overlapped_ptr) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAEINVAL));
    return 0;
  }
  uint32_t bytes_transferred = 0;
  uint32_t flags = 0;
  uint32_t wsa_error = 0;
  bool ok = socket->GetOverlappedResult(
      overlapped_ptr.guest_address(), &bytes_transferred, wait != 0, &flags,
      &wsa_error);
  // An OVERLAPPED the receive queue doesn't know (an overlapped WSASendTo,
  // which completes at once): its status words say how it ended.
  if (!ok && wsa_error == uint32_t(X_WSAError::X_WSAEINVAL) &&
      cvars::xnet_overlapped_status) {
    const uint32_t internal = overlapped_ptr->internal;
    if (internal == XSocket::kStatusPending) {
      wsa_error = uint32_t(X_WSAError::X_WSA_IO_INCOMPLETE);
    } else if ((internal & 0xFFFF0000u) == 0x80070000u) {
      wsa_error = internal & 0xFFFFu;
    } else if (internal == 0) {
      ok = true;
      bytes_transferred = overlapped_ptr->internal_high;
      flags = overlapped_ptr->offset.low;
    }
  }
  if (!ok) {
    XThread::SetLastError(wsa_error);
    return 0;
  }
  if (transfer_ptr) {
    *transfer_ptr = bytes_transferred;
  }
  if (flags_ptr) {
    *flags_ptr = flags;
  }
  return 1;
}
DECLARE_XAM_EXPORT1(NetDll_WSAGetOverlappedResult, kNetworking, kImplemented);

dword_result_t NetDll_WSACancelOverlappedIO_entry(dword_t caller,
                                                  dword_t socket_handle) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }
  socket->CancelOverlappedIO();
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_WSACancelOverlappedIO, kNetworking, kImplemented);

// If the socket is a VDP socket, buffer 0 is the game data length, and buffer 1
// is the unencrypted game data.
dword_result_t NetDll_WSASendTo_entry(
    dword_t caller, dword_t socket_handle, pointer_t<XWSABUF> buffers,
    dword_t num_buffers, lpdword_t num_bytes_sent, dword_t flags,
    pointer_t<XSOCKADDR_IN> to_ptr, dword_t to_len,
    pointer_t<XWSAOVERLAPPED> overlapped, lpvoid_t completion_routine) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  // Combine scatter buffers into one datagram payload.
  std::vector<uint8_t> combined_buffer_mem;
  uint32_t combined_buffer_size = 0;
  uint32_t combined_buffer_offset = 0;
  for (uint32_t i = 0; i < num_buffers; i++) {
    combined_buffer_size += buffers[i].len;
    combined_buffer_mem.resize(combined_buffer_size);
    uint8_t* combined_buffer = combined_buffer_mem.data();

    std::memcpy(combined_buffer + combined_buffer_offset,
                kernel_memory()->TranslateVirtual(buffers[i].buf_ptr),
                buffers[i].len);
    combined_buffer_offset += buffers[i].len;
  }

  N_XSOCKADDR_IN native_to(to_ptr);
  int ret = socket->SendTo(combined_buffer_mem.data(), combined_buffer_size,
                           flags, &native_to, to_len);
  if (ret < 0) {
    XThread::SetLastError(XSocket::GetLastWSAError());
    return -1;
  }
  if (num_bytes_sent) {
    *num_bytes_sent = static_cast<uint32_t>(ret);
  }
  // Sent at once: the OVERLAPPED reads complete with the byte count.
  if (overlapped) {
    XSocket::WriteOverlappedStatus(kernel_state(), overlapped.guest_address(),
                                   0, static_cast<uint32_t>(ret), 0, true);
  }
  if (overlapped && overlapped->event_handle) {
    auto ev = kernel_state()->object_table()->LookupObject<XEvent>(
        overlapped->event_handle);
    if (ev) {
      ev->Set(0, false);
    }
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_WSASendTo, kNetworking, kImplemented);

dword_result_t NetDll_WSAWaitForMultipleEvents_entry(dword_t num_events,
                                                     lpdword_t events,
                                                     dword_t wait_all,
                                                     dword_t timeout,
                                                     dword_t alertable) {
  if (num_events > 64) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSA_INVALID_PARAMETER));
    return ~0u;
  }

  uint64_t timeout_wait = (uint64_t)timeout;

  X_STATUS result = 0;
  // Events from WSAEventSelect follow their sockets while the title waits
  // (--xnet_event_select_rearm): wait in short slices and re-check them.
  std::vector<uint32_t> handles;
  if (cvars::xnet_event_select_rearm && num_events) {
    for (uint32_t i = 0; i < num_events; ++i) {
      handles.push_back(events[i]);
    }
    if (!XSocket::PollEventSelectFor(kernel_state(), handles.data(),
                                     uint32_t(handles.size()))) {
      handles.clear();
    }
  }
  if (!handles.empty()) {
    constexpr uint64_t kSliceMs = 10;
    const bool forever = timeout == uint32_t(-1);
    uint64_t left = timeout;
    for (;;) {
      uint64_t slice = forever ? kSliceMs : std::min(left, kSliceMs);
      do {
        result = xboxkrnl::xeNtWaitForMultipleObjectsEx(
            num_events, events,
            wait_all ? X_KWAIT_REASON::WaitAll : X_KWAIT_REASON::WaitAny, 1,
            alertable, &slice);
      } while (result == X_STATUS_ALERTED);
      if (result != X_STATUS_TIMEOUT) {
        break;
      }
      if (!forever) {
        left -= std::min(left, kSliceMs);
        if (!left) {
          break;
        }
      }
      XSocket::PollEventSelectFor(kernel_state(), handles.data(),
                                  uint32_t(handles.size()));
    }
  } else {
    do {
      result = xboxkrnl::xeNtWaitForMultipleObjectsEx(
          num_events, events,
          wait_all ? X_KWAIT_REASON::WaitAll : X_KWAIT_REASON::WaitAny, 1,
          alertable, timeout != -1 ? &timeout_wait : nullptr);
    } while (result == X_STATUS_ALERTED);
  }

  if (XFAILED(result)) {
    uint32_t error = xboxkrnl::xeRtlNtStatusToDosError(result);
    XThread::SetLastError(error);
    return ~0u;
  }
  // The signaled event's index, WSA_WAIT_TIMEOUT or WSA_WAIT_IO_COMPLETION.
  return result;
}
DECLARE_XAM_EXPORT2(NetDll_WSAWaitForMultipleEvents, kNetworking, kImplemented,
                    kBlocking);

dword_result_t NetDll_WSACreateEvent_entry() {
  auto ev = object_ref<XEvent>(new XEvent(kernel_state()));
  ev->Initialize(true, false);
  return ev->handle();
}
DECLARE_XAM_EXPORT1(NetDll_WSACreateEvent, kNetworking, kImplemented);

dword_result_t NetDll_WSACloseEvent_entry(dword_t event_handle) {
  X_STATUS result = kernel_state()->object_table()->ReleaseHandle(event_handle);
  if (XFAILED(result)) {
    uint32_t error = xboxkrnl::xeRtlNtStatusToDosError(result);
    XThread::SetLastError(error);
    return 0;
  }
  return 1;
}
DECLARE_XAM_EXPORT1(NetDll_WSACloseEvent, kNetworking, kImplemented);

dword_result_t NetDll_WSAResetEvent_entry(dword_t event_handle) {
  X_STATUS result = xboxkrnl::xeNtClearEvent(event_handle);
  if (XFAILED(result)) {
    uint32_t error = xboxkrnl::xeRtlNtStatusToDosError(result);
    XThread::SetLastError(error);
    return 0;
  }
  return 1;
}
DECLARE_XAM_EXPORT1(NetDll_WSAResetEvent, kNetworking, kImplemented);

dword_result_t NetDll_WSASetEvent_entry(dword_t event_handle) {
  X_STATUS result = xboxkrnl::xeNtSetEvent(event_handle, nullptr);
  if (XFAILED(result)) {
    uint32_t error = xboxkrnl::xeRtlNtStatusToDosError(result);
    XThread::SetLastError(error);
    return 0;
  }
  return 1;
}
DECLARE_XAM_EXPORT1(NetDll_WSASetEvent, kNetworking, kImplemented);

dword_result_t NetDll_WSAEventSelect_entry(dword_t caller,
                                           dword_t socket_handle,
                                           dword_t event_handle,
                                           dword_t network_events) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  if (network_events) {
    auto ev = kernel_state()->object_table()->LookupObject<XEvent>(event_handle);
    if (!ev) {
      XThread::SetLastError(uint32_t(X_WSAError::X_WSASYSCALLFAILURE));
      return -1;
    }
  }

  X_STATUS status = socket->EventSelect(event_handle, network_events);
  if (XFAILED(status)) {
    XThread::SetLastError(socket->last_wsa_error() ? socket->last_wsa_error()
                                                   : XSocket::GetLastWSAError());
    return -1;
  }
  XThread::SetLastError(0);
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_WSAEventSelect, kNetworking, kImplemented);

struct XnAddrStatus {
  // Address acquisition is not yet complete
  static constexpr uint32_t XNET_GET_XNADDR_PENDING = 0x00000000;
  // XNet is uninitialized or no debugger found
  static constexpr uint32_t XNET_GET_XNADDR_NONE = 0x00000001;
  // Host has ethernet address (no IP address)
  static constexpr uint32_t XNET_GET_XNADDR_ETHERNET = 0x00000002;
  // Host has statically assigned IP address
  static constexpr uint32_t XNET_GET_XNADDR_STATIC = 0x00000004;
  // Host has DHCP assigned IP address
  static constexpr uint32_t XNET_GET_XNADDR_DHCP = 0x00000008;
  // Host has PPPoE assigned IP address
  static constexpr uint32_t XNET_GET_XNADDR_PPPOE = 0x00000010;
  // Host has one or more gateways configured
  static constexpr uint32_t XNET_GET_XNADDR_GATEWAY = 0x00000020;
  // Host has one or more DNS servers configured
  static constexpr uint32_t XNET_GET_XNADDR_DNS = 0x00000040;
  // Host is currently connected to online service
  static constexpr uint32_t XNET_GET_XNADDR_ONLINE = 0x00000080;
  // Network configuration requires troubleshooting
  static constexpr uint32_t XNET_GET_XNADDR_TROUBLESHOOT = 0x00008000;
};

static bool ParseMacString(const std::string& str, uint8_t out[6]) {
  unsigned int b[6] = {};
  if (std::sscanf(str.c_str(), "%x:%x:%x:%x:%x:%x", &b[0], &b[1], &b[2], &b[3],
                  &b[4], &b[5]) != 6) {
    return false;
  }
  for (int i = 0; i < 6; ++i) {
    if (b[i] > 0xFF) return false;
    out[i] = uint8_t(b[i]);
  }
  return true;
}

// The address an override names (--xnet_lan_ip, or the test file), host
// order, else 0.
static uint32_t LanIpOverride() {
  in_addr parsed = {};
  if (!cvars::xnet_lan_ip.empty() &&
      inet_pton(AF_INET, cvars::xnet_lan_ip.c_str(), &parsed) == 1) {
    return ntohl(parsed.s_addr);
  }
  if (!cvars::xnet_lan_ip_test_file.empty()) {
    if (FILE* file = std::fopen(cvars::xnet_lan_ip_test_file.c_str(), "r")) {
      char text[64] = {};
      const size_t n = std::fread(text, 1, sizeof(text) - 1, file);
      std::fclose(file);
      text[n] = 0;
      for (char& c : text) {
        if (c == '\n' || c == '\r' || c == ' ' || c == '\t') {
          c = 0;
        }
      }
      if (inet_pton(AF_INET, text, &parsed) == 1) {
        return ntohl(parsed.s_addr);
      }
    }
  }
  return 0;
}

static XNetLanIdentity DetectLanIdentityNow() {
  uint32_t ip_net = htonl(INADDR_LOOPBACK);
  uint8_t mac[6] = {0x00, 0x50, 0xF2, 0xCC, 0xCC, 0xCC};
  std::string chosen_if;
  const uint32_t override_ip = LanIpOverride();

#ifndef XE_PLATFORM_WIN32
  // Prefer the kernel's actual default-route outbound IPv4 address so our
  // advertised XNADDR.ina matches the source IP stamped on outbound LAN
  // broadcasts and unicast packets on multi-homed hosts.
  uint32_t route_ip_net = 0;
  {
    int probe = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (probe >= 0) {
      sockaddr_in dst = {};
#if XE_PLATFORM_MAC
      dst.sin_len = sizeof(sockaddr_in);
#endif
      dst.sin_family = AF_INET;
      dst.sin_port = htons(53);
      dst.sin_addr.s_addr = htonl(0x08080808u);  // 8.8.8.8 (no packets sent)
      if (connect(probe, reinterpret_cast<sockaddr*>(&dst), sizeof(dst)) == 0) {
        sockaddr_in local = {};
        socklen_t local_len = sizeof(local);
        if (getsockname(probe, reinterpret_cast<sockaddr*>(&local),
                        &local_len) == 0 &&
            local.sin_addr.s_addr != 0 &&
            ntohl(local.sin_addr.s_addr) != INADDR_LOOPBACK) {
          route_ip_net = local.sin_addr.s_addr;
        }
      }
      close(probe);
    }
  }

  struct ifaddrs* ifaddr = nullptr;
  if (getifaddrs(&ifaddr) == 0 && ifaddr) {
    int best_score = -1;
    for (auto* ifa = ifaddr; ifa != nullptr; ifa = ifa->ifa_next) {
      if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
      if (!(ifa->ifa_flags & IFF_UP) || !(ifa->ifa_flags & IFF_RUNNING)) {
        continue;
      }
      if (ifa->ifa_flags & IFF_LOOPBACK) continue;
      auto* sin = reinterpret_cast<sockaddr_in*>(ifa->ifa_addr);
      const uint32_t host_ip = ntohl(sin->sin_addr.s_addr);
      if ((host_ip >> 16) == 0xA9FEu) continue;  // skip 169.254.x.x link-local
      std::string name = ifa->ifa_name ? ifa->ifa_name : "";
      int score = 1;
      if (override_ip) {
        // An override names the address; its interface supplies the MAC.
        score = host_ip == override_ip ? 1000 : -1;
      } else if (route_ip_net && sin->sin_addr.s_addr == route_ip_net) {
        score = 100;
      } else if (name == "en0") {
        score = 10;
      } else if (name.rfind("en", 0) == 0 || name.rfind("eth", 0) == 0) {
        score = 8;
      } else if (name.rfind("utun", 0) == 0 || name.rfind("awdl", 0) == 0 ||
                 name.rfind("llw", 0) == 0) {
        score = 0;
      }
      if (score > best_score) {
        best_score = score;
        ip_net = sin->sin_addr.s_addr;
        chosen_if = name;
      }
    }
#if defined(__APPLE__) || defined(__FreeBSD__)
    if (!chosen_if.empty()) {
      for (auto* ifa = ifaddr; ifa != nullptr; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_LINK) continue;
        if (!ifa->ifa_name || chosen_if != ifa->ifa_name) continue;
        auto* sdl = reinterpret_cast<sockaddr_dl*>(ifa->ifa_addr);
        if (sdl->sdl_alen == 6) {
          const uint8_t* raw_mac = reinterpret_cast<const uint8_t*>(LLADDR(sdl));
          // Modern macOS redacts unentitled AF_LINK MACs to 02:00:00:00:00:00.
          // Ignore all-zero or redacted placeholder MACs so every Mac on a LAN
          // gets a unique abEnet instead of colliding with peers.
          const bool redacted_or_zero =
              (raw_mac[1] | raw_mac[2] | raw_mac[3] | raw_mac[4] |
               raw_mac[5]) == 0;
          if (!redacted_or_zero) {
            std::memcpy(mac, raw_mac, 6);
          }
          break;
        }
      }
    }
#endif
    freeifaddrs(ifaddr);
  }
#endif

  // An override wins even when no interface has that address (the address
  // is applied before the MAC is derived from it, so the two agree).
  if (override_ip) {
    ip_net = htonl(override_ip);
    if (chosen_if.empty()) {
      chosen_if = "override";
    }
  }

  // If no real hardware MAC was available (or macOS redacted it), derive a
  // deterministic, unique locally-administered unicast MAC from the LAN IPv4
  // address (02:58:AA:BB:CC:DD) so distinct Macs never collide in XNADDR.abEnet.
  if (mac[0] == 0x00 && mac[1] == 0x50 && mac[2] == 0xF2 && mac[3] == 0xCC &&
      mac[4] == 0xCC && mac[5] == 0xCC) {
    const uint32_t h = ntohl(ip_net);
    mac[0] = 0x02;
    mac[1] = 0x58;  // 'X'
    mac[2] = uint8_t((h >> 24) & 0xFF);
    mac[3] = uint8_t((h >> 16) & 0xFF);
    mac[4] = uint8_t((h >> 8) & 0xFF);
    mac[5] = uint8_t(h & 0xFF);
  }

  if (const uint32_t instance = XNetLocalInstance()) {
    // Same-Mac copies: 02:(57+N):<IPv4>, so a peer reading this XNADDR knows
    // which copy (and so which ports) it names. Copy 1 is the usual address.
    const uint32_t h = ntohl(ip_net);
    mac[0] = 0x02;
    mac[1] = uint8_t(0x57 + instance);
    mac[2] = uint8_t((h >> 24) & 0xFF);
    mac[3] = uint8_t((h >> 16) & 0xFF);
    mac[4] = uint8_t((h >> 8) & 0xFF);
    mac[5] = uint8_t(h & 0xFF);
  }
  if (!cvars::xnet_mac_address.empty()) {
    uint8_t parsed_mac[6] = {};
    if (ParseMacString(cvars::xnet_mac_address, parsed_mac)) {
      std::memcpy(mac, parsed_mac, 6);
    }
  }

  XNetLanIdentity identity;
  identity.ip = ntohl(ip_net);
  std::memcpy(identity.mac.data(), mac, 6);
  identity.interface_name = chosen_if.empty() ? "none" : chosen_if;
  return identity;
}

static void FillTitleXnAddrInternal(XNADDR* addr_ptr) {
  const XNetLanIdentity identity = CurrentLanIdentity();
  const uint32_t ip_net = htonl(identity.ip);
  const uint8_t* mac = identity.mac.data();

  static std::atomic<bool> logged_once{false};
  if (!logged_once.exchange(true)) {
    const uint32_t h = identity.ip;
    XELOGI("XNet identity: IP={}.{}.{}.{} MAC={:02X}:{:02X}:{:02X}:{:02X}:{:02X}:{:02X} ({})",
           (h >> 24) & 0xFF, (h >> 16) & 0xFF, (h >> 8) & 0xFF, h & 0xFF,
           mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
           identity.interface_name);
    if (const uint32_t instance = XNetLocalInstance()) {
      XELOGI("XNet same-Mac copy {}: ports +{}", instance,
             XNetLocalPortOffset(instance));
    }
  }

  addr_ptr->ina.s_addr = ip_net;
  addr_ptr->inaOnline.s_addr = 0;
  addr_ptr->wPortOnline = 0;
  std::memcpy(addr_ptr->abEnet, mac, 6);

  std::memset(addr_ptr->abOnline, 0, 20);
  if (cvars::xnet_console_link) {
    // The console's abOnline while not signed in to Live: zero but byte 16.
    addr_ptr->abOnline[16] = 1;
  }
}

void FillTitleXnAddr(void* xnaddr) {
  FillTitleXnAddrInternal(reinterpret_cast<XNADDR*>(xnaddr));
}

dword_result_t NetDll_XNetGetTitleXnAddr_entry(dword_t caller,
                                               pointer_t<XNADDR> addr_ptr) {
  FillTitleXnAddrInternal(addr_ptr);
  // The console reports 0x68 at once, before XNetStartup and after
  // XNetCleanup too, on a wired console that has been on.
  if (cvars::xnet_console_link) {
    return XnAddrStatus::XNET_GET_XNADDR_DHCP |
           XnAddrStatus::XNET_GET_XNADDR_GATEWAY |
           XnAddrStatus::XNET_GET_XNADDR_DNS;
  }
  return XnAddrStatus::XNET_GET_XNADDR_STATIC;
}
DECLARE_XAM_EXPORT1(NetDll_XNetGetTitleXnAddr, kNetworking, kStub);

dword_result_t NetDll_XNetGetDebugXnAddr_entry(dword_t caller,
                                               pointer_t<XNADDR> addr_ptr) {
  // A retail console has no debugger address: NONE, the buffer untouched.
  // XNET_GET_XNADDR_NONE causes caller to gracefully return.
  return XnAddrStatus::XNET_GET_XNADDR_NONE;
}
DECLARE_XAM_EXPORT1(NetDll_XNetGetDebugXnAddr, kNetworking, kStub);

dword_result_t NetDll_XNetXnAddrToMachineId_entry(dword_t caller,
                                                  pointer_t<XNADDR> addr_ptr,
                                                  lpdword_t id_ptr) {
  return uint32_t(X_WSAError::X_WSAEINVAL);
}
DECLARE_XAM_EXPORT1(NetDll_XNetXnAddrToMachineId, kNetworking, kStub);

dword_result_t NetDll_XNetGetXnAddrPlatform_entry(dword_t caller,
                                                  pointer_t<XNADDR> addr_ptr,
                                                  lpdword_t platform_ptr) {
  if (!addr_ptr || !platform_ptr) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  // Xbox 360 sets abOnline[16] = 1 (platform 1 = XBOX360, else 0 = XBOX1).
  *platform_ptr = (addr_ptr->abOnline[16] == 1) ? 1u : 0u;
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetGetXnAddrPlatform, kNetworking, kImplemented);

dword_result_t NetDll_XNetInAddrToString_entry(dword_t caller, dword_t in_addr,
                                               lpstring_t string_out,
                                               dword_t string_size) {
  const std::string text =
      fmt::format("{}.{}.{}.{}", in_addr >> 24, (in_addr >> 16) & 0xFF,
                  (in_addr >> 8) & 0xFF, in_addr & 0xFF);
  if (string_out && string_size) {
    const size_t count = std::min<size_t>(text.size(), string_size - 1);
    std::memcpy(string_out, text.data(), count);
    string_out[count] = '\0';
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetInAddrToString, kNetworking, kImplemented);

// Converts an XNADDR to an IN_ADDR for subsequent socket calls.
dword_result_t NetDll_XNetXnAddrToInAddr_entry(dword_t caller,
                                               pointer_t<XNADDR> xn_addr,
                                               lpvoid_t xid, lpvoid_t in_addr) {
  if (!xn_addr || !xid || !in_addr) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  XNADDR own = {};
  FillTitleXnAddrInternal(&own);
  const uint32_t req_ip = ntohl(xn_addr->ina.s_addr);
  const uint32_t own_ip = ntohl(own.ina.s_addr);
  if (cvars::xnet_resolve_own_address &&
      ((!std::memcmp(xn_addr->abEnet, own.abEnet, sizeof(own.abEnet)) &&
        (req_ip == own_ip || req_ip == INADDR_LOOPBACK || req_ip == 0)) ||
       (cvars::xnet_follow_address_changes && WasOwnIdentity(*xn_addr)))) {
    // Retail Xbox 360 maps its own XNADDR to 127.0.0.1 regardless of its LAN IP.
    xe::store_and_swap<uint32_t>(in_addr, INADDR_LOOPBACK);
    XELOGD("XNetXnAddrToInAddr: own ({}.{}.{}.{}) -> 127.0.0.1",
           (req_ip >> 24) & 0xFF, (req_ip >> 16) & 0xFF, (req_ip >> 8) & 0xFF,
           req_ip & 0xFF);
    return 0;
  }

  std::unique_lock<std::mutex> lock(xnet_state_mutex);
  auto kid = ReadXnkid(xid);
  if (!HasXnetKeyLocked(kid)) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  // Reuse existing mapping if same MAC + XNKID already mapped. With
  // --xnet_one_inaddr_per_peer, the same console mapped with another key
  // keeps its address too: macXenos tells peers apart by their LAN address
  // only, so a second address for one peer would never receive anything.
  // Halo Wars maps the host with the party key, then again with a new key
  // for the game, and dropped the party ("no longer connected") when the
  // host's packets kept arriving from the first address.
  for (auto& kv : xnet_peers) {
    if (std::memcmp(kv.second.xnaddr.abEnet, xn_addr->abEnet, 6) != 0) {
      continue;
    }
    if (kv.second.xnkid == kid) {
      xe::store_and_swap<uint32_t>(in_addr, kv.first);
      return 0;
    }
    if (cvars::xnet_one_inaddr_per_peer &&
        kv.second.xnaddr.ina.s_addr == xn_addr->ina.s_addr) {
      XELOGI("XNet: {:08X} mapped again with session {}: same address",
             kv.first, XnkidString(kid));
      kv.second.xnkid = kid;
      xe::store_and_swap<uint32_t>(in_addr, kv.first);
      return 0;
    }
  }
  // Assign a deterministic 0.x.y.z virtual IN_ADDR for remote LAN peers so it
  // matches inbound secure unicast packets mapped before XNetXnAddrToInAddr
  // runs (and stays in Xbox 360's 0.0.0.0/8 secure IN_ADDR space). Fall back
  // to sequential 0.0.0.x for same-host multi-instance peers or collisions.
  uint32_t mapped_ip = 0;
  if (const uint32_t peer_instance = LocalInstanceFromXnAddr(*xn_addr)) {
    // Another copy on this Mac: an address that names it, so XSocket can
    // send to its ports (kXNetLocalSecureBase).
    mapped_ip = kXNetLocalSecureBase | peer_instance;
  } else if (req_ip != 0 && req_ip != INADDR_LOOPBACK && req_ip != own_ip) {
    const uint32_t candidate = DeterministicVirtualIP(req_ip);
    if (!xnet_peers.contains(candidate)) {
      mapped_ip = candidate;
    }
  }
  if (mapped_ip == 0) {
    while (xnet_peers.contains(xnet_next_virtual_ip)) {
      ++xnet_next_virtual_ip;
    }
    mapped_ip = xnet_next_virtual_ip++;
  }
  XNetPeerEntry entry;
  entry.xnaddr = *xn_addr;
  entry.xnkid = kid;
  entry.connect_status = 0;  // XNET_CONNECT_STATUS_IDLE
  xnet_peers[mapped_ip] = entry;
  xe::store_and_swap<uint32_t>(in_addr, mapped_ip);
  XELOGD("XNetXnAddrToInAddr: peer {}.{}.{}.{} MAC={:02X}:{:02X}:{:02X}:{:02X}:{:02X}:{:02X} -> in_addr {:08X}",
         (req_ip >> 24) & 0xFF, (req_ip >> 16) & 0xFF, (req_ip >> 8) & 0xFF,
         req_ip & 0xFF, xn_addr->abEnet[0], xn_addr->abEnet[1],
         xn_addr->abEnet[2], xn_addr->abEnet[3], xn_addr->abEnet[4],
         xn_addr->abEnet[5], mapped_ip);
  lock.unlock();
  // The title is about to talk to this peer (QoS probe or connect; some
  // titles, Gears of War, never call XNetConnect): ask it for its networking
  // version once.
  if (cvars::xnet_peer_hello) {
    EnsureQosResponderStarted();
    if (NotePeerSession(mapped_ip, entry.xnaddr, kid)) {
      SendPeerHello(entry.xnaddr, kid, kXNetHelloWantReply);
    }
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetXnAddrToInAddr, kNetworking, kImplemented);

// Reverse mapping: in_addr is passed BY VALUE in r4 (confirmed on Xbox 360).
dword_result_t NetDll_XNetInAddrToXnAddr_entry(dword_t caller, dword_t in_addr,
                                               pointer_t<XNADDR> xn_addr,
                                               lpvoid_t xid) {
  XNADDR own = {};
  FillTitleXnAddrInternal(&own);
  const uint32_t own_ip_be = ntohl(own.ina.s_addr);
  if (uint32_t(in_addr) == INADDR_LOOPBACK || uint32_t(in_addr) == own_ip_be) {
    if (xn_addr) {
      *xn_addr = own;
    }
    return 0;
  }
  // Same-Mac copies are told apart by the address alone; read the LAN
  // address before taking the state lock (detection has its own lock).
  const uint32_t local_peer = XNetLocalInstanceFromGuestAddr(uint32_t(in_addr));
  const uint32_t own_lan_ip = local_peer ? OwnLanIpCached() : 0;
  std::unique_lock<std::mutex> lock(xnet_state_mutex);
  auto it = xnet_peers.find(uint32_t(in_addr));
  if (it == xnet_peers.end() && cvars::xnet_peer_hello &&
      (local_peer || xnet_learned_hosts.contains(uint32_t(in_addr)))) {
    // The peer's hello left before its first packet but takes another
    // socket; give it a moment to land.
    for (int i = 0; i < 25 && !xnet_hello_peers.contains(uint32_t(in_addr));
         ++i) {
      lock.unlock();
      std::this_thread::sleep_for(std::chrono::milliseconds(2));
      lock.lock();
    }
    if (auto hit = xnet_hello_peers.find(uint32_t(in_addr));
        hit != xnet_hello_peers.end()) {
      if (xn_addr) {
        *xn_addr = hit->second.xnaddr;
      }
      if (xid) {
        std::memcpy(xid, hit->second.xnkid.data(), 8);
      }
      XELOGD("XNetInAddrToXnAddr: {:08X} not looked up yet, from its hello",
             uint32_t(in_addr));
      return 0;
    }
  }
  if (it == xnet_peers.end()) {
    // A peer that has only sent to us (a System Link join request arrives
    // before this side has looked the joiner up): a console already knows its
    // XNADDR from the key exchange. Answer with the XNADDR that peer reports
    // (see DetectLanIdentity): same-Mac copy N is 02:(57+N):<IPv4>, another
    // Mac without a readable hardware MAC 02:58:<IPv4>. Not recorded as a
    // peer, so the title's own XNetXnAddrToInAddr still maps it as usual.
    uint32_t peer_ip = 0;
    uint8_t mac_id = 0;
    if (cvars::xnet_synthesize_peer_xnaddr) {
      if (local_peer) {
        peer_ip = own_lan_ip;
        mac_id = uint8_t(0x57 + local_peer);
      } else if (auto lit = xnet_learned_hosts.find(uint32_t(in_addr));
                 lit != xnet_learned_hosts.end()) {
        peer_ip = lit->second;
        mac_id = 0x58;
      }
    }
    if (!peer_ip) {
      if (xn_addr) {
        std::memset(xn_addr, 0, sizeof(XNADDR));
      }
      return uint32_t(X_WSAError::X_WSAEINVAL);
    }
    XNADDR peer = {};
    peer.ina.s_addr = htonl(peer_ip);
    peer.abEnet[0] = 0x02;
    peer.abEnet[1] = mac_id;
    peer.abEnet[2] = uint8_t(peer_ip >> 24);
    peer.abEnet[3] = uint8_t(peer_ip >> 16);
    peer.abEnet[4] = uint8_t(peer_ip >> 8);
    peer.abEnet[5] = uint8_t(peer_ip);
    if (cvars::xnet_console_link) {
      peer.abOnline[16] = 1;
    }
    if (xn_addr) {
      *xn_addr = peer;
    }
    // The session key, when there is just one (a System Link session).
    std::array<uint8_t, 8> kid = {};
    if (xnet_keys.size() == 1) {
      kid = xnet_keys.begin()->first;
    }
    if (xid) {
      std::memcpy(xid, kid.data(), 8);
    }
    lock.unlock();
    XELOGD("XNetInAddrToXnAddr: {:08X} not looked up yet -> {}.{}.{}.{} "
           "MAC={:02X}:{:02X}:{:02X}:{:02X}:{:02X}:{:02X}",
           uint32_t(in_addr), peer_ip >> 24, (peer_ip >> 16) & 0xFF,
           (peer_ip >> 8) & 0xFF, peer_ip & 0xFF, peer.abEnet[0],
           peer.abEnet[1], peer.abEnet[2], peer.abEnet[3], peer.abEnet[4],
           peer.abEnet[5]);
    // Heard only through guest traffic, no hello: ask it for its version (a
    // peer from before networking versions never answers and counts as v0).
    if (cvars::xnet_peer_hello) {
      EnsureQosResponderStarted();
      if (NotePeerSession(uint32_t(in_addr), peer, kid)) {
        SendPeerHello(peer, kid, kXNetHelloWantReply);
      }
    }
    return 0;
  }
  if (xn_addr) {
    *xn_addr = it->second.xnaddr;
  }
  if (xid) {
    std::memcpy(xid, it->second.xnkid.data(), 8);
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetInAddrToXnAddr, kNetworking, kImplemented);

dword_result_t NetDll_XNetUnregisterInAddr_entry(dword_t caller,
                                                 dword_t in_addr) {
  std::lock_guard<std::mutex> lock(xnet_state_mutex);
  auto it = xnet_peers.find(uint32_t(in_addr));
  if (it == xnet_peers.end()) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  xnet_peers.erase(it);
  xnet_heard_peers.erase(uint32_t(in_addr));
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetUnregisterInAddr, kNetworking, kImplemented);

dword_result_t NetDll_XNetGetSystemLinkPort_entry(dword_t caller,
                                                  lpword_t port_ptr) {
  // Xbox 360 returns WSAEACCES (0x271D) for XNCALLER_TITLE (1).
  if (caller == 1) {
    return uint32_t(X_WSAError::X_WSAEACCES);
  }
  if (port_ptr) {
    *port_ptr = 3074;
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetGetSystemLinkPort, kNetworking, kStub);

// Reserves a port for use by system link
dword_result_t NetDll_XNetSetSystemLinkPort_entry(dword_t caller,
                                                  dword_t port) {
  if (caller == 1) {
    return uint32_t(X_WSAError::X_WSAEACCES);
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetSetSystemLinkPort, kNetworking, kStub);

dword_result_t NetDll_XNetGetBroadcastVersionStatus_entry(dword_t caller,
                                                          dword_t reset) {
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetGetBroadcastVersionStatus, kNetworking,
                    kImplemented);

// https://github.com/ILOVEPIE/Cxbx-Reloaded/blob/master/src/CxbxKrnl/EmuXOnline.h#L39
struct XEthernetStatus {
  static constexpr uint32_t XNET_ETHERNET_LINK_ACTIVE = 0x01;
  static constexpr uint32_t XNET_ETHERNET_LINK_100MBPS = 0x02;
  static constexpr uint32_t XNET_ETHERNET_LINK_10MBPS = 0x04;
  static constexpr uint32_t XNET_ETHERNET_LINK_FULL_DUPLEX = 0x08;
  static constexpr uint32_t XNET_ETHERNET_LINK_HALF_DUPLEX = 0x10;
};

dword_result_t NetDll_XNetGetEthernetLinkStatus_entry(dword_t caller) {
  if (cvars::xnet_console_link) {
    return XEthernetStatus::XNET_ETHERNET_LINK_ACTIVE |
           XEthernetStatus::XNET_ETHERNET_LINK_100MBPS |
           XEthernetStatus::XNET_ETHERNET_LINK_FULL_DUPLEX;
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetGetEthernetLinkStatus, kNetworking, kStub);

// Mapped peers report IDLE (0) until XNetConnect transitions them to
// CONNECTED (2); own or unknown addresses report LOST (3).
dword_result_t NetDll_XNetConnect_entry(dword_t caller, dword_t in_addr) {
  if (uint32_t(in_addr) == INADDR_LOOPBACK) {
    return 0;
  }
  XNADDR hello_to = {};
  std::array<uint8_t, 8> hello_kid = {};
  bool hello = false;
  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    auto it = xnet_peers.find(uint32_t(in_addr));
    if (it == xnet_peers.end()) {
      return uint32_t(X_WSAError::X_WSAEINVAL);
    }
    hello = cvars::xnet_peer_hello && it->second.connect_status != 2;
    it->second.connect_status = 2;  // XNET_CONNECT_STATUS_CONNECTED
    hello_to = it->second.xnaddr;
    hello_kid = it->second.xnkid;
    XELOGD("XNetConnect: peer {:08X} -> CONNECTED", uint32_t(in_addr));
  }
  if (hello) {
    // The reply to our hello also carries the peer's networking version.
    EnsureQosResponderStarted();
    const bool ask = NotePeerSession(uint32_t(in_addr), hello_to, hello_kid);
    SendPeerHello(hello_to, hello_kid, ask ? kXNetHelloWantReply : 0);
  }
  if (cvars::xnet_peer_hello) {
    // A join (Halo 3, ODST and Halo: Reach connect exactly then, both
    // sides): a version difference is shown now, or as soon as it is known.
    const auto join = xnet_peer_versions.OnConnect(
        uint32_t(in_addr), XNetPeerVersionTable::Clock::now(),
        XNetAdvertisedProtocolVersion(), XNetVersionMismatchPolicy());
    if (join.joined_now) {
      const auto version = xnet_peer_versions.Version(uint32_t(in_addr));
      XELOGI("XNet: game session with {:08X} (XNetConnect; {})",
             uint32_t(in_addr),
             version ? fmt::format("v{}", *version)
                     : std::string("version still unknown"));
    }
    if (join.notice) {
      ShowPeerVersionNotice(*join.notice);
    }
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetConnect, kNetworking, kImplemented);

dword_result_t NetDll_XNetServerToInAddr_entry(dword_t caller, dword_t ina,
                                               dword_t service_id,
                                               lpvoid_t pina) {
  return uint32_t(X_WSAError::X_WSAEINVAL);
}
DECLARE_XAM_EXPORT1(NetDll_XNetServerToInAddr, kNetworking, kStub);

dword_result_t NetDll_XNetGetConnectStatus_entry(dword_t caller,
                                                 dword_t in_addr) {
  std::lock_guard<std::mutex> lock(xnet_state_mutex);
  auto it = xnet_peers.find(uint32_t(in_addr));
  const bool looked_up = it != xnet_peers.end();
  return XNetConnectStatusFor(
      looked_up, looked_up ? it->second.connect_status : 0,
      xnet_heard_peers.contains(uint32_t(in_addr)),
      cvars::xnet_connect_status_from_traffic);
}
DECLARE_XAM_EXPORT1(NetDll_XNetGetConnectStatus, kNetworking, kImplemented);

dword_result_t NetDll_XNetDnsLookup_entry(dword_t caller, lpstring_t host,
                                          dword_t event_handle,
                                          lpdword_t pdns) {
  // TODO(gibbed): actually implement this
  if (pdns) {
    auto dns_guest = kernel_memory()->SystemHeapAlloc(sizeof(XNDNS));
    auto dns = kernel_memory()->TranslateVirtual<XNDNS*>(dns_guest);
    dns->status = 1;  // non-zero = error
    *pdns = dns_guest;
  }
  if (event_handle) {
    auto ev =
        kernel_state()->object_table()->LookupObject<XEvent>(event_handle);
    assert_not_null(ev);
    ev->Set(0, false);
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetDnsLookup, kNetworking, kStub);

dword_result_t NetDll_XNetDnsRelease_entry(dword_t caller,
                                           pointer_t<XNDNS> dns) {
  if (!dns) {
    return X_STATUS_INVALID_PARAMETER;
  }
  kernel_memory()->SystemHeapFree(dns.guest_address());
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetDnsRelease, kNetworking, kStub);

constexpr uint8_t kXNetXnQosInfoComplete = 0x01;
constexpr uint8_t kXNetXnQosInfoTargetContacted = 0x02;
constexpr uint8_t kXNetXnQosInfoTargetDisabled = 0x04;
constexpr uint8_t kXNetXnQosInfoDataReceived = 0x08;

dword_result_t NetDll_XNetQosLookup_entry(
    dword_t caller, dword_t cxna, lpdword_t apxna, lpdword_t apxnkid,
    lpdword_t apxnkey, dword_t cina, lpdword_t aina, lpdword_t adw_service_id,
    dword_t num_probes, dword_t bits_per_sec, dword_t flags,
    dword_t event_handle, lpdword_t pqos) {
  if (!pqos || (cxna == 0 && cina == 0)) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  if (cxna > 0 && (!apxna || !apxnkid)) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }

  const uint32_t total = uint32_t(cxna) + uint32_t(cina);
  XELOGD("XNetQosLookup: cxna={} cina={} probes={} flags={:08X} event={:08X}",
         uint32_t(cxna), uint32_t(cina), uint32_t(num_probes), uint32_t(flags),
         uint32_t(event_handle));
  if (total > 64) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }

  struct PeerTarget {
    XNADDR xnaddr = {};
    std::array<uint8_t, 8> xnkid = {};
    bool valid = false;
  };
  std::vector<PeerTarget> targets(total);
  for (uint32_t i = 0; i < cxna; ++i) {
    const uint32_t xna_guest = uint32_t(apxna[i]);
    const uint32_t kid_guest = uint32_t(apxnkid[i]);
    if (!xna_guest || !kid_guest) continue;
    std::memcpy(&targets[i].xnaddr, kernel_memory()->TranslateVirtual(xna_guest),
                sizeof(XNADDR));
    targets[i].xnkid = ReadXnkid(kernel_memory()->TranslateVirtual(kid_guest));
    targets[i].valid = true;
  }

  // Allocate a single guest block holding XNQOS + XNQOSINFO[total] + per-peer
  // QoS data buffers so XNetQosRelease frees everything cleanly.
  const uint32_t header_size =
      uint32_t(offsetof(XNQOS, info) + total * sizeof(XNQOSINFO));
  const uint32_t alloc_size = header_size + total * kMaxQosDataBytes;
  const uint32_t qos_guest = kernel_memory()->SystemHeapAlloc(alloc_size);
  if (!qos_guest) {
    return uint32_t(X_WSAError::X_WSASYSCALLFAILURE);
  }
  uint8_t* qos_host = kernel_memory()->TranslateVirtual(qos_guest);
  std::memset(qos_host, 0, alloc_size);
  auto* qos = reinterpret_cast<XNQOS*>(qos_host);
  qos->count = total;
  qos->count_pending = total;
  *pqos = qos_guest;

  auto task = std::make_unique<XNetQosLookupTask>();
  auto* task_ptr = task.get();
  KernelState* ks = kernel_state();
  const uint32_t probes_to_send =
      std::clamp<uint32_t>(num_probes ? uint32_t(num_probes) : 1u, 1u, 8u);
  const uint16_t qos_port = uint16_t(cvars::xnet_qos_port);

  task->worker = std::thread([task_ptr, ks, qos_guest, header_size, targets,
                              total, probes_to_send, qos_port, event_handle]() {
    XNADDR own = {};
    FillTitleXnAddrInternal(&own);
    const uint32_t own_ip_host = ntohl(own.ina.s_addr);

    auto* qos_mem =
        reinterpret_cast<XNQOS*>(ks->memory()->TranslateVirtual(qos_guest));

#ifdef XE_PLATFORM_WIN32
    SOCKET fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
#else
    int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
#endif
    if (fd >= 0) {
      int one = 1;
      setsockopt(fd, SOL_SOCKET, SO_BROADCAST,
                 reinterpret_cast<const char*>(&one), sizeof(one));
    }

    uint32_t seq_counter = 1;
    std::vector<uint8_t> rx_buf(2048);

    for (uint32_t i = 0; i < total; ++i) {
      if (task_ptr->cancel.load()) break;
      auto& info = qos_mem->info[i];
      if (!targets[i].valid) {
        info.flags = kXNetXnQosInfoComplete;
        uint32_t pend = uint32_t(qos_mem->count_pending);
        if (pend > 0) qos_mem->count_pending = pend - 1;
        continue;
      }

      const auto& peer = targets[i];
      uint32_t peer_ip_host = ntohl(peer.xnaddr.ina.s_addr);
      {
        std::lock_guard<std::mutex> g(xnet_state_mutex);
        peer_ip_host = xnet_moved_hosts.Resolve(peer_ip_host);
      }
      const uint32_t data_guest = qos_guest + header_size + i * kMaxQosDataBytes;
      uint8_t* data_host = ks->memory()->TranslateVirtual(data_guest);

      // Fast path: probing our own instance's registered QoS listener.
      if (std::memcmp(peer.xnaddr.abEnet, own.abEnet, 6) == 0) {
        std::lock_guard<std::mutex> g(xnet_state_mutex);
        auto it = xnet_qos_listeners.find(peer.xnkid);
        if (it != xnet_qos_listeners.end() && it->second.enabled) {
          info.probes_xmit = uint16_t(probes_to_send);
          info.probes_recv = uint16_t(probes_to_send);
          info.rtt_min_in_msecs = 1;
          info.rtt_med_in_msecs = 1;
          info.up_bits_per_sec = 65536;
          info.down_bits_per_sec = 65536;
          uint8_t f = kXNetXnQosInfoComplete | kXNetXnQosInfoTargetContacted;
          if (!it->second.data.empty()) {
            const uint16_t dlen = uint16_t(
                std::min<size_t>(it->second.data.size(), kMaxQosDataBytes));
            std::memcpy(data_host, it->second.data.data(), dlen);
            info.data_len = dlen;
            info.data_ptr = data_guest;
            f |= kXNetXnQosInfoDataReceived;
          }
          info.flags = f;
        } else {
          info.flags = kXNetXnQosInfoComplete | kXNetXnQosInfoTargetContacted |
                       kXNetXnQosInfoTargetDisabled;
        }
        uint32_t pend = uint32_t(qos_mem->count_pending);
        if (pend > 0) qos_mem->count_pending = pend - 1;
        continue;
      }

      // Remote (or same-host second instance) UDP QoS probe.
      uint16_t sent = 0;
      uint16_t recvd = 0;
      std::vector<uint16_t> rtts;
      std::vector<uint8_t> qos_blob;

      if (fd >= 0) {
        sockaddr_in dst = {};
#if XE_PLATFORM_MAC
        dst.sin_len = sizeof(sockaddr_in);
#endif
        dst.sin_family = AF_INET;
        // Same-machine peers share our LAN IP, so broadcast with target MAC
        // so SO_REUSEPORT delivers the request to the peer instance.
        bool same_host =
            (peer_ip_host == 0 || peer_ip_host == INADDR_LOOPBACK ||
             peer_ip_host == own_ip_host);
        dst.sin_addr.s_addr =
            htonl(same_host ? INADDR_BROADCAST : peer_ip_host);
        dst.sin_port = htons(qos_port);
        if (const uint32_t peer_instance =
                LocalInstanceFromXnAddr(peer.xnaddr)) {
          // Another copy on this Mac answers on its own QoS port.
          same_host = false;
          dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
          dst.sin_port =
              htons(uint16_t(qos_port + XNetLocalPortOffset(peer_instance)));
        }

        for (uint32_t p = 0; p < probes_to_send && !task_ptr->cancel.load();
             ++p) {
          const uint32_t seq = seq_counter++;
          uint8_t req[kQosHeaderSize + kQosTitleExtensionSize] = {};
          std::memcpy(req, kQosMagic, 4);
          req[4] = kQosVersion;
          req[5] = kQosTypeReq;
          xe::store_and_swap<uint16_t>(req + 6, 0);
          xe::store_and_swap<uint32_t>(req + 8, seq);
          std::memcpy(req + 12, peer.xnkid.data(), 8);
          std::memcpy(req + 20, peer.xnaddr.abEnet, 6);
          const size_t req_len =
              XNetTitleIsolation() ? sizeof(req) : kQosHeaderSize;
          if (req_len == sizeof(req)) {
            std::memcpy(req + kQosHeaderSize, kQosTitleMagic, 4);
            xe::store_and_swap<uint32_t>(req + kQosHeaderSize + 4,
                                         XNetGameTagTitle());
          }

          const auto t0 = std::chrono::steady_clock::now();
          auto sret = sendto(fd, reinterpret_cast<const char*>(req),
                             req_len, 0, reinterpret_cast<sockaddr*>(&dst),
                             sizeof(dst));
          if (sret < 0 && same_host) {
            dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            sret = sendto(fd, reinterpret_cast<const char*>(req), req_len, 0,
                          reinterpret_cast<sockaddr*>(&dst), sizeof(dst));
          }
          if (sret < 0) continue;
          sent++;

          // Wait up to 250ms for matching QoS response.
          const auto deadline = t0 + std::chrono::milliseconds(250);
          while (!task_ptr->cancel.load()) {
            const auto now = std::chrono::steady_clock::now();
            if (now >= deadline) break;
            const int rem_ms = static_cast<int>(
                std::chrono::duration_cast<std::chrono::milliseconds>(deadline -
                                                                      now)
                    .count());
            const int wait_ms = std::clamp(rem_ms, 1, 20);
#ifndef XE_PLATFORM_WIN32
            struct pollfd pfd = {};
            pfd.fd = fd;
            pfd.events = POLLIN;
            if (poll(&pfd, 1, wait_ms) <= 0) continue;
#else
            fd_set rfds;
            FD_ZERO(&rfds);
            FD_SET(fd, &rfds);
            timeval tv = {0, wait_ms * 1000};
            if (select(0, &rfds, nullptr, nullptr, &tv) <= 0) continue;
#endif
            sockaddr_in from = {};
            socklen_t from_len = sizeof(from);
            auto rn = recvfrom(fd, reinterpret_cast<char*>(rx_buf.data()),
                               static_cast<int>(rx_buf.size()), 0,
                               reinterpret_cast<sockaddr*>(&from), &from_len);
            if (rn < static_cast<decltype(rn)>(kQosHeaderSize)) continue;
            if (std::memcmp(rx_buf.data(), kQosMagic, 4) != 0) continue;
            if (rx_buf[4] != kQosVersion || rx_buf[5] != kQosTypeRsp) continue;
            if (xe::load_and_swap<uint32_t>(rx_buf.data() + 8) != seq) continue;
            if (std::memcmp(rx_buf.data() + 12, peer.xnkid.data(), 8) != 0) {
              continue;
            }
            const uint16_t dlen =
                xe::load_and_swap<uint16_t>(rx_buf.data() + 6);
            if (kQosHeaderSize + dlen > static_cast<size_t>(rn)) continue;
            const auto ms = static_cast<uint16_t>(
                std::max<int64_t>(1, std::chrono::duration_cast<
                                         std::chrono::milliseconds>(
                                         std::chrono::steady_clock::now() - t0)
                                         .count()));
            rtts.push_back(ms);
            recvd++;
            if (dlen > 0) {
              qos_blob.assign(rx_buf.data() + kQosHeaderSize,
                              rx_buf.data() + kQosHeaderSize +
                                  std::min<uint16_t>(dlen, kMaxQosDataBytes));
            }
            break;
          }
        }
      }

      info.probes_xmit = sent;
      info.probes_recv = recvd;
      if (recvd > 0) {
        std::sort(rtts.begin(), rtts.end());
        info.rtt_min_in_msecs = rtts.front();
        info.rtt_med_in_msecs = rtts[rtts.size() / 2];
        info.up_bits_per_sec = 65536;
        info.down_bits_per_sec = 65536;
        uint8_t f = kXNetXnQosInfoComplete | kXNetXnQosInfoTargetContacted;
        if (!qos_blob.empty()) {
          std::memcpy(data_host, qos_blob.data(), qos_blob.size());
          info.data_len = uint16_t(qos_blob.size());
          info.data_ptr = data_guest;
          f |= kXNetXnQosInfoDataReceived;
        }
        info.flags = f;
      } else {
        info.flags = kXNetXnQosInfoComplete;
      }

      uint32_t pend = uint32_t(qos_mem->count_pending);
      if (pend > 0) qos_mem->count_pending = pend - 1;
    }

    if (fd >= 0) {
#ifdef XE_PLATFORM_WIN32
      closesocket(fd);
#else
      close(fd);
#endif
    }

    if (!task_ptr->cancel.load() && event_handle) {
      auto ev = ks->object_table()->LookupObject<XEvent>(event_handle);
      if (ev) ev->Set(0, false);
    }
  });

  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    xnet_qos_lookups[qos_guest] = std::move(task);
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetQosLookup, kNetworking, kImplemented);

dword_result_t NetDll_XNetQosServiceLookup_entry(dword_t caller, dword_t flags,
                                                 dword_t event_handle,
                                                 lpdword_t pqos) {
  // Offline Xbox 360 returns WSAEACCES (0x271D).
  return uint32_t(X_WSAError::X_WSAEACCES);
}
DECLARE_XAM_EXPORT1(NetDll_XNetQosServiceLookup, kNetworking, kStub);

dword_result_t NetDll_XNetQosRelease_entry(dword_t caller,
                                           pointer_t<XNQOS> qos) {
  if (!qos) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  std::unique_ptr<XNetQosLookupTask> task;
  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    auto it = xnet_qos_lookups.find(qos.guest_address());
    if (it != xnet_qos_lookups.end()) {
      task = std::move(it->second);
      xnet_qos_lookups.erase(it);
    }
  }
  if (task) {
    task->cancel.store(true);
    if (task->worker.joinable()) {
      task->worker.join();
    }
  }
  kernel_memory()->SystemHeapFree(qos.guest_address());
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetQosRelease, kNetworking, kImplemented);

dword_result_t NetDll_XNetQosListen_entry(dword_t caller, lpvoid_t id,
                                          lpvoid_t data, dword_t data_size,
                                          dword_t bits_per_sec, dword_t flags) {
  if (!id) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  bool should_start_responder = false;
  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    auto kid = ReadXnkid(id);
    if (!HasXnetKeyLocked(kid)) {
      return uint32_t(X_WSAError::X_WSAEINVAL);
    }
    constexpr uint32_t kEnable = 0x01;
    constexpr uint32_t kDisable = 0x02;
    constexpr uint32_t kSetData = 0x04;
    constexpr uint32_t kSetBps = 0x08;
    constexpr uint32_t kRelease = 0x10;
    if (flags & kRelease) {
      xnet_qos_listeners.erase(kid);
      return 0;
    }
    auto& entry = xnet_qos_listeners[kid];
    if (flags & kEnable) {
      entry.enabled = true;
      should_start_responder = true;
    }
    if (flags & kDisable) entry.enabled = false;
    if ((flags & kSetData) && data && data_size) {
      entry.data.assign(data.as<uint8_t*>(), data.as<uint8_t*>() + data_size);
    }
    if (flags & kSetBps) entry.bits_per_sec = bits_per_sec;
  }
  if (should_start_responder) {
    EnsureQosResponderStarted();
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetQosListen, kNetworking, kImplemented);

dword_result_t NetDll_XNetQosGetListenStats_entry(dword_t caller, lpvoid_t id,
                                                  lpvoid_t stats_ptr) {
  if (!id || !stats_ptr) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  const uint32_t sz = xe::load_and_swap<uint32_t>(stats_ptr);
  if (sz < 0x24) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  std::lock_guard<std::mutex> lock(xnet_state_mutex);
  auto kid = ReadXnkid(id);
  auto it = xnet_qos_listeners.find(kid);
  if (it == xnet_qos_listeners.end()) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  uint8_t* out = stats_ptr.as<uint8_t*>();
  std::memset(out + 4, 0, 0x20);
  xe::store_and_swap<uint32_t>(out + 0x04, it->second.requests_received);
  xe::store_and_swap<uint32_t>(out + 0x08, it->second.requests_answered);
  xe::store_and_swap<uint32_t>(out + 0x0C, it->second.data_bytes_sent);
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetQosGetListenStats, kNetworking, kImplemented);

dword_result_t NetDll_inet_addr_entry(lpstring_t addr_ptr) {
  if (!addr_ptr) {
    return -1;
  }

  uint32_t addr = inet_addr(addr_ptr);
  // https://docs.microsoft.com/en-us/windows/win32/api/winsock2/nf-winsock2-inet_addr#return-value
  // Based on console research it seems like x360 uses old version of inet_addr
  // In case of empty string it return 0 instead of -1
  if (addr == -1 && !addr_ptr.value().length()) {
    return 0;
  }

  return xe::byte_swap(addr);
}
DECLARE_XAM_EXPORT1(NetDll_inet_addr, kNetworking, kImplemented);

dword_result_t XampXAuthStartup_entry(pointer_t<XAUTH_SETTINGS> setttings) {
  // TODO: save setttings for use later, save current count of setttings, use
  // ExRegisterTitleTerminateNotification with priority = 0x6c000001 and
  // notification_routine set to some xam function and create true. call again
  // with create false and set registor values to zero after. also checks a pre
  // set overlapped if result = X_ERROR_IO_PENDING and if true call
  // XMsgCancelIORequest for that overlap with wait true
  if (setttings->SizeOfStruct != 8) {
    return 0x80158401;
  }

  return 0x80158406;
}
DECLARE_XAM_EXPORT1(XampXAuthStartup, kNetworking, kStub);

void XampXAuthShutdown_entry(lpdword_t xauth_count_ptr) {
  // reduce xauth_count by 1 and return current count. if xauth_count = 0 then
  // check a pre set overlapped if result = X_ERROR_IO_PENDING and if true call
  // XMsgCancelIORequest for that overlap with wait true, next call
  // ExRegisterTitleTerminateNotification with same registor as XampXAuthStartup
  // with create set false
  *xauth_count_ptr = 0;
}
DECLARE_XAM_EXPORT1(XampXAuthShutdown, kNetworking, kStub);

dword_result_t XampXAuthGetTitleBuffer_entry() {
  // returns title buffer set by XampXAuthStartup, non-zero causes crash
  return 0;
}
DECLARE_XAM_EXPORT1(XampXAuthGetTitleBuffer, kNetworking, kStub);

dword_result_t NetDll_XHttpStartup_entry(dword_t caller, dword_t reserved,
                                         dword_t reserved_ptr,
                                         const ppc_context_t& ctx) {
  // All created X_HTTP_OBJECTs' pointers are saved into a global array where
  // other http functions use the xnc to recall them from. ex)
  // X_HTTP_OBJECT_PTR_ARRAY[xnc]
  // if caller == 2 use XamAllocEx(0x20b00000, 0x5000000, sizeof(X_HTTP_OBJECT),
  // &object); if it returns error use XThread::SetLastError(0xE). Use
  // xboxkrnl::xeAllocatePoolTypeWithTag if caller != 2 with tag = 0x48545450,
  // and pool_selector = 1 Increase global count of existing xhttp objects when
  // made. Sets new X_HTTP_OBJECT caller_type = caller, refcount = 1, unk3 = 0,
  // & zeros object->perf calls NetDll_WSAStartup here where if the error
  // returned is 0x2726, then it calls NetDll_WSACleanup and remove the
  // X_HTTP_OBJECT from array and call XamFree or ExFreePool to remove it from
  // memory. Use the returned error in SetLastError

  XThread::SetLastError(X_ERROR_SUCCESS);
  return 1;
}
DECLARE_XAM_EXPORT1(NetDll_XHttpStartup, kNetworking, kStub);

dword_result_t NetDll_XHttpShutdown_entry(dword_t caller) {
  // NetDll_XHttpStartup creates nothing to release.
  XThread::SetLastError(X_ERROR_SUCCESS);
  return 1;
}
DECLARE_XAM_EXPORT1(NetDll_XHttpShutdown, kNetworking, kStub);

dword_result_t NetDll_XHttpOpen_entry(dword_t caller, lpstring_t user_agent,
                                      dword_t access_type,
                                      lpstring_t proxy_name,
                                      lpstring_t proxy_bypass, dword_t flags) {
  // retrieves xhttp directly from array X_HTTP_OBJECT_PTR_ARRAY[xnc]
  if ((access_type != 0 && access_type != 1 && access_type != 3) ||
      proxy_bypass) {
    XThread::SetLastError(X_ERROR_INVALID_PARAMETER);
  }

  XThread::SetLastError(X_ERROR_NOT_SUPPORTED);  // Until properly implemented
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XHttpOpen, kNetworking, kStub);

dword_result_t NetDll_socket_entry(dword_t caller, dword_t af, dword_t type,
                                   dword_t protocol) {
  XSocket* socket = new XSocket(kernel_state());
  X_STATUS result = socket->Initialize(XSocket::AddressFamily((uint32_t)af),
                                       XSocket::Type((uint32_t)type),
                                       XSocket::Protocol((uint32_t)protocol));

  if (XFAILED(result)) {
    socket->Release();

    XThread::SetLastError(socket->GetLastWSAError());
    XELOGE("NetDll_socket: failed with error {:08X}",
           socket->GetLastWSAError());
    return -1;
  }

  return socket->handle();
}
DECLARE_XAM_EXPORT1(NetDll_socket, kNetworking, kImplemented);

dword_result_t NetDll_closesocket_entry(dword_t caller, dword_t socket_handle) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  // TODO: Absolutely delete this object. It is no longer valid after calling
  // closesocket.
  socket->Close();
  socket->ReleaseHandle();
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_closesocket, kNetworking, kImplemented);

int_result_t NetDll_shutdown_entry(dword_t caller, dword_t socket_handle,
                                   int_t how) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  auto ret = socket->Shutdown(how);
  if (ret == -1) {
    XThread::SetLastError(socket->GetLastWSAError());
  }
  return ret;
}
DECLARE_XAM_EXPORT1(NetDll_shutdown, kNetworking, kImplemented);

dword_result_t NetDll_setsockopt_entry(dword_t caller, dword_t socket_handle,
                                       dword_t level, dword_t optname,
                                       lpvoid_t optval_ptr, dword_t optlen) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  X_STATUS status = socket->SetOption(level, optname, optval_ptr, optlen);
  if (XFAILED(status)) {
    XThread::SetLastError(socket->last_wsa_error() ? socket->last_wsa_error()
                                                   : XSocket::GetLastWSAError());
    return -1;
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_setsockopt, kNetworking, kImplemented);

dword_result_t NetDll_getsockopt_entry(dword_t caller, dword_t socket_handle,
                                       dword_t level, dword_t optname,
                                       lpvoid_t optval_ptr, lpdword_t optlen) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }
  if (!optlen) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAEFAULT));
    return -1;
  }

  uint32_t native_len = *optlen;
  X_STATUS status = socket->GetOption(level, optname, optval_ptr, &native_len);
  *optlen = native_len;
  if (XFAILED(status)) {
    XThread::SetLastError(socket->last_wsa_error() ? socket->last_wsa_error()
                                                   : XSocket::GetLastWSAError());
    return -1;
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_getsockopt, kNetworking, kImplemented);

dword_result_t NetDll_ioctlsocket_entry(dword_t caller, dword_t socket_handle,
                                        dword_t cmd, lpvoid_t arg_ptr) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  X_STATUS status = socket->IOControl(cmd, arg_ptr);
  if (XFAILED(status)) {
    XThread::SetLastError(socket->GetLastWSAError());
    XELOGE("NetDll_ioctlsocket: failed with error {:08X}",
           socket->GetLastWSAError());
    return -1;
  }

  // TODO
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_ioctlsocket, kNetworking, kImplemented);

dword_result_t NetDll_bind_entry(dword_t caller, dword_t socket_handle,
                                 pointer_t<XSOCKADDR_IN> name,
                                 dword_t namelen) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  N_XSOCKADDR_IN native_name(name);
  X_STATUS status = socket->Bind(&native_name, namelen);
  if (XFAILED(status)) {
    const uint32_t error = socket->last_wsa_error()
                               ? socket->last_wsa_error()
                               : XSocket::GetLastWSAError();
    XThread::SetLastError(error);
    XELOGE("NetDll_bind: failed with error {:08X}", error);
    return -1;
  }

  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_bind, kNetworking, kImplemented);

dword_result_t NetDll_connect_entry(dword_t caller, dword_t socket_handle,
                                    pointer_t<XSOCKADDR> name,
                                    dword_t namelen) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  N_XSOCKADDR native_name(name);
  X_STATUS status = socket->Connect(&native_name, namelen);
  if (XFAILED(status)) {
    XThread::SetLastError(socket->last_wsa_error() ? socket->last_wsa_error()
                                                   : XSocket::GetLastWSAError());
    return -1;
  }

  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_connect, kNetworking, kImplemented);

dword_result_t NetDll_listen_entry(dword_t caller, dword_t socket_handle,
                                   int_t backlog) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  X_STATUS status = socket->Listen(backlog);
  if (XFAILED(status)) {
    XThread::SetLastError(socket->GetLastWSAError());
    return -1;
  }

  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_listen, kNetworking, kImplemented);

dword_result_t NetDll_accept_entry(dword_t caller, dword_t socket_handle,
                                   pointer_t<XSOCKADDR> addr_ptr,
                                   lpdword_t addrlen_ptr) {
  if (!addr_ptr) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAEFAULT));
    return -1;
  }

  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  N_XSOCKADDR native_addr(addr_ptr);
  int native_len = *addrlen_ptr;
  auto new_socket = socket->Accept(&native_addr, &native_len);
  if (new_socket) {
    addr_ptr->address_family = native_addr.address_family;
    std::memcpy(addr_ptr->sa_data, native_addr.sa_data, *addrlen_ptr - 2);
    *addrlen_ptr = native_len;

    return new_socket->handle();
  } else {
    XThread::SetLastError(socket->GetLastWSAError());
    return -1;
  }
}
DECLARE_XAM_EXPORT1(NetDll_accept, kNetworking, kImplemented);

struct x_fd_set {
  xe::be<uint32_t> fd_count;
  xe::be<uint32_t> fd_array[64];
};

struct host_set {
  uint32_t count = 0;
  object_ref<XSocket> sockets[64];

  // Returns 0 on success, or a Winsock error code on invalid input.
  uint32_t Load(const x_fd_set* guest_set) {
    if (guest_set->fd_count > 64) {
      return uint32_t(X_WSAError::X_WSAEINVAL);
    }
    this->count = guest_set->fd_count;
    for (uint32_t i = 0; i < this->count; ++i) {
      auto socket_handle = static_cast<X_HANDLE>(guest_set->fd_array[i]);
      if (socket_handle == -1) {
        this->count = i;
        break;
      }
      // Convert from Xenia -> native
      auto socket =
          kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
      if (!socket) {
        return uint32_t(X_WSAError::X_WSAENOTSOCK);
      }
      this->sockets[i] = socket;
    }
    return 0;
  }

  void Store(x_fd_set* guest_set) {
    guest_set->fd_count = 0;
    for (uint32_t i = 0; i < this->count; ++i) {
      auto socket = this->sockets[i];
      guest_set->fd_array[guest_set->fd_count++] = socket->handle();
    }
  }

  void Store(fd_set* native_set, int* max_fd) {
    FD_ZERO(native_set);
    for (uint32_t i = 0; i < this->count; ++i) {
      auto fd = this->sockets[i]->native_handle();
#ifdef XE_PLATFORM_WIN32
      FD_SET(fd, native_set);
#else
      int native_fd = static_cast<int>(fd);
      if (native_fd < 0 || native_fd >= FD_SETSIZE) {
        continue;
      }
      if (native_fd > *max_fd) {
        *max_fd = native_fd;
      }
      FD_SET(native_fd, native_set);
#endif
    }
  }

  bool HasFdAtOrAboveSetSize() const {
#ifndef XE_PLATFORM_WIN32
    for (uint32_t i = 0; i < this->count; ++i) {
      int native_fd = static_cast<int>(this->sockets[i]->native_handle());
      if (native_fd >= FD_SETSIZE) {
        return true;
      }
    }
#endif
    return false;
  }

  void UpdateFrom(fd_set* native_set) {
    uint32_t new_count = 0;
    for (uint32_t i = 0; i < this->count; ++i) {
      auto socket = this->sockets[i];
#ifdef XE_PLATFORM_WIN32
      if (FD_ISSET(socket->native_handle(), native_set)) {
        this->sockets[new_count++] = socket;
      }
#else
      int native_fd = static_cast<int>(socket->native_handle());
      if (native_fd >= 0 && native_fd < FD_SETSIZE &&
          FD_ISSET(native_fd, native_set)) {
        this->sockets[new_count++] = socket;
      }
#endif
    }
    this->count = new_count;
  }
};

// One wait of NetDll_select over the loaded sets: narrows each to the ready
// sockets and returns how many, or -1 with the Winsock error in *error.
static int SelectWaitOnce(uint32_t nfds, host_set& host_readfds,
                          bool has_read, host_set& host_writefds,
                          bool has_write, host_set& host_exceptfds,
                          bool has_except, timeval* timeout_in,
                          uint32_t* error) {
#ifndef XE_PLATFORM_WIN32
  // POSIX select() requires nfds = max(native_fd) + 1 (Winsock ignores nfds,
  // and Xbox 360 titles pass guest_handle + 1 such as 0x08F5 > FD_SETSIZE,
  // which makes Darwin select() fail immediately with EINVAL). Fall back to
  // poll() if any native descriptor reaches FD_SETSIZE so FD_SET never
  // overflows.
  if (host_readfds.HasFdAtOrAboveSetSize() ||
      host_writefds.HasFdAtOrAboveSetSize() ||
      host_exceptfds.HasFdAtOrAboveSetSize()) {
    pollfd pfds[64 * 3];
    nfds_t pfd_count = 0;
    const nfds_t read_base = pfd_count;
    for (uint32_t i = 0; i < host_readfds.count; ++i) {
      pfds[pfd_count++] = {
          static_cast<int>(host_readfds.sockets[i]->native_handle()), POLLIN,
          0};
    }
    const nfds_t write_base = pfd_count;
    for (uint32_t i = 0; i < host_writefds.count; ++i) {
      pfds[pfd_count++] = {
          static_cast<int>(host_writefds.sockets[i]->native_handle()), POLLOUT,
          0};
    }
    const nfds_t except_base = pfd_count;
    for (uint32_t i = 0; i < host_exceptfds.count; ++i) {
      pfds[pfd_count++] = {
          static_cast<int>(host_exceptfds.sockets[i]->native_handle()), POLLPRI,
          0};
    }
    int timeout_ms = -1;
    if (timeout_in) {
      if (timeout_in->tv_sec < 0 || timeout_in->tv_usec < 0) {
        *error = uint32_t(X_WSAError::X_WSAEINVAL);
        return -1;
      }
      if (timeout_in->tv_sec == 0 && timeout_in->tv_usec == 0) {
        timeout_ms = 0;
      } else {
        int64_t ms = int64_t(timeout_in->tv_sec) * 1000 +
                     (int64_t(timeout_in->tv_usec) + 999) / 1000;
        timeout_ms =
            static_cast<int>(std::clamp<int64_t>(ms, 1, INT_MAX));
      }
    }
    int poll_ret = poll(pfds, pfd_count, timeout_ms);
    if (poll_ret < 0) {
      *error = XSocket::GetLastWSAError();
      return -1;
    }
    auto filter_poll = [&](host_set& set, nfds_t base, short mask) {
      uint32_t new_count = 0;
      for (uint32_t i = 0; i < set.count; ++i) {
        if (pfds[base + i].revents & mask) {
          set.sockets[new_count++] = set.sockets[i];
        }
      }
      set.count = new_count;
    };
    int ready_total = 0;
    if (has_read) {
      filter_poll(host_readfds, read_base, POLLIN | POLLHUP | POLLERR);
      ready_total += static_cast<int>(host_readfds.count);
    }
    if (has_write) {
      filter_poll(host_writefds, write_base, POLLOUT | POLLERR);
      ready_total += static_cast<int>(host_writefds.count);
    }
    if (has_except) {
      filter_poll(host_exceptfds, except_base, POLLPRI | POLLERR);
      ready_total += static_cast<int>(host_exceptfds.count);
    }
    return ready_total;
  }
#endif

  int max_fd = -1;
  fd_set native_readfds = {0};
  if (has_read) {
    host_readfds.Store(&native_readfds, &max_fd);
  }
  fd_set native_writefds = {0};
  if (has_write) {
    host_writefds.Store(&native_writefds, &max_fd);
  }
  fd_set native_exceptfds = {0};
  if (has_except) {
    host_exceptfds.Store(&native_exceptfds, &max_fd);
  }

#ifdef XE_PLATFORM_WIN32
  int native_nfds = static_cast<int>(nfds);
#else
  int native_nfds = max_fd + 1;
#endif
  int ret = select(native_nfds, has_read ? &native_readfds : nullptr,
                   has_write ? &native_writefds : nullptr,
                   has_except ? &native_exceptfds : nullptr, timeout_in);
  if (ret < 0) {
    *error = XSocket::GetLastWSAError();
    return -1;
  }
  if (has_read) {
    host_readfds.UpdateFrom(&native_readfds);
  }
  if (has_write) {
    host_writefds.UpdateFrom(&native_writefds);
  }
  if (has_except) {
    host_exceptfds.UpdateFrom(&native_exceptfds);
  }
  return ret;
}

int_result_t NetDll_select_entry(dword_t caller, dword_t nfds,
                                 pointer_t<x_fd_set> readfds,
                                 pointer_t<x_fd_set> writefds,
                                 pointer_t<x_fd_set> exceptfds,
                                 lpvoid_t timeout_ptr) {
  host_set loaded_readfds;
  if (readfds) {
    if (uint32_t err = loaded_readfds.Load(readfds)) {
      XThread::SetLastError(err);
      return -1;
    }
  }
  host_set loaded_writefds;
  if (writefds) {
    if (uint32_t err = loaded_writefds.Load(writefds)) {
      XThread::SetLastError(err);
      return -1;
    }
  }
  host_set loaded_exceptfds;
  if (exceptfds) {
    if (uint32_t err = loaded_exceptfds.Load(exceptfds)) {
      XThread::SetLastError(err);
      return -1;
    }
  }
  timeval* timeout_in = nullptr;
  timeval timeout = {};
  if (timeout_ptr) {
    int32_t tv_sec = static_cast<int32_t>(timeout_ptr.as_array<int32_t>()[0]);
    int32_t tv_usec = static_cast<int32_t>(timeout_ptr.as_array<int32_t>()[1]);
    Clock::ScaleGuestDurationTimeval(&tv_sec, &tv_usec);
    timeout.tv_sec = tv_sec;
    timeout.tv_usec = tv_usec;
    timeout_in = &timeout;
  }

  // A socket whose only queued datagrams are its own broadcasts
  // (--xnet_drop_own_broadcasts) is not readable, as on a console: drop them
  // before waiting, and if they were all a wait woke for, wait again for the
  // rest of the timeout (a blocking recvfrom would otherwise hang).
  const bool valid_timeout =
      !timeout_in || (timeout.tv_sec >= 0 && timeout.tv_usec >= 0);
  const auto wait_start = std::chrono::steady_clock::now();
  const auto wait_length =
      std::chrono::seconds(valid_timeout ? timeout.tv_sec : 0) +
      std::chrono::microseconds(valid_timeout ? timeout.tv_usec : 0);
  host_set host_readfds;
  host_set host_writefds;
  host_set host_exceptfds;
  int ready = 0;
  for (;;) {
    host_readfds = loaded_readfds;
    host_writefds = loaded_writefds;
    host_exceptfds = loaded_exceptfds;
    for (uint32_t i = 0; i < host_readfds.count; ++i) {
      host_readfds.sockets[i]->DiscardUndeliverable();
    }
    if (timeout_in && valid_timeout) {
      const auto left =
          std::max(std::chrono::steady_clock::duration::zero(),
                   wait_length - (std::chrono::steady_clock::now() -
                                  wait_start));
      const auto left_us =
          std::chrono::duration_cast<std::chrono::microseconds>(left).count();
      timeout.tv_sec = decltype(timeout.tv_sec)(left_us / 1000000);
      timeout.tv_usec = decltype(timeout.tv_usec)(left_us % 1000000);
    }
    uint32_t error = 0;
    ready = SelectWaitOnce(nfds, host_readfds, bool(readfds), host_writefds,
                           bool(writefds), host_exceptfds, bool(exceptfds),
                           timeout_in, &error);
    if (ready < 0) {
      XThread::SetLastError(error);
      return -1;
    }
    uint32_t still_readable = 0;
    for (uint32_t i = 0; i < host_readfds.count; ++i) {
      if (host_readfds.sockets[i]->DiscardUndeliverable()) {
        host_readfds.sockets[still_readable++] = host_readfds.sockets[i];
      }
    }
    const int dropped = int(host_readfds.count - still_readable);
    host_readfds.count = still_readable;
    ready -= dropped;
    const bool timed_out =
        timeout_in &&
        std::chrono::steady_clock::now() - wait_start >= wait_length;
    if (ready > 0 || !dropped || timed_out) {
      break;
    }
  }
  if (readfds) {
    host_readfds.Store(readfds);
  }
  if (writefds) {
    host_writefds.Store(writefds);
  }
  if (exceptfds) {
    host_exceptfds.Store(exceptfds);
  }
  return ready;
}
DECLARE_XAM_EXPORT1(NetDll_select, kNetworking, kImplemented);

dword_result_t NetDll_recv_entry(dword_t caller, dword_t socket_handle,
                                 lpvoid_t buf_ptr, dword_t buf_len,
                                 dword_t flags) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  int ret = socket->Recv(buf_ptr, buf_len, flags);
  if (ret == -1) {
    XThread::SetLastError(socket->GetLastWSAError());
  }
  return ret;
}
DECLARE_XAM_EXPORT1(NetDll_recv, kNetworking, kImplemented);

dword_result_t NetDll_recvfrom_entry(dword_t caller, dword_t socket_handle,
                                     lpvoid_t buf_ptr, dword_t buf_len,
                                     dword_t flags,
                                     pointer_t<XSOCKADDR_IN> from_ptr,
                                     lpdword_t fromlen_ptr) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  N_XSOCKADDR_IN native_from;
  if (from_ptr) {
    native_from = *from_ptr;
  }
  uint32_t native_fromlen = fromlen_ptr ? fromlen_ptr.value() : 0;
  int ret = socket->RecvFrom(buf_ptr, buf_len, flags, &native_from,
                             fromlen_ptr ? &native_fromlen : 0);

  if (from_ptr) {
    from_ptr->sin_family = native_from.sin_family;
    from_ptr->sin_port = native_from.sin_port;
    from_ptr->sin_addr = native_from.sin_addr;
    std::memset(from_ptr->x_sin_zero, 0, sizeof(from_ptr->x_sin_zero));
  }
  if (fromlen_ptr) {
    *fromlen_ptr = native_fromlen;
  }

  if (ret == -1) {
    XThread::SetLastError(socket->GetLastWSAError());
  }

  return ret;
}
DECLARE_XAM_EXPORT1(NetDll_recvfrom, kNetworking, kImplemented);

dword_result_t NetDll_send_entry(dword_t caller, dword_t socket_handle,
                                 lpvoid_t buf_ptr, dword_t buf_len,
                                 dword_t flags) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  int ret = socket->Send(buf_ptr, buf_len, flags);
  if (ret == -1) {
    XThread::SetLastError(socket->GetLastWSAError());
  }
  return ret;
}
DECLARE_XAM_EXPORT1(NetDll_send, kNetworking, kImplemented);

dword_result_t NetDll_sendto_entry(dword_t caller, dword_t socket_handle,
                                   lpvoid_t buf_ptr, dword_t buf_len,
                                   dword_t flags,
                                   pointer_t<XSOCKADDR_IN> to_ptr,
                                   dword_t to_len) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  N_XSOCKADDR_IN native_to(to_ptr);
  int ret = socket->SendTo(buf_ptr, buf_len, flags, &native_to, to_len);
  if (ret == -1) {
    XThread::SetLastError(socket->GetLastWSAError());
  }
  return ret;
}
DECLARE_XAM_EXPORT1(NetDll_sendto, kNetworking, kImplemented);

dword_result_t NetDll___WSAFDIsSet_entry(dword_t socket_handle,
                                         pointer_t<x_fd_set> fd_set) {
  const uint8_t max_fd_count =
      std::min((uint32_t)fd_set->fd_count, uint32_t(64));
  for (uint8_t i = 0; i < max_fd_count; i++) {
    if (fd_set->fd_array[i] == socket_handle) {
      return 1;
    }
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll___WSAFDIsSet, kNetworking, kImplemented);

void NetDll_WSASetLastError_entry(dword_t error_code) {
  XThread::SetLastError(error_code);
}
DECLARE_XAM_EXPORT1(NetDll_WSASetLastError, kNetworking, kImplemented);

dword_result_t NetDll_getsockname_entry(dword_t caller, dword_t socket_handle,
                                        lpvoid_t buf_ptr, lpdword_t len_ptr) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }

  int buffer_len = *len_ptr;

  X_STATUS status = socket->GetSockName(buf_ptr, &buffer_len);
  if (XFAILED(status)) {
    XThread::SetLastError(socket->GetLastWSAError());
    return -1;
  }

  *len_ptr = buffer_len;
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_getsockname, kNetworking, kImplemented);

dword_result_t NetDll_getpeername_entry(dword_t caller, dword_t socket_handle,
                                        lpvoid_t buf_ptr, lpdword_t len_ptr) {
  auto socket =
      kernel_state()->object_table()->LookupObject<XSocket>(socket_handle);
  if (!socket) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAENOTSOCK));
    return -1;
  }
  if (!buf_ptr || !len_ptr) {
    XThread::SetLastError(uint32_t(X_WSAError::X_WSAEFAULT));
    return -1;
  }

  int buffer_len = *len_ptr;
  X_STATUS status = socket->GetPeerName(buf_ptr, &buffer_len);
  if (XFAILED(status)) {
    XThread::SetLastError(socket->last_wsa_error() ? socket->last_wsa_error()
                                                   : XSocket::GetLastWSAError());
    return -1;
  }
  *len_ptr = buffer_len;
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_getpeername, kNetworking, kImplemented);

dword_result_t NetDll_XNetCreateKey_entry(dword_t caller, lpvoid_t key_id,
                                          lpvoid_t exchange_key) {
  if (!key_id || !exchange_key) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  std::random_device rnd;
  std::mt19937_64 gen(rnd());
  std::uniform_int_distribution<int> dist(0, 255);
  auto* kid = key_id.as<uint8_t*>();
  auto* key = exchange_key.as<uint8_t*>();
  for (int i = 0; i < 8; ++i) kid[i] = static_cast<uint8_t>(dist(gen));
  kid[0] = static_cast<uint8_t>((kid[0] & 0x0F) | 0xE0);  // System Link flag
  for (int i = 0; i < 16; ++i) key[i] = static_cast<uint8_t>(dist(gen));
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetCreateKey, kNetworking, kImplemented);

dword_result_t NetDll_XNetRegisterKey_entry(dword_t caller, lpvoid_t key_id,
                                            lpvoid_t exchange_key) {
  if (!key_id || !exchange_key) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  {
    std::lock_guard<std::mutex> lock(xnet_state_mutex);
    auto kid = ReadXnkid(key_id);
    if (xnet_session_keys.IsPromoted(kid)) {
      // Lent from a session; the title registers it now and owns it.
      xnet_session_keys.ReleasePromoted(kid);
      return 0;
    }
    if (xnet_keys.contains(kid)) {
      return uint32_t(X_WSAError::X_WSAEALREADY);
    }
    std::array<uint8_t, 16> key{};
    std::memcpy(key.data(), exchange_key, 16);
    xnet_keys[kid] = key;
  }
  if (cvars::xnet_peer_hello) {
    // A session's peers announce themselves to the QoS port (hello).
    EnsureQosResponderStarted();
  }
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetRegisterKey, kNetworking, kImplemented);

dword_result_t NetDll_XNetReplaceKey_entry(dword_t caller, lpvoid_t key_id_old,
                                           lpvoid_t key_id_new) {
  return uint32_t(X_WSAError::X_WSAEINVAL);
}
DECLARE_XAM_EXPORT1(NetDll_XNetReplaceKey, kNetworking, kStub);

dword_result_t NetDll_XNetUnregisterKey_entry(dword_t caller,
                                              lpvoid_t key_id) {
  if (!cvars::xnet_trace_send_stack.empty()) {
    XNetTraceGuestStack(kernel_memory(), "unregister-key");
  }
  if (!key_id) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  std::lock_guard<std::mutex> lock(xnet_state_mutex);
  auto kid = ReadXnkid(key_id);
  auto it = xnet_keys.find(kid);
  if (it == xnet_keys.end()) {
    return uint32_t(X_WSAError::X_WSAEINVAL);
  }
  xnet_keys.erase(it);
  xnet_qos_listeners.erase(kid);
  xnet_session_keys.ReleasePromoted(kid);
  return 0;
}
DECLARE_XAM_EXPORT1(NetDll_XNetUnregisterKey, kNetworking, kImplemented);

}  // namespace xam
}  // namespace kernel
}  // namespace xe

DECLARE_XAM_EMPTY_REGISTER_EXPORTS(Net);
