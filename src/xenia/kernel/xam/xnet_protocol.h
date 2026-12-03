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
#include <string_view>
#include <utility>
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
//   1: the hello carries this version and the build name.
//   2: every guest datagram carries a game tag (title ID, sender, sequence;
//      see XNetGameTag) and a copy hands a game only datagrams of its own
//      title; the hello and QoS requests name the title too. A v2 copy and
//      a v1 (or older) copy can't play together: each one's game datagrams
//      are garbage or dropped at the other (XNetVersionsCanPlay).
constexpr uint32_t kXNetMacXenosProtocolVersion = 2;
// The first version whose guest datagrams carry the game tag.
constexpr uint32_t kXNetFirstTaggedVersion = 2;

// Whether copies advertising these two versions can exchange game traffic:
// both tag their datagrams, or neither does.
inline bool XNetVersionsCanPlay(uint32_t a, uint32_t b) {
  return (a >= kXNetFirstTaggedVersion) == (b >= kXNetFirstTaggedVersion);
}

// The game tag (protocol v2) in front of every guest datagram one copy sends
// another (UDP and VDP; the title never sees it):
//
//   0  'X' 'G'       2  tag version (2)    3  flags (0)
//   4  title ID (u32, big-endian): the sender's running title
//   8  sender (u32, big-endian): random per process, never 0
//   12 sequence (u32, big-endian): per process, +1 per datagram sent
//
// A console encrypts its System Link traffic with the title's LAN key, so
// another title can't read it; macXenos sends the guest's payload in the
// clear on the guest's own port, so titles sharing a port (Halo 3, Halo
// Wars, Perfect Dark Zero and Call of Duty 4 all use 1001) heard each other.
// The receiving copy drops a datagram without a tag (an older macXenos, or
// another program) or with another title's ID. Sender and sequence let a
// copy drop the second copy of a datagram that reached it twice (a Mac on
// the LAN through two interfaces).
constexpr size_t kXNetGameTagSize = 16;
constexpr uint8_t kXNetGameTagVersion = 2;
struct XNetGameTag {
  uint32_t title_id = 0;
  uint32_t sender = 0;
  uint32_t sequence = 0;
  uint8_t flags = 0;
};
void EncodeXNetGameTag(const XNetGameTag& tag, uint8_t* out);
// False if `data` does not start with a game tag (too short, wrong magic or
// tag version, sender 0).
bool DecodeXNetGameTag(const uint8_t* data, size_t length, XNetGameTag* out);

// What a copy does with a peer at another version (--xnet_version_mismatch).
//   kWarn (default): log it when it is learned; tell the user once a game
//     actually joins that peer (see XNetPeerVersionTable); traffic is never
//     touched.
//   kRefuse: no game traffic with that peer: its secure guest datagrams are
//     dropped both ways, and held back (dropped) while a version check of it
//     is still running; the user is told when a game tries to join it.
enum class XNetVersionPolicy { kWarn, kRefuse };
// "warn" or "refuse" (any case); anything else is kWarn, with *known false.
XNetVersionPolicy ParseXNetVersionPolicy(std::string_view text,
                                         bool* known = nullptr);
// The --xnet_version_mismatch setting.
XNetVersionPolicy XNetVersionMismatchPolicy();
const char* XNetVersionPolicyName(XNetVersionPolicy policy);

// --xnet_title_isolation: game datagrams carry the game tag (version 2).
bool XNetTitleIsolation();
// The version this copy advertises: kXNetMacXenosProtocolVersion (1 with
// --xnet_title_isolation=false: the wire is then exactly version 1's), or the
// --xnet_protocol_version_override test value.
uint32_t XNetAdvertisedProtocolVersion();
// This copy's build, as the hello names it ("1.1+120 (abc12345)").
const std::string& XNetLocalBuildName();

