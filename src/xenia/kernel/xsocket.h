/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2015 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_XSOCKET_H_
#define XENIA_KERNEL_XSOCKET_H_

#include <atomic>
#include <condition_variable>
#include <deque>
#include <vector>
#include <cstring>
#include <memory>
#include <mutex>
#include <queue>
#include <thread>
#include <vector>

#include "xenia/base/byte_order.h"
#include "xenia/kernel/xam/xnet_protocol.h"
#include "xenia/kernel/xobject.h"

// No socket headers here: XSocket's own AF_INET enumerator would clash.
struct sockaddr_in;

namespace xe {
namespace kernel {
enum class X_WSAError : uint32_t {
  X_WSA_INVALID_PARAMETER = 0x0057,
  X_WSA_IO_INCOMPLETE = 0x03E4,
  X_WSA_IO_PENDING = 0x03E5,
  X_WSAEACCES = 0x271D,
  X_WSAEFAULT = 0x271E,
  X_WSAEINVAL = 0x2726,
  X_WSAEWOULDBLOCK = 0x2733,
  X_WSAEINPROGRESS = 0x2734,
  X_WSAEALREADY = 0x2735,
  X_WSAENOTSOCK = 0x2736,
  X_WSAEMSGSIZE = 0x2738,
  X_WSAENOPROTOOPT = 0x273A,
  X_WSAEADDRINUSE = 0x2740,
  X_WSAECANCELLED = 0x2777,
  X_WSASYSCALLFAILURE = 0x277B,
};

struct XSOCKADDR {
  xe::be<uint16_t> address_family;
  char sa_data[14];
};
static_assert_size(XSOCKADDR, 0x10);

struct N_XSOCKADDR {
  N_XSOCKADDR() {}
  N_XSOCKADDR(const XSOCKADDR* other) { *this = *other; }
  N_XSOCKADDR& operator=(const XSOCKADDR& other) {
    address_family = other.address_family;
    std::memcpy(sa_data, other.sa_data, xe::countof(sa_data));
    return *this;
  }

  uint16_t address_family;
  char sa_data[14];
};

struct XSOCKADDR_IN {
  xe::be<uint16_t> sin_family;

  // Always big-endian!
  xe::be<uint16_t> sin_port;
  xe::be<uint32_t> sin_addr;
  // sin_zero is defined as __pad on Android, so prefixed here.
  char x_sin_zero[8];
};
static_assert_size(XSOCKADDR_IN, 0x10);

// Xenia native sockaddr_in
struct N_XSOCKADDR_IN {
  N_XSOCKADDR_IN() {}
  N_XSOCKADDR_IN(const XSOCKADDR_IN* other) { *this = *other; }
  N_XSOCKADDR_IN& operator=(const XSOCKADDR_IN& other) {
    sin_family = other.sin_family;
    sin_port = other.sin_port;
    sin_addr = other.sin_addr;
    std::memset(x_sin_zero, 0, sizeof(x_sin_zero));

    return *this;
  }

  uint16_t sin_family;
  xe::be<uint16_t> sin_port;
  xe::be<uint32_t> sin_addr;
  // sin_zero is defined as __pad on Android, so prefixed here.
  char x_sin_zero[8];
};

// True if a datagram from `src`:`src_port` sent to a broadcast address is
// one the socket on host port `own_port` broadcast itself: it comes from that
// port on this Mac (loopback, or one of `local_addrs`). Another copy of
// macXenos on this Mac sends from its own ports, and another Mac from its own
// address, so neither matches.
bool XSocketIsOwnBroadcast(uint32_t src_host_order, uint16_t src_port,
                           uint16_t own_port, bool broadcast_dst,
                           const std::vector<uint32_t>& local_addrs);

// Logs the guest call stack (link register and back chain) of the current
// guest thread, for --xnet_trace_send_stack diagnostics.
void XNetTraceGuestStack(Memory* memory, const char* what);

class XSocket : public XObject {
 public:
  static constexpr uint32_t kStatusPending = 0x103;  // STATUS_PENDING
  // Writes Internal (and with_count: InternalHigh and Offset) of a title's
  // XWSAOVERLAPPED (--xnet_overlapped_status).
  static void WriteOverlappedStatus(KernelState* ks, uint32_t ov_guest_addr,
                                    uint32_t internal, uint32_t internal_high,
                                    uint32_t flags, bool with_count);
  // The same on host memory holding a guest XWSAOVERLAPPED (big-endian).
  static void EncodeOverlappedStatus(uint8_t* ov, uint32_t internal,
                                     uint32_t internal_high, uint32_t flags,
                                     bool with_count);
  // Internal of a finished operation: 0, or HRESULT_FROM_WIN32(wsa_error).
  static uint32_t OverlappedInternalFor(uint32_t wsa_error);
  static const XObject::Type kObjectType = XObject::Type::Socket;

