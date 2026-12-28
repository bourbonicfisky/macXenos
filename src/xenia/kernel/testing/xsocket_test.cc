/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <chrono>
#include <cstring>
#include <thread>
#include <vector>

#include "xenia/kernel/xsocket.h"

#include "third_party/catch/include/catch.hpp"
#include "xenia/base/byte_order.h"
#include "xenia/base/cvar.h"
#include "xenia/kernel/xam/xam_private.h"
#include "xenia/kernel/xam/xnet_protocol.h"

DECLARE_uint32(xnet_local_instance);
DECLARE_bool(xnet_console_reuseaddr_rules);
DECLARE_bool(xnet_drop_own_broadcasts);
DECLARE_bool(xnet_title_isolation);

namespace {
constexpr auto kGuestAfInet = xe::kernel::XSocket::AddressFamily::AF_INET;
constexpr auto kGuestSockStream = xe::kernel::XSocket::Type::SOCK_STREAM;
constexpr auto kGuestSockDgram = xe::kernel::XSocket::Type::SOCK_DGRAM;
}  // namespace

#ifndef XE_PLATFORM_WIN32
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#endif

namespace xe {
namespace kernel {
namespace test {

namespace {

constexpr uint32_t kGuestSolSocket = 0xFFFF;
constexpr uint32_t kGuestIpprotoIp = 0x0000;
constexpr uint32_t kGuestSoReuseAddr = 0x0004;
constexpr uint32_t kGuestSoBroadcast = 0x0020;
constexpr uint32_t kGuestSoLinger = 0x0080;
constexpr uint32_t kGuestSoSndBuf = 0x1001;
constexpr uint32_t kGuestSoRcvBuf = 0x1002;
constexpr uint32_t kGuestSoSndTimeo = 0x1005;
constexpr uint32_t kGuestSoRcvTimeo = 0x1006;
constexpr uint32_t kGuestSoError = 0x1007;
constexpr uint32_t kGuestSoType = 0x1008;
constexpr uint32_t kGuestIpTos = 0x0003;
constexpr uint32_t kGuestIpTtl = 0x0004;
constexpr uint32_t kGuestFionbio = 0x8004667Eu;
constexpr uint32_t kGuestFionread = 0x4004667Fu;
constexpr uint32_t kLoopbackBe = 0x7F000001u;

// Tests of addressing that use plain host sockets for "the other copy":
// those send and expect untagged datagrams.
struct TitleIsolationOff {
  bool saved = cvars::xnet_title_isolation;
  TitleIsolationOff() { cvars::xnet_title_isolation = false; }
  ~TitleIsolationOff() { cvars::xnet_title_isolation = saved; }
};

// A datagram as another copy of macXenos sends it: the game tag of
// `title_id` from `sender`, then `text`.
std::vector<uint8_t> TaggedDatagram(const char* text, uint32_t title_id,
                                    uint32_t sender, uint32_t sequence) {
  const size_t len = std::strlen(text);
  std::vector<uint8_t> out(xam::kXNetGameTagSize + len);
  xam::XNetGameTag tag;
  tag.title_id = title_id;
  tag.sender = sender;
  tag.sequence = sequence;
  xam::EncodeXNetGameTag(tag, out.data());
  std::memcpy(out.data() + xam::kXNetGameTagSize, text, len);
  return out;
}

}  // namespace

TEST_CASE("XSocket::SetOption translates guest option widths and endianness",
          "[kernel][xsocket]") {
  auto sock = make_object<XSocket>(nullptr);
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);

  SECTION("1-byte boolean SO_BROADCAST (F.E.A.R. 3)") {
    uint8_t on = 1;
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoBroadcast, &on,
                            sizeof(on)) == X_STATUS_SUCCESS);
#ifndef XE_PLATFORM_WIN32
    int host_val = 0;
    socklen_t host_len = sizeof(host_val);
    REQUIRE(getsockopt(static_cast<int>(sock->native_handle()), SOL_SOCKET,
                       SO_BROADCAST, &host_val, &host_len) == 0);
    CHECK(host_val != 0);
#endif
  }

  SECTION("1-byte boolean SO_REUSEADDR") {
    uint8_t on = 1;
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoReuseAddr, &on,
                            sizeof(on)) == X_STATUS_SUCCESS);
  }

  SECTION("4-byte big-endian SO_BROADCAST") {
    uint32_t on_be = xe::byte_swap<uint32_t>(1);
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoBroadcast, &on_be,
                            sizeof(on_be)) == X_STATUS_SUCCESS);
#ifndef XE_PLATFORM_WIN32
    int host_val = 0;
    socklen_t host_len = sizeof(host_val);
    REQUIRE(getsockopt(static_cast<int>(sock->native_handle()), SOL_SOCKET,
                       SO_BROADCAST, &host_val, &host_len) == 0);
    CHECK(host_val != 0);
#endif
  }

  SECTION("4-byte big-endian SO_RCVTIMEO and SO_SNDTIMEO (ms -> timeval)") {
    uint32_t ms_be = xe::byte_swap<uint32_t>(1250);
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoRcvTimeo, &ms_be,
                            sizeof(ms_be)) == X_STATUS_SUCCESS);
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoSndTimeo, &ms_be,
                            sizeof(ms_be)) == X_STATUS_SUCCESS);
#ifndef XE_PLATFORM_WIN32
    struct timeval tv = {};
    socklen_t tv_len = sizeof(tv);
    REQUIRE(getsockopt(static_cast<int>(sock->native_handle()), SOL_SOCKET,
                       SO_RCVTIMEO, &tv, &tv_len) == 0);
    CHECK(tv.tv_sec == 1);
    CHECK(tv.tv_usec == 250000);
#endif
  }

  SECTION("4-byte big-endian SO_SNDBUF and SO_RCVBUF") {
    uint32_t sz_be = xe::byte_swap<uint32_t>(32768);
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoSndBuf, &sz_be,
                            sizeof(sz_be)) == X_STATUS_SUCCESS);
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoRcvBuf, &sz_be,
                            sizeof(sz_be)) == X_STATUS_SUCCESS);
  }

  SECTION("4-byte big-endian SO_LINGER") {
    uint8_t linger_be[4] = {0x00, 0x01, 0x00, 0x05};  // onoff=1, linger=5s
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoLinger, linger_be,
                            sizeof(linger_be)) == X_STATUS_SUCCESS);
  }
}

TEST_CASE("XSocket::Bind gives a title a System Link port once",
          "[kernel][xsocket]") {
  auto open_socket = [](uint16_t port, bool reuse, X_STATUS* status) {
    auto sock = make_object<XSocket>(nullptr);
    REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                             XSocket::Protocol::XE_IPPROTO_VDP) ==
            X_STATUS_SUCCESS);
    if (reuse) {
      uint32_t on_be = xe::byte_swap<uint32_t>(1);
      REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoReuseAddr, &on_be,
                              sizeof(on_be)) == X_STATUS_SUCCESS);
    }
    N_XSOCKADDR_IN addr;
    std::memset(&addr, 0, sizeof(addr));
    addr.sin_family = kGuestAfInet;
    addr.sin_port = port;
    *status = sock->Bind(&addr, sizeof(addr));
    return sock;
  };
  X_STATUS status;
  auto first = open_socket(1000, false, &status);
  REQUIRE(status == X_STATUS_SUCCESS);

  // The host would share it (another copy of macXenos may use it as well).
  auto second = open_socket(1000, false, &status);
  CHECK(XFAILED(status));
  CHECK(second->last_wsa_error() == uint32_t(X_WSAError::X_WSAEADDRINUSE));

  auto other_port = open_socket(3074, false, &status);
  CHECK(status == X_STATUS_SUCCESS);
  auto asked = open_socket(1000, true, &status);
  CHECK(status == X_STATUS_SUCCESS);
  asked->Close();

  // Closing it frees the port for the title's next socket.
  first->Close();
  auto reopened = open_socket(1000, false, &status);
  CHECK(status == X_STATUS_SUCCESS);
}

TEST_CASE("XSocket::EventSelect switches socket to non-blocking mode",
          "[kernel][xsocket]") {
  auto sock = make_object<XSocket>(nullptr);
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);

  REQUIRE(sock->EventSelect(0xF8000128u, 0x00000001u /* FD_READ */) ==
          X_STATUS_SUCCESS);
#ifndef XE_PLATFORM_WIN32
  int flags = fcntl(static_cast<int>(sock->native_handle()), F_GETFL, 0);
  REQUIRE(flags >= 0);
  CHECK((flags & O_NONBLOCK) != 0);