// Drops the second copy of a game datagram (same sender and sequence in its
// game tag). A Mac with two interfaces on the LAN (Wi-Fi and Ethernet) gets
// every broadcast once per interface (measured, 2026-12-01): a host answered
// each System Link query twice and Gears of War listed it twice. Keeps the
// last kWindow sequence numbers of up to kMaxSenders senders. Not locked.
class XNetDuplicateFilter {
 public:
  static constexpr uint32_t kWindow = 64;
  static constexpr size_t kMaxSenders = 64;
  // True: a datagram with this sender and sequence was already accepted.
  bool Seen(uint32_t sender, uint32_t sequence) const;
  // Records an accepted datagram.
  void Accept(uint32_t sender, uint32_t sequence);

 private:
  struct Window {
    uint32_t highest = 0;
    uint64_t bits = 0;  // bit i: highest - i accepted
    uint64_t last_use = 0;
  };
  std::map<uint32_t, Window> windows_;
  uint64_t uses_ = 0;
};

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
//   --- 70 + L: end of the v1 hello; v1 builds ignore what follows ---
//   +0  'XMX2'            +4 title ID (u32, big-endian), version 2 and up
//   +8  previous LAN address (u32, big-endian IPv4, 0 for none): the
//       sender's address before it changed (its peers follow it there)
constexpr size_t kXNetHelloXnAddrOffset = 26;
constexpr size_t kXNetHelloXnAddrSize = 36;
constexpr size_t kXNetLegacyHelloSize =
    kXNetHelloXnAddrOffset + kXNetHelloXnAddrSize;  // 62
constexpr size_t kXNetHelloExtensionHeaderSize = 8;
constexpr size_t kXNetHelloV2TailSize = 12;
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
  // Version 2 tail (written when protocol_version >= 2): the sender's title,
  // and its LAN address before a change (host order, 0 for none).
  bool has_v2_tail = false;
  uint32_t title_id = 0;
  uint32_t previous_ip = 0;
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
// no version, or that sent none within kGrace of a check starting, is
// version 0. Versions are learned as soon as the title starts talking to a
// peer: a title that maps or QoS-probes sessions it only lists learns theirs
// while browsing.
//
// A peer at another version is logged once when that is learned, but shown to
// the user (once per peer and version) only when a game joins it:
//   - XNetConnect to it (OnConnect). Halo 3, ODST and Halo: Reach call it
//     exactly at the join, on both sides; none of them contacts a listed
//     host securely while only browsing (their lists come from broadcasts).
//   - Or a game session seen in its traffic (OnTraffic): secure game
//     datagrams both ways, at least kSessionDatagrams each way within
//     kSessionWindow. Gears of War never calls XNetConnect, and its host
//     never maps the joiner; a lobby there runs at dozens a second.
// A mapping (XNetXnAddrToInAddr), a QoS probe or a lookup alone is browsing.
//
// Policy kRefuse also drops that peer's game datagrams (OnTraffic's deliver),
// so no session can form. A join with a peer at another version that does
// not answer (refused, by this copy or by the peer) shows as one-way traffic:
// kJoinAttemptDatagrams attempted datagrams in either direction within
// kSessionWindow count as the join too, and with kRefuse the first refused
// datagram does.
class XNetPeerVersionTable {
 public:
  using Clock = std::chrono::steady_clock;
  static constexpr Clock::duration kGrace = std::chrono::seconds(3);
  // A hello that asked for a reply and got none by then is sent once more
  // (a lost datagram, or a peer whose QoS port opened a moment late), so one
  // drop does not make a current peer look like version 0.
  static constexpr Clock::duration kResend = std::chrono::milliseconds(1500);
  static constexpr Clock::duration kSessionWindow = std::chrono::seconds(10);
  static constexpr uint32_t kSessionDatagrams = 16;
  static constexpr uint32_t kJoinAttemptDatagrams = 32;

  enum class Source {
    kNone,             // nothing heard yet
    kSilent,           // a check ran, no hello within kGrace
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
    bool refused = false;  // policy kRefuse
  };