  enum AddressFamily {
    AF_INET = 2,
  };

  enum Type {
    SOCK_STREAM = 1,
    SOCK_DGRAM = 2,
  };

  enum Protocol {
    XE_IPPROTO_TCP = 6,
    XE_IPPROTO_UDP = 17,

    // LIVE Voice and Data Protocol
    // https://blog.csdn.net/baozi3026/article/details/4277227
    // Format: [cbGameData][GameData(encrypted)][VoiceData(unencrypted)]
    XE_IPPROTO_VDP = 254,
  };

  XSocket(KernelState* kernel_state);
  ~XSocket();

  uint64_t native_handle() const { return native_handle_; }
  uint16_t bound_port() const { return bound_port_; }

  X_STATUS Initialize(AddressFamily af, Type type, Protocol proto);
  X_STATUS Close();

  X_STATUS GetOption(uint32_t level, uint32_t optname, void* optval_ptr,
                     uint32_t* optlen);
  X_STATUS SetOption(uint32_t level, uint32_t optname, void* optval_ptr,
                     uint32_t optlen);
  X_STATUS IOControl(uint32_t cmd, uint8_t* arg_ptr);
  X_STATUS EventSelect(uint32_t event_handle, uint32_t network_events);
  // Whether a WSAEventSelect condition holds now; UpdateEventSelect sets the
  // event when it does (and clears it otherwise with `rearm`).
  bool EventSelectReady();
  bool UpdateEventSelect(bool rearm);
  // For WSAWaitForMultipleEvents: sets the events among `events` whose
  // selected sockets are ready now. False when none of them belongs to a
  // socket (--xnet_event_select_rearm).
  static bool PollEventSelectFor(KernelState* kernel_state,
                                 const uint32_t* events, uint32_t count);

  X_STATUS Connect(N_XSOCKADDR* name, int name_len);
  X_STATUS Bind(N_XSOCKADDR_IN* name, int name_len);
  X_STATUS Listen(int backlog);
  X_STATUS GetSockName(uint8_t* buf, int* buf_len);
  X_STATUS GetPeerName(uint8_t* buf, int* buf_len);
  object_ref<XSocket> Accept(N_XSOCKADDR* name, int* name_len);
  int Shutdown(int how);

  int Recv(uint8_t* buf, uint32_t buf_len, uint32_t flags);
  int Send(const uint8_t* buf, uint32_t buf_len, uint32_t flags);

  int RecvFrom(uint8_t* buf, uint32_t buf_len, uint32_t flags,
               N_XSOCKADDR_IN* from, uint32_t* from_len);
  int SendTo(uint8_t* buf, uint32_t buf_len, uint32_t flags, N_XSOCKADDR_IN* to,
             uint32_t to_len);

  // Overlapped UDP/VDP WSARecvFrom support (matches Xbox 360 hardware).
  X_STATUS StartOverlappedRecvFrom(uint32_t ov_guest_addr,
                                   uint32_t event_handle,
                                   uint32_t buf_guest_addr, uint32_t buf_len,
                                   uint32_t from_guest_addr,
                                   uint32_t fromlen_guest_addr);
  bool GetOverlappedResult(uint32_t ov_guest_addr, uint32_t* bytes_transferred,
                           bool wait, uint32_t* flags, uint32_t* out_wsa_error);
  X_STATUS CancelOverlappedIO();

  // Drops datagrams the title must never see from the head of its receive
  // queue: this socket's own broadcasts (--xnet_drop_own_broadcasts), and
  // with --xnet_title_isolation datagrams without a game tag or with another
  // title's. False when the queue is then known empty.
  bool DiscardUndeliverable();

  uint32_t last_wsa_error() const { return last_wsa_error_; }
  // Whether a VDP datagram to guest address `to_addr` (host order) goes out
  // without its 2-byte game-data length (--xnet_vdp_insecure_plain).
  static bool VdpGoesPlain(uint32_t to_addr, const uint8_t* buf,
                           uint32_t buf_len);
  static uint32_t GetLastWSAError();

  struct packet {
    // These values are in network byte order.
    xe::be<uint16_t> src_port;
    xe::be<uint32_t> src_ip;

    uint16_t data_len;
    uint8_t data[1];
  };

  // Queue a packet into our internal buffer.
  bool QueuePacket(uint32_t src_ip, uint16_t src_port, const uint8_t* buf,
                   size_t len);

 private:
  XSocket(KernelState* kernel_state, uint64_t native_handle);
  uint64_t native_handle_ = -1;