#endif

  // Clearing events (mask == 0) must also succeed.
  REQUIRE(sock->EventSelect(X_INVALID_HANDLE_VALUE, 0) == X_STATUS_SUCCESS);
}

TEST_CASE("XSocket::GetOption matches Xbox 360 byte order and error rules",
          "[kernel][xsocket]") {
  auto sock = make_object<XSocket>(nullptr);
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);

  SECTION("Boolean options normalize to big-endian 0 or 1") {
    uint8_t on = 1;
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoBroadcast, &on,
                            sizeof(on)) == X_STATUS_SUCCESS);
    uint32_t out_be = 0xCDCDCDCDu;
    uint32_t out_len = sizeof(out_be);
    REQUIRE(sock->GetOption(kGuestSolSocket, kGuestSoBroadcast, &out_be,
                            &out_len) == X_STATUS_SUCCESS);
    CHECK(out_len == 4);
    CHECK(xe::byte_swap<uint32_t>(out_be) == 1u);

    uint32_t off_be = 0;
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoBroadcast, &off_be,
                            sizeof(off_be)) == X_STATUS_SUCCESS);
    out_len = sizeof(out_be);
    REQUIRE(sock->GetOption(kGuestSolSocket, kGuestSoBroadcast, &out_be,
                            &out_len) == X_STATUS_SUCCESS);
    CHECK(xe::byte_swap<uint32_t>(out_be) == 0u);

    // Zero-length SO_BROADCAST is accepted as a no-op on Xbox 360.
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoBroadcast, &off_be, 0) ==
            X_STATUS_SUCCESS);
  }

  SECTION("SO_RCVTIMEO roundtrips big-endian milliseconds") {
    uint32_t ms_be = xe::byte_swap<uint32_t>(250);
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoRcvTimeo, &ms_be,
                            sizeof(ms_be)) == X_STATUS_SUCCESS);
    uint32_t out_be = 0;
    uint32_t out_len = sizeof(out_be);
    REQUIRE(sock->GetOption(kGuestSolSocket, kGuestSoRcvTimeo, &out_be,
                            &out_len) == X_STATUS_SUCCESS);
    CHECK(out_len == 4);
    CHECK(xe::byte_swap<uint32_t>(out_be) == 250u);
  }

  SECTION("SO_TYPE returns big-endian guest socket type") {
    uint32_t out_be = 0;
    uint32_t out_len = sizeof(out_be);
    REQUIRE(sock->GetOption(kGuestSolSocket, kGuestSoType, &out_be, &out_len) ==
            X_STATUS_SUCCESS);
    CHECK(out_len == 4);
    CHECK(xe::byte_swap<uint32_t>(out_be) == uint32_t(kGuestSockDgram));
  }

  SECTION("Unsupported options fail with WSAENOPROTOOPT and zero 4B output") {
    uint32_t out_be = 0xCDCDCDCDu;
    uint32_t out_len = sizeof(out_be);
    CHECK(sock->GetOption(kGuestSolSocket, kGuestSoError, &out_be, &out_len) !=
          X_STATUS_SUCCESS);
    CHECK(sock->last_wsa_error() == uint32_t(X_WSAError::X_WSAENOPROTOOPT));
    CHECK(out_be == 0u);

    uint32_t ttl_be = xe::byte_swap<uint32_t>(64);
    CHECK(sock->SetOption(kGuestIpprotoIp, kGuestIpTtl, &ttl_be,
                          sizeof(ttl_be)) != X_STATUS_SUCCESS);
    CHECK(sock->last_wsa_error() == uint32_t(X_WSAError::X_WSAENOPROTOOPT));

    out_be = 0xCDCDCDCDu;
    out_len = sizeof(out_be);
    CHECK(sock->GetOption(kGuestIpprotoIp, kGuestIpTos, &out_be, &out_len) !=
          X_STATUS_SUCCESS);
    CHECK(sock->last_wsa_error() == uint32_t(X_WSAError::X_WSAENOPROTOOPT));
    CHECK(out_be == 0u);
  }
}