  // What learning a peer's version tells the caller.
  struct Update {
    // First time this peer is known at this other version: log it.
    std::optional<Notice> log;
    // Show it: a game has already joined this peer.
    std::optional<Notice> notice;
  };

  // A hello from `key`.
  Update OnHello(uint32_t key, const std::string& peer, const XNetHello& hello,
                 uint32_t our_version, Clock::time_point now,
                 XNetVersionPolicy policy = XNetVersionPolicy::kWarn);
  // The title started talking to `key` (its first XNetXnAddrToInAddr, its
  // first secure packet, XNetConnect, or looking up a peer it has only
  // received from). True when its version is unknown and no grace period runs
  // yet: the caller asks it for a hello (kXNetHelloWantReply).
  bool OnSession(uint32_t key, const std::string& peer, Clock::time_point now);
  // Peers still silent kResend after their check started: the caller asks
  // each once more (each key is returned once per grace period).
  std::vector<uint32_t> DueForResend(Clock::time_point now);
  // Peers whose grace period ended without a hello become version 0.
  std::vector<Update> Expire(
      Clock::time_point now, uint32_t our_version,
      XNetVersionPolicy policy = XNetVersionPolicy::kWarn);

  enum class Drop {
    kNone,
    kPending,   // kRefuse: the peer's version check is still running
    kMismatch,  // kRefuse: the peer is at another version
  };
  struct Traffic {
    bool deliver = true;
    Drop drop = Drop::kNone;
    // The first drop for this peer and reason (log it).
    bool first_drop = false;
    // This datagram made the peer a game session (or, refused, a join
    // attempt).
    bool joined_now = false;
    // joined_now by a one-way join attempt, not a two-way session.
    bool one_way = false;
    std::optional<Notice> notice;
    // The window this datagram closed (for --xnet_trace_packets): datagrams
    // sent and received in it.
    std::optional<std::pair<uint32_t, uint32_t>> closed_window;
  };
  // A secure game datagram to (outbound) or from `key`. Untracked peers (no
  // check could start) are delivered and not counted.
  Traffic OnTraffic(uint32_t key, bool outbound, Clock::time_point now,
                    uint32_t our_version,
                    XNetVersionPolicy policy = XNetVersionPolicy::kWarn);

  // XNetConnect to `key`: the title joins it (or takes it into its game).
  // Returns joined_now and the notice, if any (deliver/drop unused).
  Traffic OnConnect(uint32_t key, Clock::time_point now, uint32_t our_version,
                    XNetVersionPolicy policy = XNetVersionPolicy::kWarn);

  // Whether anything is known or pending about `key` (cheap per packet).
  bool Tracking(uint32_t key) const;
  // The peer's version once known (hello, or silent past kGrace).
  std::optional<uint32_t> Version(uint32_t key) const;
  Source SourceOf(uint32_t key) const;
  bool Joined(uint32_t key) const;
  // XNetCleanup: forget versions, grace periods and sessions, keep which
  // peers were logged and noticed (still once per peer and version for the
  // process).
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
    // Game-session meter (OnTraffic): datagrams in the current window.
    bool joined = false;
    Clock::time_point window_start = {};
    uint32_t sent = 0;
    uint32_t received = 0;
    bool logged_pending_drop = false;
    bool logged_mismatch_drop = false;
  };
  Notice MakeNotice(uint32_t key, const Peer& peer, uint32_t our_version,
                    XNetVersionPolicy policy) const;
  Update Learned(uint32_t key, const Peer& peer, uint32_t our_version,
                 XNetVersionPolicy policy);
  std::optional<Notice> NoticeIfNew(uint32_t key, const Peer& peer,
                                    uint32_t our_version,
                                    XNetVersionPolicy policy);

  mutable std::mutex mutex_;
  std::map<uint32_t, Peer> peers_;
  // (key, version) pairs already logged / shown to the user.
  std::map<uint32_t, std::vector<uint32_t>> logged_;
  std::map<uint32_t, std::vector<uint32_t>> noticed_;
};