  AddressFamily af_;    // Address family
  Type type_;           // Type (DGRAM/Stream/etc)
  Protocol proto_;      // Protocol (TCP/UDP/etc)
  bool secure_ = true;  // Secure socket (encryption enabled)

  // --xnet_local_instance: bind to a port from this copy's ephemeral range.
  bool BindLocalEphemeral(uint32_t guest_addr_host_order);
  void EnsureLocalEphemeralBound();

  bool bound_ = false;  // Explicitly bound to an IP address?
  uint16_t bound_port_ = 0;
  // The host port the OS gave an implicitly bound socket (getsockname).
  uint16_t own_port_cache_ = 0;
  // The title turned SO_REUSEADDR on (what the console's rule checks; Bind may
  // set the host option on its own).
  bool guest_reuseaddr_ = false;

  // One datagram (recvmsg with IP_RECVDSTADDR and IP_RECVIF): whether it was
  // sent to a broadcast address, and the interface it arrived on (0 if
  // unknown).
  int ReceiveDatagram(uint8_t* buf, uint32_t buf_len, int flags,
                      ::sockaddr_in* from, uint32_t* from_len,
                      bool* broadcast_dst, uint32_t* if_index = nullptr);
  // This socket's host port (bound, or implicitly bound by a send).
  uint16_t OwnHostPort();
  // A datagram this socket broadcast itself, looped back by the host
  // (--xnet_drop_own_broadcasts).
  bool IsOwnBroadcast(const ::sockaddr_in& from, bool broadcast_dst);

  // --xnet_title_isolation: what the game tag in front of a received
  // datagram (`data`, `n` bytes as received) says. `consume`: this read
  // takes the datagram off the queue (not a MSG_PEEK look).
  enum class Arrival {
    kDeliver,     // this title's: hand the payload after the tag over
    kUntagged,    // no tag: an older macXenos, or another program
    kOtherTitle,  // another game's
    kDuplicate,   // a second copy of one already delivered (two interfaces)
  };
  Arrival CheckGameTag(const uint8_t* data, int n, const ::sockaddr_in& from,
                       bool consume);
  // Trace label for a dropped datagram.
  static const char* ArrivalName(Arrival arrival);
  // Prepends this copy's game tag to an outgoing datagram.
  static void TagDatagram(const uint8_t* payload, uint32_t len,
                          std::vector<uint8_t>* out);

  // Game datagrams already delivered (sender, sequence), for kDuplicate.
  std::mutex duplicate_mutex_;
  xam::XNetDuplicateFilter duplicates_;

  bool broadcast_socket_ = false;
  bool vdp_plain_logged_ = false;
  uint32_t guest_sndbuf_ = 0x4000;
  uint32_t guest_rcvbuf_ = 0x4000;
  uint32_t last_wsa_error_ = 0;
  uint32_t event_select_handle_ = X_INVALID_HANDLE_VALUE;
  uint32_t event_select_mask_ = 0;

  struct OverlappedRecvState {
    uint32_t ov_guest_addr = 0;
    uint32_t event_handle = 0;
    uint32_t buf_guest_addr = 0;
    uint32_t buf_len = 0;
    uint32_t from_guest_addr = 0;
    uint32_t fromlen_guest_addr = 0;
    uint32_t bytes_transferred = 0;
    uint32_t flags = 0;
    uint32_t wsa_error = 0;
    bool active = false;
    bool completed = false;
    // The datagram and sender, kept until the title reads the result: a
    // re-post of this OVERLAPPED before that gets the same datagram.
    bool read_by_title = false;
    std::vector<uint8_t> data;
    XSOCKADDR_IN from = {};
  };
  std::mutex ov_mutex_;
  std::condition_variable ov_cv_;
  // Posted receives in post order (the oldest gets the next datagram), and
  // finished ones by OVERLAPPED address until the title posts it again.
  std::deque<OverlappedRecvState> ov_pending_;
  std::vector<OverlappedRecvState> ov_done_;
  bool ov_worker_running_ = false;
  std::thread ov_thread_;
  void JoinOverlappedThreadLocked(std::unique_lock<std::mutex>& lock);
  void StartOverlappedWorkerLocked();
  void FinishOverlappedLocked(KernelState* ks, OverlappedRecvState&& ov);
  void DeliverOverlappedLocked(KernelState* ks, OverlappedRecvState&& ov);
  void CancelPendingOverlappedLocked(KernelState* ks);

  std::unique_ptr<xe::threading::Event> event_;
  std::mutex incoming_packet_mutex_;
  std::queue<uint8_t*> incoming_packets_;
};

}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_XSOCKET_H_