TEST_CASE("XSocket::IOControl(FIONREAD) reports exact UDP datagram payload size",
          "[kernel][xsocket]") {
  auto rx = make_object<XSocket>(nullptr);
  auto tx = make_object<XSocket>(nullptr);
  REQUIRE(rx->Initialize(kGuestAfInet, kGuestSockDgram,
                         XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  REQUIRE(tx->Initialize(kGuestAfInet, kGuestSockDgram,
                         XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);

  N_XSOCKADDR_IN bind_addr = {};
  bind_addr.sin_family = uint16_t(kGuestAfInet);
  bind_addr.sin_port = uint16_t(0);
  bind_addr.sin_addr = kLoopbackBe;
  REQUIRE(rx->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);

  XSOCKADDR_IN bound_guest = {};
  int bound_len = sizeof(bound_guest);
  REQUIRE(rx->GetSockName(reinterpret_cast<uint8_t*>(&bound_guest),
                          &bound_len) == X_STATUS_SUCCESS);
  const uint16_t rx_port = uint16_t(bound_guest.sin_port);
  REQUIRE(rx_port != 0);

  // Empty UDP socket reports 0 bytes available.
  uint32_t avail_be = 0xFFFFFFFFu;
  REQUIRE(rx->IOControl(kGuestFionread,
                        reinterpret_cast<uint8_t*>(&avail_be)) ==
          X_STATUS_SUCCESS);
  CHECK(xe::byte_swap<uint32_t>(avail_be) == 0u);

  // Sending an 11-byte datagram must report exactly 11 (not 11 + sockaddr hdr).
  uint8_t payload[11] = {'h', 'e', 'l', 'l', 'o', '_',
                         'x', 'n', 'e', 't', '!'};
  N_XSOCKADDR_IN dst = {};
  dst.sin_family = uint16_t(kGuestAfInet);
  dst.sin_port = rx_port;
  dst.sin_addr = kLoopbackBe;
  REQUIRE(tx->SendTo(payload, sizeof(payload), 0, &dst, sizeof(dst)) ==
          int(sizeof(payload)));

  // Wait briefly for loopback delivery.
  for (int i = 0; i < 50; ++i) {
    REQUIRE(rx->IOControl(kGuestFionread,
                          reinterpret_cast<uint8_t*>(&avail_be)) ==
            X_STATUS_SUCCESS);
    if (xe::byte_swap<uint32_t>(avail_be) != 0u) break;
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }
  CHECK(xe::byte_swap<uint32_t>(avail_be) == sizeof(payload));
}

TEST_CASE("XSocket TCP loopback Connect, Accept, and GetPeerName",
          "[kernel][xsocket]") {
  auto srv = make_object<XSocket>(nullptr);
  auto cli = make_object<XSocket>(nullptr);
  REQUIRE(srv->Initialize(kGuestAfInet, kGuestSockStream,
                          XSocket::Protocol::XE_IPPROTO_TCP) ==
          X_STATUS_SUCCESS);
  REQUIRE(cli->Initialize(kGuestAfInet, kGuestSockStream,
                          XSocket::Protocol::XE_IPPROTO_TCP) ==
          X_STATUS_SUCCESS);

  uint32_t one_be = xe::byte_swap<uint32_t>(1);
  REQUIRE(srv->IOControl(kGuestFionbio, reinterpret_cast<uint8_t*>(&one_be)) ==
          X_STATUS_SUCCESS);
  REQUIRE(cli->IOControl(kGuestFionbio, reinterpret_cast<uint8_t*>(&one_be)) ==
          X_STATUS_SUCCESS);

  N_XSOCKADDR_IN bind_addr = {};
  bind_addr.sin_family = uint16_t(kGuestAfInet);
  bind_addr.sin_port = uint16_t(0);
  bind_addr.sin_addr = kLoopbackBe;
  REQUIRE(srv->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);
  REQUIRE(srv->Listen(4) == X_STATUS_SUCCESS);

  XSOCKADDR_IN srv_guest = {};
  int srv_len = sizeof(srv_guest);
  REQUIRE(srv->GetSockName(reinterpret_cast<uint8_t*>(&srv_guest), &srv_len) ==
          X_STATUS_SUCCESS);
  const uint16_t srv_port = uint16_t(srv_guest.sin_port);
  REQUIRE(srv_port != 0);

  N_XSOCKADDR dst = {};
  dst.address_family = uint16_t(kGuestAfInet);
  dst.sa_data[0] = char(srv_port >> 8);
  dst.sa_data[1] = char(srv_port & 0xFF);
  dst.sa_data[2] = char(0x7F);
  dst.sa_data[3] = 0;
  dst.sa_data[4] = 0;
  dst.sa_data[5] = 1;
  X_STATUS conn_status = cli->Connect(&dst, sizeof(dst));
  if (XFAILED(conn_status)) {
    // Non-blocking connect must translate POSIX EINPROGRESS to WSAEWOULDBLOCK.
    CHECK(cli->last_wsa_error() == uint32_t(X_WSAError::X_WSAEWOULDBLOCK));
  }

  object_ref<XSocket> acc;
  N_XSOCKADDR acc_addr = {};
  int acc_len = sizeof(acc_addr);
  for (int i = 0; i < 100 && !acc; ++i) {
    acc = srv->Accept(&acc_addr, &acc_len);
    if (!acc) std::this_thread::sleep_for(std::chrono::milliseconds(2));
  }
  REQUIRE(acc != nullptr);

  XSOCKADDR_IN cli_peer = {};
  int cli_peer_len = sizeof(cli_peer);
  REQUIRE(cli->GetPeerName(reinterpret_cast<uint8_t*>(&cli_peer),
                           &cli_peer_len) == X_STATUS_SUCCESS);
  CHECK(cli_peer_len == int(sizeof(XSOCKADDR_IN)));
  CHECK(uint16_t(cli_peer.sin_family) == uint16_t(kGuestAfInet));
  CHECK(uint16_t(cli_peer.sin_port) == srv_port);
  CHECK(uint32_t(cli_peer.sin_addr) == kLoopbackBe);

  XSOCKADDR_IN acc_peer = {};
  int acc_peer_len = sizeof(acc_peer);
  REQUIRE(acc->GetPeerName(reinterpret_cast<uint8_t*>(&acc_peer),
                           &acc_peer_len) == X_STATUS_SUCCESS);
  CHECK(uint16_t(acc_peer.sin_family) == uint16_t(kGuestAfInet));
  CHECK(uint32_t(acc_peer.sin_addr) == kLoopbackBe);
  CHECK(uint16_t(acc_peer.sin_port) != 0);
}

TEST_CASE("XSocket TCP recv reports WSAEWOULDBLOCK, then 0 at the end",
          "[kernel][xsocket]") {
  auto srv = make_object<XSocket>(nullptr);
  auto cli = make_object<XSocket>(nullptr);
  REQUIRE(srv->Initialize(kGuestAfInet, kGuestSockStream,
                          XSocket::Protocol::XE_IPPROTO_TCP) ==
          X_STATUS_SUCCESS);
  REQUIRE(cli->Initialize(kGuestAfInet, kGuestSockStream,
                          XSocket::Protocol::XE_IPPROTO_TCP) ==
          X_STATUS_SUCCESS);
  N_XSOCKADDR_IN bind_addr = {};
  bind_addr.sin_family = uint16_t(kGuestAfInet);
  bind_addr.sin_port = uint16_t(0);
  bind_addr.sin_addr = kLoopbackBe;
  REQUIRE(srv->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);
  REQUIRE(srv->Listen(4) == X_STATUS_SUCCESS);
  XSOCKADDR_IN srv_guest = {};
  int srv_len = sizeof(srv_guest);
  REQUIRE(srv->GetSockName(reinterpret_cast<uint8_t*>(&srv_guest), &srv_len) ==
          X_STATUS_SUCCESS);
  const uint16_t srv_port = uint16_t(srv_guest.sin_port);
  N_XSOCKADDR dst = {};
  dst.address_family = uint16_t(kGuestAfInet);
  dst.sa_data[0] = char(srv_port >> 8);
  dst.sa_data[1] = char(srv_port & 0xFF);
  dst.sa_data[2] = char(0x7F);
  dst.sa_data[5] = 1;
  REQUIRE(cli->Connect(&dst, sizeof(dst)) == X_STATUS_SUCCESS);
  N_XSOCKADDR acc_addr = {};
  int acc_len = sizeof(acc_addr);
  object_ref<XSocket> acc = srv->Accept(&acc_addr, &acc_len);
  REQUIRE(acc != nullptr);

  // Non-blocking, nothing sent yet: SOCKET_ERROR with WSAEWOULDBLOCK (the
  // stale error of the previous call before --xnet_stream_wsa_errors).
  uint32_t one_be = xe::byte_swap<uint32_t>(1);
  REQUIRE(acc->IOControl(kGuestFionbio, reinterpret_cast<uint8_t*>(&one_be)) ==
          X_STATUS_SUCCESS);
  uint8_t buf[64] = {};
  CHECK(acc->Recv(buf, sizeof(buf), 0) == -1);
  CHECK(acc->last_wsa_error() == uint32_t(X_WSAError::X_WSAEWOULDBLOCK));

  const uint8_t hello[4] = {1, 2, 3, 4};
  REQUIRE(cli->Send(hello, sizeof(hello), 0) == int(sizeof(hello)));
  int got = -1;
  for (int i = 0; i < 100 && got < 0; ++i) {
    got = acc->Recv(buf, sizeof(buf), 0);
    if (got < 0) std::this_thread::sleep_for(std::chrono::milliseconds(2));
  }
  CHECK(got == int(sizeof(hello)));

  // The peer closes: recv returns 0 (end of stream), not an error.
  REQUIRE(cli->Close() == X_STATUS_SUCCESS);
  int end = -1;
  for (int i = 0; i < 100 && end < 0; ++i) {
    end = acc->Recv(buf, sizeof(buf), 0);
    if (end < 0) std::this_thread::sleep_for(std::chrono::milliseconds(2));
  }
  CHECK(end == 0);
}

TEST_CASE("XSocket overlapped recvfrom completes on arrival and cancels cleanly",
          "[kernel][xsocket]") {
  auto rx = make_object<XSocket>(nullptr);
  auto tx = make_object<XSocket>(nullptr);
  REQUIRE(rx->Initialize(kGuestAfInet, kGuestSockDgram,
                         XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  REQUIRE(tx->Initialize(kGuestAfInet, kGuestSockDgram,
                         XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);

  N_XSOCKADDR_IN bind_addr = {};
  bind_addr.sin_family = uint16_t(kGuestAfInet);
  bind_addr.sin_port = uint16_t(0);
  bind_addr.sin_addr = kLoopbackBe;
  REQUIRE(rx->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);

  XSOCKADDR_IN rx_guest = {};
  int rx_len = sizeof(rx_guest);
  REQUIRE(rx->GetSockName(reinterpret_cast<uint8_t*>(&rx_guest), &rx_len) ==
          X_STATUS_SUCCESS);
  const uint16_t rx_port = uint16_t(rx_guest.sin_port);
  REQUIRE(rx_port != 0);

  constexpr uint32_t kFakeOv = 0x82001000u;
  REQUIRE(rx->StartOverlappedRecvFrom(kFakeOv, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  CHECK(rx->last_wsa_error() == uint32_t(X_WSAError::X_WSA_IO_PENDING));

  uint32_t xfer = 0xDEADu;
  uint32_t flags = 0xDEADu;
  uint32_t err = 0;
  CHECK_FALSE(rx->GetOverlappedResult(kFakeOv, &xfer, false, &flags, &err));
  CHECK(err == uint32_t(X_WSAError::X_WSA_IO_INCOMPLETE));

  uint8_t msg[9] = {'O', 'V', '_', 'P', 'A', 'Y', 'L', 'O', 'D'};
  N_XSOCKADDR_IN dst = {};
  dst.sin_family = uint16_t(kGuestAfInet);
  dst.sin_port = rx_port;
  dst.sin_addr = kLoopbackBe;
  REQUIRE(tx->SendTo(msg, sizeof(msg), 0, &dst, sizeof(dst)) ==
          int(sizeof(msg)));

  REQUIRE(rx->GetOverlappedResult(kFakeOv, &xfer, true, &flags, &err));
  CHECK(err == 0u);
  CHECK(xfer == sizeof(msg));
  CHECK(flags == 0u);

  // Starting a second overlapped recv with no sender and canceling it must
  // report WSAECANCELLED (0x2777).
  REQUIRE(rx->StartOverlappedRecvFrom(kFakeOv, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  REQUIRE(rx->CancelOverlappedIO() == X_STATUS_SUCCESS);
  CHECK_FALSE(rx->GetOverlappedResult(kFakeOv, &xfer, false, &flags, &err));
  CHECK(err == uint32_t(X_WSAError::X_WSAECANCELLED));
}

TEST_CASE("XSocket overlapped recvfroms posted together complete in order",
          "[kernel][xsocket]") {
  auto rx = make_object<XSocket>(nullptr);
  auto tx = make_object<XSocket>(nullptr);
  REQUIRE(rx->Initialize(kGuestAfInet, kGuestSockDgram,
                         XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  REQUIRE(tx->Initialize(kGuestAfInet, kGuestSockDgram,
                         XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  N_XSOCKADDR_IN bind_addr = {};
  bind_addr.sin_family = uint16_t(kGuestAfInet);
  bind_addr.sin_port = uint16_t(0);
  bind_addr.sin_addr = kLoopbackBe;
  REQUIRE(rx->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);
  XSOCKADDR_IN rx_guest = {};
  int rx_len = sizeof(rx_guest);
  REQUIRE(rx->GetSockName(reinterpret_cast<uint8_t*>(&rx_guest), &rx_len) ==
          X_STATUS_SUCCESS);
  N_XSOCKADDR_IN dst = {};
  dst.sin_family = uint16_t(kGuestAfInet);
  dst.sin_port = uint16_t(rx_guest.sin_port);
  dst.sin_addr = kLoopbackBe;

  // Forza Motorsport 2 keeps two receives posted on one socket.
  constexpr uint32_t kOvA = 0x82002000u;
  constexpr uint32_t kOvB = 0x82002040u;
  REQUIRE(rx->StartOverlappedRecvFrom(kOvA, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  REQUIRE(rx->StartOverlappedRecvFrom(kOvB, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  uint32_t xfer = 0, flags = 0, err = 0;
  CHECK_FALSE(rx->GetOverlappedResult(kOvA, &xfer, false, &flags, &err));
  CHECK(err == uint32_t(X_WSAError::X_WSA_IO_INCOMPLETE));
  CHECK_FALSE(rx->GetOverlappedResult(kOvB, &xfer, false, &flags, &err));
  CHECK(err == uint32_t(X_WSAError::X_WSA_IO_INCOMPLETE));

  uint8_t first[3] = {'O', 'N', 'E'};
  uint8_t second[5] = {'T', 'W', 'O', '!', '!'};
  REQUIRE(tx->SendTo(first, sizeof(first), 0, &dst, sizeof(dst)) ==
          int(sizeof(first)));
  REQUIRE(rx->GetOverlappedResult(kOvA, &xfer, true, &flags, &err));
  CHECK(xfer == sizeof(first));
  // The second is still waiting for its own datagram.
  CHECK_FALSE(rx->GetOverlappedResult(kOvB, &xfer, false, &flags, &err));
  CHECK(err == uint32_t(X_WSAError::X_WSA_IO_INCOMPLETE));
  REQUIRE(tx->SendTo(second, sizeof(second), 0, &dst, sizeof(dst)) ==
          int(sizeof(second)));
  REQUIRE(rx->GetOverlappedResult(kOvB, &xfer, true, &flags, &err));
  CHECK(xfer == sizeof(second));
  // A finished result stays readable.
  REQUIRE(rx->GetOverlappedResult(kOvA, &xfer, false, &flags, &err));
  CHECK(xfer == sizeof(first));

  // Cancelling fails every receive still pending.
  REQUIRE(rx->StartOverlappedRecvFrom(kOvA, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  REQUIRE(rx->StartOverlappedRecvFrom(kOvB, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  REQUIRE(rx->CancelOverlappedIO() == X_STATUS_SUCCESS);
  CHECK_FALSE(rx->GetOverlappedResult(kOvA, &xfer, false, &flags, &err));
  CHECK(err == uint32_t(X_WSAError::X_WSAECANCELLED));
  CHECK_FALSE(rx->GetOverlappedResult(kOvB, &xfer, false, &flags, &err));
  CHECK(err == uint32_t(X_WSAError::X_WSAECANCELLED));
  // An OVERLAPPED never posted is unknown.
  CHECK_FALSE(rx->GetOverlappedResult(0x82003000u, &xfer, false, &flags, &err));
  CHECK(err == uint32_t(X_WSAError::X_WSAEINVAL));

  // Forza Motorsport 2 re-posts a receive before reading it: a datagram
  // that completed it in the meantime is not lost, the new post gets it.
  REQUIRE(rx->StartOverlappedRecvFrom(kOvA, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  REQUIRE(tx->SendTo(second, sizeof(second), 0, &dst, sizeof(dst)) ==
          int(sizeof(second)));
  for (int i = 0; i < 200; ++i) {  // the worker completes it (no event here)
    uint32_t e = 0;
    rx->GetOverlappedResult(kOvB, &xfer, false, &flags, &e);  // not A
    std::this_thread::sleep_for(std::chrono::milliseconds(5));
  }
  REQUIRE(rx->StartOverlappedRecvFrom(kOvA, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  REQUIRE(rx->GetOverlappedResult(kOvA, &xfer, false, &flags, &err));
  CHECK(xfer == sizeof(second));
  // Read now: posting it again waits for a new datagram.
  REQUIRE(rx->StartOverlappedRecvFrom(kOvA, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  CHECK_FALSE(rx->GetOverlappedResult(kOvA, &xfer, false, &flags, &err));
  CHECK(err == uint32_t(X_WSAError::X_WSA_IO_INCOMPLETE));
  REQUIRE(rx->CancelOverlappedIO() == X_STATUS_SUCCESS);
}

TEST_CASE("XSocket VDP to a plain LAN address drops the length prefix",
          "[kernel][xsocket]") {
  // Call of Duty 4's "infoResponse": length 0x0143, then the game data.
  uint8_t info[0x145] = {0x01, 0x43, 0xFF, 0xFF, 0xFF, 0xFF};
  CHECK(XSocket::VdpGoesPlain(0xC0A80069u, info, sizeof(info)));  // LAN IP
  // A System Link peer (secure 0.x.y.z), loopback and broadcasts keep it.
  CHECK_FALSE(XSocket::VdpGoesPlain(0x00A80069u, info, sizeof(info)));
  CHECK_FALSE(XSocket::VdpGoesPlain(0x7F000001u, info, sizeof(info)));
  CHECK_FALSE(XSocket::VdpGoesPlain(0xFFFFFFFFu, info, sizeof(info)));
  CHECK_FALSE(XSocket::VdpGoesPlain(0xC0A800FFu, info, sizeof(info)));
  // Not a VDP frame (length past the end): sent as written.
  uint8_t odd[4] = {0x10, 0x00, 'a', 'b'};
  CHECK_FALSE(XSocket::VdpGoesPlain(0xC0A80069u, odd, sizeof(odd)));
  CHECK_FALSE(XSocket::VdpGoesPlain(0xC0A80069u, odd, 1));
}

#ifndef XE_PLATFORM_WIN32
TEST_CASE("XSocket same-Mac copies bind their own ports and name each other",
          "[kernel][xsocket]") {
  // This process plays copy 2; a plain socket on copy 1's port stands in for
  // the other copy.
  TitleIsolationOff untagged;
  struct InstanceGuard {
    uint32_t saved = cvars::xnet_local_instance;
    ~InstanceGuard() { cvars::xnet_local_instance = saved; }
  } guard;
  cvars::xnet_local_instance = 2;
  constexpr uint16_t kGuestPort = 1017;   // privileged: moved up by 10000
  constexpr uint16_t kCopy1Port = 11017;  // copy 1: the usual host port
  constexpr uint16_t kCopy2Port = 11117;  // copy 2: 100 above
  constexpr uint32_t kCopy1Alias = 0x7F005801u;  // 127.0.88.1

  auto sock = make_object<XSocket>(nullptr);
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  N_XSOCKADDR_IN bind_addr = {};
  bind_addr.sin_family = uint16_t(kGuestAfInet);
  bind_addr.sin_port = kGuestPort;
  bind_addr.sin_addr = 0u;
  REQUIRE(sock->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);
  CHECK(sock->bound_port() == kCopy2Port);
  XSOCKADDR_IN name = {};
  int name_len = sizeof(name);
  REQUIRE(sock->GetSockName(reinterpret_cast<uint8_t*>(&name), &name_len) ==
          X_STATUS_SUCCESS);
  CHECK(uint16_t(name.sin_port) == kGuestPort);

  const int peer = socket(AF_INET, SOCK_DGRAM, 0);
  REQUIRE(peer >= 0);
  sockaddr_in peer_addr = {};
#if XE_PLATFORM_MAC
  peer_addr.sin_len = sizeof(peer_addr);
#endif
  peer_addr.sin_family = AF_INET;
  peer_addr.sin_port = htons(kCopy1Port);
  peer_addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  REQUIRE(bind(peer, reinterpret_cast<sockaddr*>(&peer_addr),
               sizeof(peer_addr)) == 0);
  timeval tv = {1, 0};
  setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

  // Copy 2 -> copy 1's alias lands on copy 1's port, from copy 2's.
  N_XSOCKADDR_IN to = {};
  to.sin_family = uint16_t(kGuestAfInet);
  to.sin_port = kGuestPort;
  to.sin_addr = kCopy1Alias;
  uint8_t out[3] = {'o', 'n', 'e'};
  REQUIRE(sock->SendTo(out, sizeof(out), 0, &to, sizeof(to)) == 3);
  char in[16] = {};
  sockaddr_in from = {};
  socklen_t from_len = sizeof(from);
  REQUIRE(recvfrom(peer, in, sizeof(in), 0, reinterpret_cast<sockaddr*>(&from),
                   &from_len) == 3);
  CHECK(ntohs(from.sin_port) == kCopy2Port);

  // Copy 1 -> copy 2: the guest sees copy 1's alias and the guest port.
  sockaddr_in dst = peer_addr;
  dst.sin_port = htons(kCopy2Port);
  REQUIRE(sendto(peer, "two", 3, 0, reinterpret_cast<sockaddr*>(&dst),
                 sizeof(dst)) == 3);
  uint8_t rx[16] = {};
  N_XSOCKADDR_IN rx_from = {};
  uint32_t rx_from_len = sizeof(rx_from);
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), 0, &rx_from, &rx_from_len) == 3);
  CHECK(uint32_t(rx_from.sin_addr) == kCopy1Alias);
  CHECK(uint16_t(rx_from.sin_port) == kGuestPort);
  close(peer);
}

TEST_CASE("XSocket same-Mac copies tell each other's random ports apart",
          "[kernel][xsocket]") {
  // Gears of War's client binds its VDP socket to port 0. This process plays
  // copy 2; a plain socket in copy 1's ephemeral range stands in for copy 1.
  TitleIsolationOff untagged;
  struct InstanceGuard {
    uint32_t saved = cvars::xnet_local_instance;
    ~InstanceGuard() { cvars::xnet_local_instance = saved; }
  } guard;
  cvars::xnet_local_instance = 2;
  constexpr uint32_t kCopy1Alias = 0x7F005801u;  // 127.0.88.1
  const uint16_t copy2_first =
      xam::kXNetLocalEphemeralBase + xam::kXNetLocalEphemeralSpan;

  auto sock = make_object<XSocket>(nullptr);
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  N_XSOCKADDR_IN bind_addr = {};
  bind_addr.sin_family = uint16_t(kGuestAfInet);
  bind_addr.sin_port = uint16_t(0);
  bind_addr.sin_addr = 0u;
  REQUIRE(sock->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);
  const uint16_t own_port = sock->bound_port();
  CHECK(own_port >= copy2_first);
  CHECK(own_port < copy2_first + xam::kXNetLocalEphemeralSpan);

  const int peer = socket(AF_INET, SOCK_DGRAM, 0);
  REQUIRE(peer >= 0);
  sockaddr_in peer_addr = {};
#if XE_PLATFORM_MAC
  peer_addr.sin_len = sizeof(peer_addr);
#endif
  peer_addr.sin_family = AF_INET;
  peer_addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  uint16_t peer_port = 0;
  for (uint16_t i = 0; i < xam::kXNetLocalEphemeralSpan && !peer_port; ++i) {
    peer_addr.sin_port = htons(uint16_t(xam::kXNetLocalEphemeralBase + i));
    if (bind(peer, reinterpret_cast<sockaddr*>(&peer_addr),
             sizeof(peer_addr)) == 0) {
      peer_port = uint16_t(xam::kXNetLocalEphemeralBase + i);
    }
  }
  REQUIRE(peer_port != 0);
  timeval tv = {1, 0};
  setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

  // Copy 1's random port -> copy 2: the guest sees copy 1, at that port.
  sockaddr_in dst = peer_addr;
  dst.sin_port = htons(own_port);
  REQUIRE(sendto(peer, "one", 3, 0, reinterpret_cast<sockaddr*>(&dst),
                 sizeof(dst)) == 3);
  uint8_t rx[16] = {};
  N_XSOCKADDR_IN rx_from = {};
  uint32_t rx_from_len = sizeof(rx_from);
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), 0, &rx_from, &rx_from_len) == 3);
  CHECK(uint32_t(rx_from.sin_addr) == kCopy1Alias);
  CHECK(uint16_t(rx_from.sin_port) == peer_port);

  // The reply to that address and port reaches copy 1's socket unchanged.
  uint8_t out[3] = {'t', 'w', 'o'};
  REQUIRE(sock->SendTo(out, sizeof(out), 0, &rx_from, sizeof(rx_from)) == 3);
  char in[16] = {};
  sockaddr_in from = {};
  socklen_t from_len = sizeof(from);
  REQUIRE(recvfrom(peer, in, sizeof(in), 0, reinterpret_cast<sockaddr*>(&from),
                   &from_len) == 3);
  CHECK(ntohs(from.sin_port) == own_port);
  close(peer);

  // From the random port to copy 1's well-known port (guest 1017, host
  // 11017): the reply from that port names copy 1 and guest port 1017,
  // although this copy never bound 1017 itself.
  const int host = socket(AF_INET, SOCK_DGRAM, 0);
  REQUIRE(host >= 0);
  sockaddr_in host_addr = peer_addr;
  host_addr.sin_port = htons(11017);
  REQUIRE(bind(host, reinterpret_cast<sockaddr*>(&host_addr),
               sizeof(host_addr)) == 0);
  setsockopt(host, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  N_XSOCKADDR_IN to = {};
  to.sin_family = uint16_t(kGuestAfInet);
  to.sin_port = uint16_t(1017);
  to.sin_addr = kCopy1Alias;
  REQUIRE(sock->SendTo(out, sizeof(out), 0, &to, sizeof(to)) == 3);
  from_len = sizeof(from);
  REQUIRE(recvfrom(host, in, sizeof(in), 0, reinterpret_cast<sockaddr*>(&from),
                   &from_len) == 3);
  CHECK(ntohs(from.sin_port) == own_port);
  REQUIRE(sendto(host, "ack", 3, 0, reinterpret_cast<sockaddr*>(&from),
                 sizeof(from)) == 3);
  std::memset(&rx_from, 0, sizeof(rx_from));
  rx_from_len = sizeof(rx_from);
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), 0, &rx_from, &rx_from_len) == 3);
  CHECK(uint32_t(rx_from.sin_addr) == kCopy1Alias);
  CHECK(uint16_t(rx_from.sin_port) == 1017);
  close(host);
}
#endif

TEST_CASE("XSocket SO_REUSEADDR follows the Xbox 360 re-enable rule",
          "[kernel][xsocket]") {
  // Measured on a console (tools/xamgen/corpus/xnet_sockopt_rules.py).
  auto sock = make_object<XSocket>(nullptr);
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  uint32_t on_be = xe::byte_swap<uint32_t>(1);
  uint32_t off_be = 0;
  uint8_t on1 = 1;

  SECTION("on, then on again: WSAEINVAL; the option stays on") {
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoReuseAddr, &on1, 1) ==
            X_STATUS_SUCCESS);
    CHECK(sock->SetOption(kGuestSolSocket, kGuestSoReuseAddr, &on_be, 4) ==
          X_STATUS_UNSUCCESSFUL);
    CHECK(sock->last_wsa_error() == uint32_t(X_WSAError::X_WSAEINVAL));
    uint32_t out = 0xCDCDCDCDu;
    uint32_t out_len = sizeof(out);
    REQUIRE(sock->GetOption(kGuestSolSocket, kGuestSoReuseAddr, &out,
                            &out_len) == X_STATUS_SUCCESS);
    CHECK(xe::byte_swap(out) == 1u);
  }

  SECTION("on, off, on: all succeed") {
    CHECK(sock->SetOption(kGuestSolSocket, kGuestSoReuseAddr, &on_be, 4) ==
          X_STATUS_SUCCESS);
    CHECK(sock->SetOption(kGuestSolSocket, kGuestSoReuseAddr, &off_be, 4) ==
          X_STATUS_SUCCESS);
    CHECK(sock->SetOption(kGuestSolSocket, kGuestSoReuseAddr, &on_be, 4) ==
          X_STATUS_SUCCESS);
  }

  SECTION("macXenos' own reuse on a System Link bind is not the title's") {
    // Bind turns the host option on for a broadcast socket; the title's
    // first SO_REUSEADDR after that still succeeds.
    REQUIRE(sock->SetOption(kGuestSolSocket, kGuestSoBroadcast, &on_be, 4) ==
            X_STATUS_SUCCESS);
    N_XSOCKADDR_IN bind_addr = {};
    bind_addr.sin_family = uint16_t(kGuestAfInet);
    bind_addr.sin_port = uint16_t(0);
    bind_addr.sin_addr = 0u;
    REQUIRE(sock->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);
    CHECK(sock->SetOption(kGuestSolSocket, kGuestSoReuseAddr, &on_be, 4) ==
          X_STATUS_SUCCESS);
  }

  SECTION("rollback: --xnet_console_reuseaddr_rules=false") {
    struct Guard {
      bool saved = cvars::xnet_console_reuseaddr_rules;
      ~Guard() { cvars::xnet_console_reuseaddr_rules = saved; }
    } guard;
    cvars::xnet_console_reuseaddr_rules = false;
    CHECK(sock->SetOption(kGuestSolSocket, kGuestSoReuseAddr, &on_be, 4) ==
          X_STATUS_SUCCESS);
    CHECK(sock->SetOption(kGuestSolSocket, kGuestSoReuseAddr, &on_be, 4) ==
          X_STATUS_SUCCESS);
  }
}

TEST_CASE("XSocket own broadcasts: which datagrams are the socket's own",
          "[kernel][xsocket]") {
  const std::vector<uint32_t> local = {0x7F000001u, 0xC0A800F9u,
                                       0xC0A80014u};
  // Looped back by macOS: from this Mac, this socket's port, to a broadcast.
  CHECK(XSocketIsOwnBroadcast(0xC0A800F9u, 11001, 11001, true, local));
  CHECK(XSocketIsOwnBroadcast(0xC0A80014u, 11001, 11001, true, local));
  CHECK(XSocketIsOwnBroadcast(0x7F000001u, 11001, 11001, true, local));
  // Another Mac broadcasting from the same port number.
  CHECK_FALSE(XSocketIsOwnBroadcast(0xC0A80050u, 11001, 11001, true, local));
  // Another copy on this Mac (--xnet_local_instance=2 sends from 11101).
  CHECK_FALSE(XSocketIsOwnBroadcast(0xC0A800F9u, 11101, 11001, true, local));
  // Not sent to a broadcast address (a unicast reply, loopback included).
  CHECK_FALSE(XSocketIsOwnBroadcast(0x7F000001u, 11001, 11001, false, local));
  // A socket without a port yet has no own datagrams.
  CHECK_FALSE(XSocketIsOwnBroadcast(0x7F000001u, 0, 0, true, local));
}

#ifndef XE_PLATFORM_WIN32
TEST_CASE("XSocket own-broadcast filter keeps other datagrams",
          "[kernel][xsocket]") {
  auto sock = make_object<XSocket>(nullptr);
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  N_XSOCKADDR_IN bind_addr = {};
  bind_addr.sin_family = uint16_t(kGuestAfInet);
  bind_addr.sin_port = uint16_t(0);
  bind_addr.sin_addr = kLoopbackBe;
  REQUIRE(sock->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);
  XSOCKADDR_IN name = {};
  int name_len = sizeof(name);
  REQUIRE(sock->GetSockName(reinterpret_cast<uint8_t*>(&name), &name_len) ==
          X_STATUS_SUCCESS);
  const uint16_t port = uint16_t(name.sin_port);
  REQUIRE(port != 0);
  uint32_t nonblocking_be = xe::byte_swap<uint32_t>(1);
  REQUIRE(sock->IOControl(kGuestFionbio,
                          reinterpret_cast<uint8_t*>(&nonblocking_be)) ==
          X_STATUS_SUCCESS);

  // Empty queue: nothing to keep.
  CHECK_FALSE(sock->DiscardUndeliverable());
  {
    // Rollback (and no title isolation): the filter never looks (the queue
    // counts as readable).
    TitleIsolationOff untagged;
    struct Guard {
      bool saved = cvars::xnet_drop_own_broadcasts;
      ~Guard() { cvars::xnet_drop_own_broadcasts = saved; }
    } guard;
    cvars::xnet_drop_own_broadcasts = false;
    CHECK(sock->DiscardUndeliverable());
  }

  // Its own unicast to itself on loopback is not a broadcast: delivered.
  N_XSOCKADDR_IN self = {};
  self.sin_family = uint16_t(kGuestAfInet);
  self.sin_port = port;
  self.sin_addr = kLoopbackBe;
  uint8_t out[4] = {'s', 'e', 'l', 'f'};
  REQUIRE(sock->SendTo(out, sizeof(out), 0, &self, sizeof(self)) == 4);
  // A datagram from another socket (another copy) on loopback: delivered.
  const int other = socket(AF_INET, SOCK_DGRAM, 0);
  REQUIRE(other >= 0);
  sockaddr_in dst = {};
#if XE_PLATFORM_MAC
  dst.sin_len = sizeof(dst);
#endif
  dst.sin_family = AF_INET;
  dst.sin_port = htons(port);
  dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  const auto peer_datagram =
      TaggedDatagram("peer", xam::XNetGameTagTitle(), 0x5EED0001u, 1);
  REQUIRE(sendto(other, peer_datagram.data(), peer_datagram.size(), 0,
                 reinterpret_cast<sockaddr*>(&dst),
                 sizeof(dst)) == int(peer_datagram.size()));
  usleep(20000);

  CHECK(sock->DiscardUndeliverable());
  uint8_t rx[16] = {};
  N_XSOCKADDR_IN from = {};
  uint32_t from_len = sizeof(from);
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), 0, &from, &from_len) == 4);
  CHECK(std::memcmp(rx, "self", 4) == 0);
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), 0, &from, &from_len) == 4);
  CHECK(std::memcmp(rx, "peer", 4) == 0);
  CHECK(uint32_t(from.sin_addr) == kLoopbackBe);
  CHECK(sock->RecvFrom(rx, sizeof(rx), 0, &from, &from_len) == -1);
  close(other);
}

TEST_CASE("XSocket own-broadcast filter leaves posted receives to their worker",
          "[kernel][xsocket]") {
  auto sock = make_object<XSocket>(nullptr);
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  N_XSOCKADDR_IN bind_addr = {};
  bind_addr.sin_family = uint16_t(kGuestAfInet);
  bind_addr.sin_port = uint16_t(0);
  bind_addr.sin_addr = kLoopbackBe;
  REQUIRE(sock->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);
  XSOCKADDR_IN name = {};
  int name_len = sizeof(name);
  REQUIRE(sock->GetSockName(reinterpret_cast<uint8_t*>(&name), &name_len) ==
          X_STATUS_SUCCESS);
  const uint16_t port = uint16_t(name.sin_port);
  REQUIRE(port != 0);

  // Nothing posted, nothing queued: known empty.
  CHECK_FALSE(sock->DiscardUndeliverable());
  // A posted overlapped receive: its worker reads the socket (and drops own
  // broadcasts itself), so select/FIONREAD's filter must not take anything.
  constexpr uint32_t kOv = 0x82004000u;
  REQUIRE(sock->StartOverlappedRecvFrom(kOv, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  CHECK(sock->DiscardUndeliverable());

  const int other = socket(AF_INET, SOCK_DGRAM, 0);
  REQUIRE(other >= 0);
  sockaddr_in dst = {};
#if XE_PLATFORM_MAC
  dst.sin_len = sizeof(dst);
#endif
  dst.sin_family = AF_INET;
  dst.sin_port = htons(port);
  dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  const auto peer_datagram =
      TaggedDatagram("peer", xam::XNetGameTagTitle(), 0x5EED0002u, 1);
  REQUIRE(sendto(other, peer_datagram.data(), peer_datagram.size(), 0,
                 reinterpret_cast<sockaddr*>(&dst),
                 sizeof(dst)) == int(peer_datagram.size()));
  uint32_t xfer = 0, flags = 0, err = 0;
  REQUIRE(sock->GetOverlappedResult(kOv, &xfer, true, &flags, &err));
  CHECK(xfer == 4u);
  CHECK(err == 0u);

  // Cancelled, the worker has stopped: the filter looks again.
  REQUIRE(sock->StartOverlappedRecvFrom(kOv, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  REQUIRE(sock->CancelOverlappedIO() == X_STATUS_SUCCESS);
  CHECK_FALSE(sock->DiscardUndeliverable());
  close(other);
}
#endif

#ifndef XE_PLATFORM_WIN32
namespace {
// A non-blocking guest UDP socket bound to a loopback port; returns the port.
uint16_t BindLoopbackGuestSocket(XSocket* sock) {
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  N_XSOCKADDR_IN bind_addr = {};
  bind_addr.sin_family = uint16_t(kGuestAfInet);
  bind_addr.sin_port = uint16_t(0);
  bind_addr.sin_addr = kLoopbackBe;
  REQUIRE(sock->Bind(&bind_addr, sizeof(bind_addr)) == X_STATUS_SUCCESS);
  XSOCKADDR_IN name = {};
  int name_len = sizeof(name);
  REQUIRE(sock->GetSockName(reinterpret_cast<uint8_t*>(&name), &name_len) ==
          X_STATUS_SUCCESS);
  uint32_t nonblocking_be = xe::byte_swap<uint32_t>(1);
  REQUIRE(sock->IOControl(kGuestFionbio,
                          reinterpret_cast<uint8_t*>(&nonblocking_be)) ==
          X_STATUS_SUCCESS);
  return uint16_t(name.sin_port);
}

sockaddr_in LoopbackTo(uint16_t port) {
  sockaddr_in dst = {};
#if XE_PLATFORM_MAC
  dst.sin_len = sizeof(dst);
#endif
  dst.sin_family = AF_INET;
  dst.sin_port = htons(port);
  dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  return dst;
}

void SendRaw(int fd, const void* data, size_t len, uint16_t port) {
  const sockaddr_in dst = LoopbackTo(port);
  REQUIRE(sendto(fd, data, len, 0, reinterpret_cast<const sockaddr*>(&dst),
                 sizeof(dst)) == int(len));
}
}  // namespace

TEST_CASE("XSocket title isolation: a game hears only its own title",
          "[kernel][xsocket][xnet_isolation]") {
  REQUIRE(cvars::xnet_title_isolation);
  auto sock = make_object<XSocket>(nullptr);
  const uint16_t port = BindLoopbackGuestSocket(sock.get());
  const uint32_t own_title = xam::XNetGameTagTitle();
  const int other = socket(AF_INET, SOCK_DGRAM, 0);
  REQUIRE(other >= 0);

  // An older macXenos (no tag), another game (Halo Wars on Halo 3's port),
  // then this game.
  SendRaw(other, "old", 3, port);
  const auto halo_wars =
      TaggedDatagram("hw", own_title ^ 0x4D530808u, 0x5EED0010u, 1);
  SendRaw(other, halo_wars.data(), halo_wars.size(), port);
  const auto mine = TaggedDatagram("mine", own_title, 0x5EED0011u, 1);
  SendRaw(other, mine.data(), mine.size(), port);
  usleep(20000);

  // FIONREAD skips what the title will never get and counts the payload.
  uint32_t avail_be = 0;
  REQUIRE(sock->IOControl(kGuestFionread,
                          reinterpret_cast<uint8_t*>(&avail_be)) ==
          X_STATUS_SUCCESS);
  CHECK(xe::byte_swap<uint32_t>(avail_be) == 4u);
  uint8_t rx[16] = {};
  N_XSOCKADDR_IN from = {};
  uint32_t from_len = sizeof(from);
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), 0, &from, &from_len) == 4);
  CHECK(std::memcmp(rx, "mine", 4) == 0);
  CHECK(sock->RecvFrom(rx, sizeof(rx), 0, &from, &from_len) == -1);

  // recvfrom alone (no FIONREAD first) drops them the same way, and a short
  // buffer gets the start of the payload, never the tag.
  SendRaw(other, "old", 3, port);
  SendRaw(other, halo_wars.data(), halo_wars.size(), port);
  const auto mine_again = TaggedDatagram("mine", own_title, 0x5EED0011u, 2);
  SendRaw(other, mine_again.data(), mine_again.size(), port);
  usleep(20000);
  uint8_t small[2] = {};
  REQUIRE(sock->RecvFrom(small, sizeof(small), 0, &from, &from_len) == 2);
  CHECK(std::memcmp(small, "mi", 2) == 0);

  // What this copy sends carries its title's tag; the payload follows.
  N_XSOCKADDR_IN to = {};
  to.sin_family = uint16_t(kGuestAfInet);
  // (`other` has a port: its sends above bound it.)
  sockaddr_in other_addr = {};
  socklen_t other_len = sizeof(other_addr);
  REQUIRE(getsockname(other, reinterpret_cast<sockaddr*>(&other_addr),
                      &other_len) == 0);
  to.sin_port = ntohs(other_addr.sin_port);
  to.sin_addr = kLoopbackBe;
  uint8_t out[5] = {'h', 'e', 'l', 'l', 'o'};
  REQUIRE(sock->SendTo(out, sizeof(out), 0, &to, sizeof(to)) == 5);
  timeval tv = {1, 0};
  setsockopt(other, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  uint8_t wire[64] = {};
  const ssize_t n = recv(other, wire, sizeof(wire), 0);
  REQUIRE(n == ssize_t(xam::kXNetGameTagSize + sizeof(out)));
  xam::XNetGameTag tag;
  REQUIRE(xam::DecodeXNetGameTag(wire, size_t(n), &tag));
  CHECK(tag.title_id == own_title);
  CHECK(tag.sender == xam::XNetGameTagSender());
  CHECK(std::memcmp(wire + xam::kXNetGameTagSize, out, sizeof(out)) == 0);
  // Each datagram gets the next sequence number.
  REQUIRE(sock->SendTo(out, sizeof(out), 0, &to, sizeof(to)) == 5);
  REQUIRE(recv(other, wire, sizeof(wire), 0) == n);
  xam::XNetGameTag next;
  REQUIRE(xam::DecodeXNetGameTag(wire, size_t(n), &next));
  CHECK(next.sequence != tag.sequence);
  close(other);
}

TEST_CASE("XSocket title isolation: posted receives skip other games",
          "[kernel][xsocket][xnet_isolation]") {
  auto sock = make_object<XSocket>(nullptr);
  const uint16_t port = BindLoopbackGuestSocket(sock.get());
  const uint32_t own_title = xam::XNetGameTagTitle();
  const int other = socket(AF_INET, SOCK_DGRAM, 0);
  REQUIRE(other >= 0);
  constexpr uint32_t kOv = 0x82005000u;
  REQUIRE(sock->StartOverlappedRecvFrom(kOv, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  SendRaw(other, "old", 3, port);
  const auto pdz = TaggedDatagram("pdz", own_title + 1, 0x5EED0020u, 1);
  SendRaw(other, pdz.data(), pdz.size(), port);
  usleep(50000);
  uint32_t xfer = 0, flags = 0, err = 0;
  CHECK_FALSE(sock->GetOverlappedResult(kOv, &xfer, false, &flags, &err));
  CHECK(err == uint32_t(X_WSAError::X_WSA_IO_INCOMPLETE));
  const auto mine = TaggedDatagram("mine!", own_title, 0x5EED0021u, 1);
  SendRaw(other, mine.data(), mine.size(), port);
  REQUIRE(sock->GetOverlappedResult(kOv, &xfer, true, &flags, &err));
  CHECK(xfer == 5u);
  CHECK(err == 0u);
  REQUIRE(sock->CancelOverlappedIO() == X_STATUS_SUCCESS);
  close(other);
}

TEST_CASE("XSocket title isolation off: untagged, as networking v1",
          "[kernel][xsocket][xnet_isolation]") {
  TitleIsolationOff untagged;
  CHECK(xam::XNetAdvertisedProtocolVersion() == 1u);
  auto sock = make_object<XSocket>(nullptr);
  const uint16_t port = BindLoopbackGuestSocket(sock.get());
  const int other = socket(AF_INET, SOCK_DGRAM, 0);
  REQUIRE(other >= 0);
  SendRaw(other, "old", 3, port);
  usleep(20000);
  uint8_t rx[16] = {};
  N_XSOCKADDR_IN from = {};
  uint32_t from_len = sizeof(from);
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), 0, &from, &from_len) == 3);
  CHECK(std::memcmp(rx, "old", 3) == 0);
  close(other);
}
#endif

#ifndef XE_PLATFORM_WIN32
TEST_CASE("XSocket drops a second copy of the same game datagram",
          "[kernel][xsocket][xnet_duplicates]") {
  // A Mac on the LAN through Wi-Fi and Ethernet gets every broadcast once
  // per interface: same sender, same sequence.
  auto sock = make_object<XSocket>(nullptr);
  const uint16_t port = BindLoopbackGuestSocket(sock.get());
  const uint32_t own_title = xam::XNetGameTagTitle();
  const int other = socket(AF_INET, SOCK_DGRAM, 0);
  REQUIRE(other >= 0);
  const auto query = TaggedDatagram("query", own_title, 0x5EED0030u, 41);
  const auto next = TaggedDatagram("next", own_title, 0x5EED0030u, 42);
  const auto other_sender =
      TaggedDatagram("query", own_title, 0x5EED0031u, 41);
  SendRaw(other, query.data(), query.size(), port);
  SendRaw(other, query.data(), query.size(), port);  // the second interface
  SendRaw(other, other_sender.data(), other_sender.size(), port);
  SendRaw(other, next.data(), next.size(), port);
  usleep(20000);

  uint8_t rx[16] = {};
  N_XSOCKADDR_IN from = {};
  uint32_t from_len = sizeof(from);
  // A peek doesn't count: the read after it still gets the datagram.
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), MSG_PEEK, &from, &from_len) == 5);
  uint32_t avail_be = 0;
  REQUIRE(sock->IOControl(kGuestFionread,
                          reinterpret_cast<uint8_t*>(&avail_be)) ==
          X_STATUS_SUCCESS);
  CHECK(xe::byte_swap<uint32_t>(avail_be) == 5u);
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), 0, &from, &from_len) == 5);
  CHECK(std::memcmp(rx, "query", 5) == 0);
  // The copy is skipped; another sender's datagram with the same sequence
  // and the next one are not.
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), 0, &from, &from_len) == 5);
  CHECK(std::memcmp(rx, "query", 5) == 0);
  REQUIRE(sock->RecvFrom(rx, sizeof(rx), 0, &from, &from_len) == 4);
  CHECK(std::memcmp(rx, "next", 4) == 0);
  CHECK(sock->RecvFrom(rx, sizeof(rx), 0, &from, &from_len) == -1);

  // FIONREAD/select skip a copy at the head of the queue.
  SendRaw(other, next.data(), next.size(), port);
  usleep(20000);
  CHECK_FALSE(sock->DiscardUndeliverable());

  // Posted receives too.
  constexpr uint32_t kOv = 0x82006000u;
  REQUIRE(sock->StartOverlappedRecvFrom(kOv, 0, 0, 64, 0, 0) ==
          X_STATUS_PENDING);
  const auto third = TaggedDatagram("third", own_title, 0x5EED0030u, 43);
  SendRaw(other, next.data(), next.size(), port);
  SendRaw(other, third.data(), third.size(), port);
  uint32_t xfer = 0, flags = 0, err = 0;
  REQUIRE(sock->GetOverlappedResult(kOv, &xfer, true, &flags, &err));
  CHECK(xfer == 5u);
  REQUIRE(sock->CancelOverlappedIO() == X_STATUS_SUCCESS);
  close(other);
}
#endif

TEST_CASE("XSocket drops a send to a secure address nobody maps",
          "[kernel][xsocket]") {
  // A peer that just left: its 0.x.y.z address is no longer mapped. The send
  // is reported as sent and never goes out (it used to fail with
  // EHOSTUNREACH and start a Local Network check).
  auto sock = make_object<XSocket>(nullptr);
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);
  N_XSOCKADDR_IN to = {};
  to.sin_family = uint16_t(kGuestAfInet);
  to.sin_port = uint16_t(1001);
  to.sin_addr = 0x00A800F9u;  // 0.168.0.249
  REQUIRE_FALSE(xam::XNetResolveVirtualToHostIP(0x00A800F9u, nullptr));
  uint8_t out[6] = {'a', 'g', 'a', 'i', 'n', '?'};
  CHECK(sock->SendTo(out, sizeof(out), 0, &to, sizeof(to)) == 6);
}

TEST_CASE("XSocket overlapped status words follow the console",
          "[kernel][xsocket]") {
  // Forza Motorsport 2 polls Internal of its receive OVERLAPPEDs: pending
  // (0x103) from the post, then the result, with the count in InternalHigh.
  uint8_t ov[20];
  std::memset(ov, 0xCD, sizeof(ov));
  XSocket::EncodeOverlappedStatus(ov, XSocket::kStatusPending, 0, 0, true);
  CHECK(xe::load_and_swap<uint32_t>(ov + 0x0) == 0x103u);
  CHECK(xe::load_and_swap<uint32_t>(ov + 0x4) == 0u);
  CHECK(xe::load_and_swap<uint32_t>(ov + 0x8) == 0u);
  // hEvent and OffsetHigh are never touched.
  CHECK(xe::load_and_swap<uint32_t>(ov + 0xC) == 0xCDCDCDCDu);
  CHECK(xe::load_and_swap<uint32_t>(ov + 0x10) == 0xCDCDCDCDu);

  XSocket::EncodeOverlappedStatus(ov, XSocket::OverlappedInternalFor(0), 16, 0,
                                  true);
  CHECK(xe::load_and_swap<uint32_t>(ov + 0x0) == 0u);
  CHECK(xe::load_and_swap<uint32_t>(ov + 0x4) == 16u);

  // A cancelled receive: HRESULT_FROM_WIN32(WSAECANCELLED), count kept.
  XSocket::EncodeOverlappedStatus(
      ov,
      XSocket::OverlappedInternalFor(uint32_t(X_WSAError::X_WSAECANCELLED)), 0,
      0, false);
  CHECK(xe::load_and_swap<uint32_t>(ov + 0x0) == 0x80072777u);
  CHECK(xe::load_and_swap<uint32_t>(ov + 0x4) == 16u);
}

TEST_CASE("XSocket SO_SNDBUF and SO_RCVBUF follow console clamping rules",
          "[kernel][xsocket]") {
  // Measured on Xbox 360 (tools/xamgen/corpus/xnet_sockbuf.py):
  // defaults are 0x4000; SO_SNDBUF clamps to [1, 0xFC00] and SO_RCVBUF clamps
  // to [0, 0xFC00]. Forza Motorsport 2 sets SO_SNDBUF=0.
  auto sock = make_object<XSocket>(nullptr);
  REQUIRE(sock->Initialize(kGuestAfInet, kGuestSockDgram,
                           XSocket::Protocol::XE_IPPROTO_UDP) ==
          X_STATUS_SUCCESS);

  auto get_u32 = [&](uint32_t opt) {
    uint32_t val_be = 0xCDCDCDCDu;
    uint32_t len = sizeof(val_be);
    REQUIRE(sock->GetOption(kGuestSolSocket, opt, &val_be, &len) ==
            X_STATUS_SUCCESS);
    REQUIRE(len == 4);
    return xe::byte_swap<uint32_t>(val_be);
  };
  auto set_u32 = [&](uint32_t opt, uint32_t val) {
    uint32_t val_be = xe::byte_swap<uint32_t>(val);
    REQUIRE(sock->SetOption(kGuestSolSocket, opt, &val_be, sizeof(val_be)) ==
            X_STATUS_SUCCESS);
    CHECK(sock->last_wsa_error() == 0u);
  };

  CHECK(get_u32(kGuestSoSndBuf) == 0x4000u);
  CHECK(get_u32(kGuestSoRcvBuf) == 0x4000u);

  const struct {
    uint32_t input;
    uint32_t expected_snd;
    uint32_t expected_rcv;
  } cases[] = {
      {0u, 1u, 0u},
      {1u, 1u, 1u},
      {0xFFFFFFFFu, 1u, 0u},
      {0x80000000u, 1u, 0u},
      {4096u, 4096u, 4096u},
      {65536u, 0xFC00u, 0xFC00u},
      {0x100000u, 0xFC00u, 0xFC00u},
  };
  for (const auto& c : cases) {
    set_u32(kGuestSoSndBuf, c.input);
    CHECK(get_u32(kGuestSoSndBuf) == c.expected_snd);
    set_u32(kGuestSoRcvBuf, c.input);
    CHECK(get_u32(kGuestSoRcvBuf) == c.expected_rcv);
  }

  // Setting SO_SNDBUF=0 must still allow sending normal UDP datagrams on macOS.
  set_u32(kGuestSoSndBuf, 0u);
  N_XSOCKADDR_IN dst = {};
  dst.sin_family = uint16_t(kGuestAfInet);
  dst.sin_port = uint16_t(13499);
  dst.sin_addr = 0x7F000001u;
  uint8_t payload[64] = {};
  CHECK(sock->SendTo(payload, sizeof(payload), 0, &dst, sizeof(dst)) == 64);
}

}  // namespace test
}  // namespace kernel
}  // namespace xe