// Session keys from XSessionCreate. On a console, creating a System Link
// session registers its key exchange key with XNet, so a title can map the
// host (XNetXnAddrToInAddr with the session ID) or listen for QoS without
// calling XNetRegisterKey itself. Unreal Engine 3 titles (Gears of War 2
// and 3) and Shadowrun rely on that; Halo 3, Reach and Gears of War register
// their own keys. macXenos only lends a session key to XNet when a title
// looks up an ID it never registered (Promote), so titles that register
// their own keys see exactly the same key set as before. Not locked: the
// caller holds the XNet state lock.
class XNetSessionKeys {
 public:
  using Id = std::array<uint8_t, 8>;
  using Key = std::array<uint8_t, 16>;

  // XSessionCreate (host or joiner) with this session's ID and key. A zero
  // ID (no session info) is ignored.
  void Note(const Id& id, const Key& key);
  // The key of a live session with this ID, if any.
  std::optional<Key> Find(const Id& id) const;
  // Records that XNet now holds this session's key because a lookup needed
  // it; Forget hands back the IDs to drop from XNet again.
  void MarkPromoted(const Id& id);
  bool IsPromoted(const Id& id) const;
  // The title registered this ID itself (XNetRegisterKey) or unregistered
  // it (XNetUnregisterKey): from now on it owns the key, not the session.
  void ReleasePromoted(const Id& id);
  // XSessionDelete. macXenos hands every session the same object, so the
  // most recently created live session goes. Returns its ID if XNet holds
  // its key only because of the session (and no other live session uses
  // it): the caller unregisters it.
  std::optional<Id> Forget();
  void Clear();
  size_t live_sessions() const { return sessions_.size(); }

 private:
  std::vector<std::pair<Id, Key>> sessions_;  // creation order
  std::vector<Id> promoted_;
};

// This Mac's LAN identity as System Link reports it (XNADDR): the address
// (host order; 127.0.0.1 when the Mac has no LAN address), the MAC and the
// interface it came from.
struct XNetLanIdentity {
  uint32_t ip = 0;
  std::array<uint8_t, 6> mac = {};
  std::string interface_name;
  bool lan() const { return ip != 0 && (ip >> 24) != 127; }
};

// Follows the identity while macXenos runs (--xnet_follow_address_changes):
// a DHCP lease renewed to another address (a rotating private Wi-Fi address
// does that), the network going away and coming back. Not locked.
class XNetLanIdentityTracker {
 public:
  struct Change {
    enum class Kind {
      kChanged,  // another LAN address (or MAC)
      kLost,     // no LAN address any more
      kBack,     // a LAN address again
    };
    Kind kind = Kind::kChanged;
    XNetLanIdentity before;
    XNetLanIdentity after;
    // The last LAN address before `after`, when it differs from it (peers
    // that knew this Mac there move it): 0 otherwise.
    uint32_t previous_lan_ip = 0;
  };
  // The identity detected now. The first call only records it.
  std::optional<Change> Update(const XNetLanIdentity& now);
  bool known() const { return known_; }
  const XNetLanIdentity& current() const { return current_; }
  // Whether this process ever reported this address and MAC (a title may
  // still hold its XNADDR from before a change).
  bool WasOwn(uint32_t ip, const std::array<uint8_t, 6>& mac) const;

 private:
  bool known_ = false;
  XNetLanIdentity current_;
  uint32_t last_lan_ip_ = 0;
  std::vector<std::pair<uint32_t, std::array<uint8_t, 6>>> history_;
};

// Peers whose LAN address changed (their hello named the previous one):
// traffic for the old address goes to the new one. Not locked.
class XNetMovedHosts {
 public:
  // `from` now answers at `to` (host order). A peer that moves back is
  // handled: nothing ever resolves to an address that moved on.
  void Note(uint32_t from, uint32_t to);
  // Where `ip` is now (itself if it never moved).
  uint32_t Resolve(uint32_t ip) const;
  bool empty() const { return moved_.empty(); }
  void Clear() { moved_.clear(); }

