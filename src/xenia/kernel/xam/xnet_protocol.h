/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_XAM_XNET_PROTOCOL_H_
#define XENIA_KERNEL_XAM_XNET_PROTOCOL_H_

#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

namespace xe {
namespace kernel {
namespace xam {

// The version of macXenos's own System Link networking: the datagrams
// macXenos itself puts on the wire between copies (the hello and the XQOS
// QoS request/response on the QoS port) and the rules both copies must agree
// on to address each other (same-Mac copies: port stride, MAC 02:(57+N):IPv4,
// guest addresses 127.0.88.N / 0.255.88.N, ephemeral port ranges; other Macs:
// 0.x.y.z from the IPv4 address, synthesized MAC 02:58:IPv4). Guest game
// packets are never touched and are not part of it.
//
// Separate from the app version. Bump it whenever one of those messages or
// rules changes, and record what an older peer does in
// docs/dev/system_link_protocol.md.
//
//   0: no version (builds before this constant; heard only through guest
//      traffic, or the unversioned hello of early 1.2 builds, 114985612).
//   1: the hello carries this version and the build name (this change).
constexpr uint32_t kXNetMacXenosProtocolVersion = 1;

// The version this copy advertises: kXNetMacXenosProtocolVersion, or the
// --xnet_protocol_version_override test value.
uint32_t XNetAdvertisedProtocolVersion();
// This copy's build, as the hello names it ("1.1+120 (abc12345)").
const std::string& XNetLocalBuildName();

// The hello (QoS port, XNetConnect): the XQOS frame header (unchanged since
// the QoS responder's first version), the sender's XNADDR, then from protocol
// version 1 an extension:
//
//   0   'XQOS'            4  frame version 1   5  type 2 (hello)
//   6   0 (2 bytes)       8  0 (4 bytes)       12 XNKID (8)
//   20  sender MAC (6)    26 sender XNADDR (36 bytes, as XNetGetTitleXnAddr)
//   --- 62: end of the early 1.2 hello; builds with it read only this much ---
//   62  'XMXV'            66 protocol version (u16, big-endian)
//   68  flags             69 build name length L (<= 48)
//   70  build name (L bytes UTF-8, no terminator)
constexpr size_t kXNetHelloXnAddrOffset = 26;
constexpr size_t kXNetHelloXnAddrSize = 36;
constexpr size_t kXNetLegacyHelloSize =
    kXNetHelloXnAddrOffset + kXNetHelloXnAddrSize;  // 62
constexpr size_t kXNetHelloExtensionHeaderSize = 8;
constexpr size_t kXNetHelloMaxBuildName = 48;
constexpr uint8_t kXNetHelloFrameVersion = 1;
constexpr uint8_t kXNetHelloType = 2;
// Hello flags (extension byte 68).
constexpr uint8_t kXNetHelloWantReply = 0x01;  // answer with your own hello
constexpr uint8_t kXNetHelloIsReply = 0x02;    // never answered

struct XNetHello {
  std::array<uint8_t, 8> xnkid = {};
  std::array<uint8_t, kXNetHelloXnAddrSize> xnaddr = {};
  // False: the unversioned early-1.2 hello (protocol_version is 0).
  bool versioned = false;
  uint32_t protocol_version = 0;
  uint8_t flags = 0;
  std::string build;
};

// versioned == false writes the 62-byte early-1.2 hello (what
// --xnet_protocol_version_override=0 sends).
std::vector<uint8_t> EncodeXNetHello(const XNetHello& hello);
// False if `data` is not a hello. A hello whose extension is missing or
// malformed decodes as unversioned (version 0).
bool DecodeXNetHello(const uint8_t* data, size_t length, XNetHello* out);

// What each copy knows about its peers' versions, keyed by the IN_ADDR the
// guest sees the peer as. Thread-safe.
//
// Rules: a peer's version is the one its hello carries; a peer whose hello has
// no version, or that sent none within kGrace of a session starting, is
// version 0. A peer whose version differs from ours gets one notice per
// (peer, version). Guest traffic is never blocked or changed.
class XNetPeerVersionTable {
 public:
  using Clock = std::chrono::steady_clock;
  static constexpr Clock::duration kGrace = std::chrono::seconds(3);
  // A hello that asked for a reply and got none by then is sent once more
  // (a lost datagram, or a peer whose QoS port opened a moment late), so one
  // drop does not make a current peer look like version 0.
  static constexpr Clock::duration kResend = std::chrono::milliseconds(1500);

  enum class Source {
    kNone,             // nothing heard yet
    kSilent,           // a session started, no hello within kGrace
    kUnversionedHello, // early 1.2 hello
    kVersionedHello,
  };

  struct Notice {
    uint32_t key = 0;
    std::string peer;  // "192.168.0.105" or "192.168.0.105 (copy 2)"
    uint32_t peer_version = 0;
    uint32_t our_version = 0;
    Source source = Source::kNone;
    std::string build;  // the peer's, empty before version 1
  };

  // A hello from `key`. Returns the notice to show, if this is the first time
  // this peer is seen at a version other than ours.
  std::optional<Notice> OnHello(uint32_t key, const std::string& peer,
                                const XNetHello& hello, uint32_t our_version,
                                Clock::time_point now);
  // The title started talking to `key` (its first XNetXnAddrToInAddr, its
  // first secure packet, XNetConnect, or looking up a peer it has only
  // received from). True when its version is unknown and no grace period runs
  // yet: the caller asks it for a hello (kXNetHelloWantReply).
  bool OnSession(uint32_t key, const std::string& peer, Clock::time_point now);
  // Peers still silent kResend after their session started: the caller asks
  // each once more (each key is returned once per grace period).
  std::vector<uint32_t> DueForResend(Clock::time_point now);
  // Peers whose grace period ended without a hello become version 0; returns
  // their notices (each once).
  std::vector<Notice> Expire(Clock::time_point now, uint32_t our_version);
  // Whether anything is known or pending about `key` (cheap per packet).
  bool Tracking(uint32_t key) const;
  // The peer's version once known (hello, or silent past kGrace).
  std::optional<uint32_t> Version(uint32_t key) const;
  Source SourceOf(uint32_t key) const;
  // XNetCleanup: forget versions and grace periods, keep which notices were
  // shown (still once per peer and version for the process).
  void Reset();

 private:
  struct Peer {
    std::string label;
    Source source = Source::kNone;
    uint32_t version = 0;
    std::string build;
    bool awaiting = false;
    bool resent = false;
    Clock::time_point resend_at = {};
    Clock::time_point deadline = {};
  };
  std::optional<Notice> NoticeIfNew(uint32_t key, const Peer& peer,
                                    uint32_t our_version);

  mutable std::mutex mutex_;
  std::map<uint32_t, Peer> peers_;
  // (key, version) pairs already noticed.
  std::map<uint32_t, std::vector<uint32_t>> noticed_;
};

// The log line and the notice for a version difference.
std::string XNetVersionLogLine(const XNetPeerVersionTable::Notice& notice);
std::string XNetVersionNoticeTitle();
std::string XNetVersionNoticeText(const XNetPeerVersionTable::Notice& notice);

}  // namespace xam
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_XAM_XNET_PROTOCOL_H_