 private:
  std::map<uint32_t, uint32_t> moved_;
};

// XNetGetConnectStatus. A console reports a peer CONNECTED once secure
// traffic from it has arrived (the peer completed the key exchange), even
// when the title never looked it up: Far Cry 2's host checks each joiner
// this way before it answers the join request. Otherwise the looked-up
// peer's own status, or LOST for an address XNet doesn't know (hardware
// corpus xnet: "connect status of an unknown address" = 3).
// --xnet_connect_status_from_traffic=false ignores `heard_from`.
constexpr uint32_t kXNetConnectStatusIdle = 0;
constexpr uint32_t kXNetConnectStatusPending = 1;
constexpr uint32_t kXNetConnectStatusConnected = 2;
constexpr uint32_t kXNetConnectStatusLost = 3;
inline uint32_t XNetConnectStatusFor(bool looked_up, uint32_t looked_up_status,
                                     bool heard_from, bool from_traffic) {
  if (from_traffic && heard_from) {
    return kXNetConnectStatusConnected;
  }
  return looked_up ? looked_up_status : kXNetConnectStatusLost;
}

// WSAEventSelect network events (FD_*) and when a socket is ready for them.
// A console's WSAEventSelect re-arms the event: Crackdown re-selects before
// every WSAWaitForMultipleEvents and never calls WSAEnumNetworkEvents or
// WSAResetEvent, so an event left set from earlier data made its join loop
// spin on recv (inferred from the title; no console capture). With
// --xnet_event_select_rearm a select clears the event unless a selected
// condition holds now, and a wait on the event re-checks the socket.
constexpr uint32_t kXNetFdRead = 0x01;
constexpr uint32_t kXNetFdWrite = 0x02;
constexpr uint32_t kXNetFdOob = 0x04;
constexpr uint32_t kXNetFdAccept = 0x08;
constexpr uint32_t kXNetFdConnect = 0x10;
constexpr uint32_t kXNetFdClose = 0x20;
inline bool XNetEventSelectWantsIn(uint32_t mask) {
  return (mask & (kXNetFdRead | kXNetFdAccept | kXNetFdClose)) != 0;
}
inline bool XNetEventSelectWantsOut(uint32_t mask) {
  return (mask & (kXNetFdWrite | kXNetFdConnect)) != 0;
}
// pollin/pollout/hangup: what poll() reported for the socket now.
inline bool XNetEventSelectReady(uint32_t mask, bool pollin, bool pollout,
                                 bool hangup) {
  return ((mask & (kXNetFdRead | kXNetFdAccept)) && pollin) ||
         (XNetEventSelectWantsOut(mask) && pollout) ||
         ((mask & kXNetFdClose) && hangup);
}
// What a select does to the event object: true sets it, false clears it,
// nullopt leaves it as it is (the old behaviour when nothing is ready).
inline std::optional<bool> XNetEventSelectEventAction(bool rearm, bool ready) {
  if (ready) {
    return true;
  }
  if (rearm) {
    return false;
  }
  return std::nullopt;
}

// The log line and the notice for a version difference. When the two
// versions can't play together (XNetVersionsCanPlay) they say so.
std::string XNetVersionLogLine(const XNetPeerVersionTable::Notice& notice);
std::string XNetVersionNoticeTitle(
    const XNetPeerVersionTable::Notice& notice);
std::string XNetVersionNoticeText(const XNetPeerVersionTable::Notice& notice);

// A copy with --xnet_title_isolation got untagged game datagrams from an
// older macXenos (version `peer_version`, or 0 when only known to be older
// than 2: it answered no hello, but sent to a port only macXenos uses).
std::string XNetOlderPeerNoticeTitle();
std::string XNetOlderPeerNoticeText(const std::string& peer,
                                    uint32_t peer_version,
                                    uint32_t our_version);
std::string XNetOlderPeerLogLine(const std::string& peer,
                                 uint32_t peer_version, uint32_t our_version);

}  // namespace xam
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_XAM_XNET_PROTOCOL_H_
