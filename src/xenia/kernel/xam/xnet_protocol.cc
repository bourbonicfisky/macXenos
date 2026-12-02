/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Xenia Canary. All rights reserved.                          *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include "xenia/kernel/xam/xnet_protocol.h"

#include <algorithm>
#include <cctype>
#include <cstring>

#include "third_party/fmt/include/fmt/format.h"
#include "xenia/base/cvar.h"

#include "version.h"  // XE_BUILD_VERSION / XE_BUILD_COMMIT_SHORT (generated)

// Command line only (not saved to the config): for testing a version
// mismatch between two copies.
DEFINE_CVar(xnet_protocol_version_override, -1,
            "Testing: advertise this System Link networking version in the "
            "hello instead of the real one; 0 sends the unversioned hello of "
            "early 1.2 builds. -1 (default): the real version.",
            "Network", true, int32_t);

DEFINE_string(xnet_version_mismatch, "warn",
              "What to do with a System Link peer whose macXenos uses a "
              "different networking version (docs/dev/"
              "system_link_protocol.md). \"warn\": log it, and tell the user "
              "once a game joins that peer; play goes on. \"refuse\": no "
              "game traffic with that peer (a version 0 peer included): "
              "joins fail, and the user is told why.",
              "Network");

DEFINE_bool(xnet_title_isolation, true,
            "Each System Link datagram carries a small macXenos tag with the "
            "game's title ID (System Link networking v2), and a copy hands a "
            "game only datagrams from the same game, as a console's per-title "
            "encryption does: different games sharing a port (Halo 3 and "
            "Halo Wars both use 1001) no longer hear each other. false: "
            "datagrams go untagged, exactly as networking v1, and every game "
            "on the network hears every other on shared ports.",
            "Network");

namespace xe {
namespace kernel {
namespace xam {

XNetVersionPolicy ParseXNetVersionPolicy(std::string_view text, bool* known) {
  std::string lower(text);
  std::transform(lower.begin(), lower.end(), lower.begin(),
                 [](unsigned char c) { return char(std::tolower(c)); });
  if (known) {
    *known = lower == "warn" || lower == "refuse";
  }
  return lower == "refuse" ? XNetVersionPolicy::kRefuse
                           : XNetVersionPolicy::kWarn;
}

XNetVersionPolicy XNetVersionMismatchPolicy() {
  return ParseXNetVersionPolicy(cvars::xnet_version_mismatch);
}

const char* XNetVersionPolicyName(XNetVersionPolicy policy) {
  return policy == XNetVersionPolicy::kRefuse ? "refuse" : "warn";
}

namespace {
constexpr uint8_t kFrameMagic[4] = {'X', 'Q', 'O', 'S'};
constexpr uint8_t kExtensionMagic[4] = {'X', 'M', 'X', 'V'};
constexpr size_t kXnAddrMacOffset = 10;  // ina, inaOnline, wPortOnline
}  // namespace

bool XNetTitleIsolation() { return cvars::xnet_title_isolation; }

uint32_t XNetAdvertisedProtocolVersion() {
  const int32_t override_version = cvars::xnet_protocol_version_override;
  if (override_version >= 0 && override_version <= 0xFFFF) {
    return uint32_t(override_version);
  }
  // Untagged, this copy's wire is version 1's exactly.
  return XNetTitleIsolation() ? kXNetMacXenosProtocolVersion
                              : kXNetFirstTaggedVersion - 1;
}

namespace {
constexpr uint8_t kGameTagMagic[2] = {'X', 'G'};
constexpr uint8_t kHelloV2Magic[4] = {'X', 'M', 'X', '2'};

void StoreBe32(uint8_t* out, uint32_t value) {
  out[0] = uint8_t(value >> 24);
  out[1] = uint8_t(value >> 16);
  out[2] = uint8_t(value >> 8);
  out[3] = uint8_t(value);
}

uint32_t LoadBe32(const uint8_t* in) {
  return (uint32_t(in[0]) << 24) | (uint32_t(in[1]) << 16) |
         (uint32_t(in[2]) << 8) | uint32_t(in[3]);
}
}  // namespace

void EncodeXNetGameTag(const XNetGameTag& tag, uint8_t* out) {
  out[0] = kGameTagMagic[0];
  out[1] = kGameTagMagic[1];
  out[2] = kXNetGameTagVersion;
  out[3] = tag.flags;
  StoreBe32(out + 4, tag.title_id);
  StoreBe32(out + 8, tag.sender);
  StoreBe32(out + 12, tag.sequence);
}

bool DecodeXNetGameTag(const uint8_t* data, size_t length, XNetGameTag* out) {
  if (!data || length < kXNetGameTagSize || data[0] != kGameTagMagic[0] ||
      data[1] != kGameTagMagic[1] || data[2] != kXNetGameTagVersion) {
    return false;
  }
  XNetGameTag tag;
  tag.flags = data[3];
  tag.title_id = LoadBe32(data + 4);
  tag.sender = LoadBe32(data + 8);
  tag.sequence = LoadBe32(data + 12);
  if (!tag.sender) {
    return false;
  }
  if (out) {
    *out = tag;
  }
  return true;
}

const std::string& XNetLocalBuildName() {
  static const std::string name =
      std::string(XE_BUILD_VERSION) + " (" + XE_BUILD_COMMIT_SHORT + ")";
  return name;
}

std::vector<uint8_t> EncodeXNetHello(const XNetHello& hello) {
  std::vector<uint8_t> msg(kXNetLegacyHelloSize, 0);
  std::memcpy(msg.data(), kFrameMagic, 4);
  msg[4] = kXNetHelloFrameVersion;
  msg[5] = kXNetHelloType;
  std::memcpy(msg.data() + 12, hello.xnkid.data(), 8);
  std::memcpy(msg.data() + 20, hello.xnaddr.data() + kXnAddrMacOffset, 6);
  std::memcpy(msg.data() + kXNetHelloXnAddrOffset, hello.xnaddr.data(),
              kXNetHelloXnAddrSize);
  if (!hello.versioned) {
    return msg;
  }
  const size_t build_len =
      std::min(hello.build.size(), kXNetHelloMaxBuildName);
  msg.resize(kXNetLegacyHelloSize + kXNetHelloExtensionHeaderSize + build_len);
  uint8_t* ext = msg.data() + kXNetLegacyHelloSize;
  std::memcpy(ext, kExtensionMagic, 4);
  const uint16_t version = uint16_t(std::min<uint32_t>(
      hello.protocol_version, 0xFFFF));
  ext[4] = uint8_t(version >> 8);
  ext[5] = uint8_t(version);
  ext[6] = hello.flags;
  ext[7] = uint8_t(build_len);
  std::memcpy(ext + kXNetHelloExtensionHeaderSize, hello.build.data(),
              build_len);
  if (hello.protocol_version >= kXNetFirstTaggedVersion) {
    const size_t tail = msg.size();
    msg.resize(tail + kXNetHelloV2TailSize, 0);
    std::memcpy(msg.data() + tail, kHelloV2Magic, 4);
    StoreBe32(msg.data() + tail + 4, hello.title_id);
    StoreBe32(msg.data() + tail + 8, hello.previous_ip);
  }
  return msg;
}

bool DecodeXNetHello(const uint8_t* data, size_t length, XNetHello* out) {
  if (!data || length < kXNetLegacyHelloSize ||
      std::memcmp(data, kFrameMagic, 4) != 0 ||
      data[4] != kXNetHelloFrameVersion || data[5] != kXNetHelloType) {
    return false;
  }
  XNetHello hello;
  std::memcpy(hello.xnkid.data(), data + 12, 8);
  std::memcpy(hello.xnaddr.data(), data + kXNetHelloXnAddrOffset,
              kXNetHelloXnAddrSize);
  const uint8_t* ext = data + kXNetLegacyHelloSize;
  const size_t ext_len = length - kXNetLegacyHelloSize;
  if (ext_len >= kXNetHelloExtensionHeaderSize &&
      std::memcmp(ext, kExtensionMagic, 4) == 0 &&
      ext[7] <= kXNetHelloMaxBuildName &&
      ext_len >= kXNetHelloExtensionHeaderSize + ext[7]) {
    hello.versioned = true;
    hello.protocol_version = (uint32_t(ext[4]) << 8) | ext[5];
    hello.flags = ext[6];
    hello.build.assign(
        reinterpret_cast<const char*>(ext + kXNetHelloExtensionHeaderSize),
        ext[7]);
    const uint8_t* tail = ext + kXNetHelloExtensionHeaderSize + ext[7];
    const size_t tail_len = ext_len - kXNetHelloExtensionHeaderSize - ext[7];
    if (hello.protocol_version >= kXNetFirstTaggedVersion &&
        tail_len >= kXNetHelloV2TailSize &&
        std::memcmp(tail, kHelloV2Magic, 4) == 0) {
      hello.has_v2_tail = true;
      hello.title_id = LoadBe32(tail + 4);
      hello.previous_ip = LoadBe32(tail + 8);
    }
  }
  if (out) {
    *out = std::move(hello);
  }
  return true;
}

XNetPeerVersionTable::Notice XNetPeerVersionTable::MakeNotice(
    uint32_t key, const Peer& peer, uint32_t our_version,
    XNetVersionPolicy policy) const {
  Notice notice;
  notice.key = key;
  notice.peer = peer.label;
  notice.peer_version = peer.version;
  notice.our_version = our_version;
  notice.source = peer.source;
  notice.build = peer.build;
  notice.refused = policy == XNetVersionPolicy::kRefuse;
  return notice;
}

std::optional<XNetPeerVersionTable::Notice> XNetPeerVersionTable::NoticeIfNew(
    uint32_t key, const Peer& peer, uint32_t our_version,
    XNetVersionPolicy policy) {
  if (peer.source == Source::kNone || peer.version == our_version) {
    return std::nullopt;
  }
  auto& shown = noticed_[key];
  if (std::find(shown.begin(), shown.end(), peer.version) != shown.end()) {
    return std::nullopt;
  }
  shown.push_back(peer.version);
  return MakeNotice(key, peer, our_version, policy);
}

XNetPeerVersionTable::Update XNetPeerVersionTable::Learned(
    uint32_t key, const Peer& peer, uint32_t our_version,
    XNetVersionPolicy policy) {
  Update update;
  if (peer.version == our_version) {
    return update;
  }
  auto& logged = logged_[key];
  if (std::find(logged.begin(), logged.end(), peer.version) == logged.end()) {
    logged.push_back(peer.version);
    update.log = MakeNotice(key, peer, our_version, policy);
  }
  // Browsing only learns; a game that already joined this peer (its version
  // arrived late, or it was silent for kGrace) is told now.
  if (peer.joined) {
    update.notice = NoticeIfNew(key, peer, our_version, policy);
  }
  return update;
}

XNetPeerVersionTable::Update XNetPeerVersionTable::OnHello(
    uint32_t key, const std::string& peer_label, const XNetHello& hello,
    uint32_t our_version, Clock::time_point now, XNetVersionPolicy policy) {
  std::lock_guard<std::mutex> lock(mutex_);
  Peer& peer = peers_[key];
  if (!peer_label.empty()) {
    peer.label = peer_label;
  }
  // The latest hello wins: a peer restarted with another build says so.
  peer.source =
      hello.versioned ? Source::kVersionedHello : Source::kUnversionedHello;
  peer.version = hello.versioned ? hello.protocol_version : 0;
  peer.build = hello.versioned ? hello.build : std::string();
  peer.awaiting = false;
  (void)now;
  return Learned(key, peer, our_version, policy);
}

bool XNetPeerVersionTable::OnSession(uint32_t key,
                                     const std::string& peer_label,
                                     Clock::time_point now) {
  std::lock_guard<std::mutex> lock(mutex_);
  Peer& peer = peers_[key];
  if (peer.label.empty()) {
    peer.label = peer_label;
  }
  if (peer.source != Source::kNone || peer.awaiting) {
    return false;
  }
  peer.awaiting = true;
  peer.resent = false;
  peer.resend_at = now + kResend;
  peer.deadline = now + kGrace;
  return true;
}

std::vector<uint32_t> XNetPeerVersionTable::DueForResend(
    Clock::time_point now) {
  std::vector<uint32_t> keys;
  std::lock_guard<std::mutex> lock(mutex_);
  for (auto& [key, peer] : peers_) {
    if (peer.awaiting && !peer.resent && now >= peer.resend_at) {
      peer.resent = true;
      keys.push_back(key);
    }
  }
  return keys;
}

std::vector<XNetPeerVersionTable::Update> XNetPeerVersionTable::Expire(
    Clock::time_point now, uint32_t our_version, XNetVersionPolicy policy) {
  std::vector<Update> updates;
  std::lock_guard<std::mutex> lock(mutex_);
  for (auto& [key, peer] : peers_) {
    if (!peer.awaiting || now < peer.deadline) {
      continue;
    }
    peer.awaiting = false;
    peer.source = Source::kSilent;
    peer.version = 0;
    peer.build.clear();
    Update update = Learned(key, peer, our_version, policy);
    if (update.log || update.notice) {
      updates.push_back(std::move(update));
    }
  }
  return updates;
}

XNetPeerVersionTable::Traffic XNetPeerVersionTable::OnTraffic(
    uint32_t key, bool outbound, Clock::time_point now, uint32_t our_version,
    XNetVersionPolicy policy) {
  Traffic traffic;
  std::lock_guard<std::mutex> lock(mutex_);
  auto it = peers_.find(key);
  if (it == peers_.end() ||
      (it->second.source == Source::kNone && !it->second.awaiting)) {
    return traffic;
  }
  Peer& peer = it->second;
  if (now - peer.window_start >= kSessionWindow) {
    if (peer.sent || peer.received) {
      traffic.closed_window = std::make_pair(peer.sent, peer.received);
    }
    peer.window_start = now;
    peer.sent = 0;
    peer.received = 0;
  }
  ++(outbound ? peer.sent : peer.received);
  const bool known = peer.source != Source::kNone;
  const bool mismatch = known && peer.version != our_version;
  if (policy == XNetVersionPolicy::kRefuse && (mismatch || peer.awaiting)) {
    traffic.deliver = false;
    traffic.drop = mismatch ? Drop::kMismatch : Drop::kPending;
    bool& logged = mismatch ? peer.logged_mismatch_drop
                            : peer.logged_pending_drop;
    traffic.first_drop = !logged;
    logged = true;
  }
  if (!peer.joined) {
    const bool session = peer.sent >= kSessionDatagrams &&
                         peer.received >= kSessionDatagrams;
    // A peer at another version that gets no answers (refused, here or by
    // it): the join attempt is one-way. Refused here, the first game
    // datagram is the attempt (no title sends secure game datagrams to a
    // peer it only lists; Halo 3's joiner sends ~10 before it gives up).
    const bool join_attempt =
        mismatch &&
        (traffic.drop == Drop::kMismatch ||
         std::max(peer.sent, peer.received) >= kJoinAttemptDatagrams);
    if (session || join_attempt) {
      peer.joined = true;
      traffic.joined_now = true;
      traffic.one_way = !session;
    }
  }
  if (peer.joined && mismatch) {
    traffic.notice = NoticeIfNew(key, peer, our_version, policy);
  }
  return traffic;
}

bool XNetPeerVersionTable::Tracking(uint32_t key) const {
  std::lock_guard<std::mutex> lock(mutex_);
  auto it = peers_.find(key);
  return it != peers_.end() &&
         (it->second.source != Source::kNone || it->second.awaiting);
}

std::optional<uint32_t> XNetPeerVersionTable::Version(uint32_t key) const {
  std::lock_guard<std::mutex> lock(mutex_);
  auto it = peers_.find(key);
  if (it == peers_.end() || it->second.source == Source::kNone) {
    return std::nullopt;
  }
  return it->second.version;
}

XNetPeerVersionTable::Source XNetPeerVersionTable::SourceOf(
    uint32_t key) const {
  std::lock_guard<std::mutex> lock(mutex_);
  auto it = peers_.find(key);
  return it == peers_.end() ? Source::kNone : it->second.source;
}

XNetPeerVersionTable::Traffic XNetPeerVersionTable::OnConnect(
    uint32_t key, Clock::time_point now, uint32_t our_version,
    XNetVersionPolicy policy) {
  (void)now;
  Traffic traffic;
  std::lock_guard<std::mutex> lock(mutex_);
  Peer& peer = peers_[key];
  if (!peer.joined) {
    peer.joined = true;
    traffic.joined_now = true;
  }
  traffic.notice = NoticeIfNew(key, peer, our_version, policy);
  return traffic;
}

bool XNetPeerVersionTable::Joined(uint32_t key) const {
  std::lock_guard<std::mutex> lock(mutex_);
  auto it = peers_.find(key);
  return it != peers_.end() && it->second.joined;
}

void XNetPeerVersionTable::Reset() {
  std::lock_guard<std::mutex> lock(mutex_);
  peers_.clear();
}

namespace {
std::string DescribePeerBuild(const XNetPeerVersionTable::Notice& notice) {
  switch (notice.source) {
    case XNetPeerVersionTable::Source::kSilent:
      return "it sent no version: a build from before networking versions";
    case XNetPeerVersionTable::Source::kUnversionedHello:
      return "an early 1.2 build";
    case XNetPeerVersionTable::Source::kVersionedHello:
      return notice.build.empty() ? std::string("unnamed build")
                                  : "macXenos " + notice.build;
    default:
      return "unknown build";
  }
}
}  // namespace

std::string XNetVersionLogLine(const XNetPeerVersionTable::Notice& notice) {
  const bool can_play =
      XNetVersionsCanPlay(notice.peer_version, notice.our_version);
  return fmt::format(
      "XNet: the macXenos at {} uses System Link networking v{} ({}); this "
      "copy uses v{}. {} Update both to the same version.",
      notice.peer, notice.peer_version, DescribePeerBuild(notice),
      notice.our_version,
      notice.refused
          ? "xnet_version_mismatch = refuse: no game traffic with it."
      : !can_play
          ? "These versions can't play together: neither one's game "
            "traffic reaches the other's game."
          : "Guest traffic still flows (the user is told if a game joins "
            "it), but games may refuse joins.");
}

std::string XNetVersionNoticeTitle(
    const XNetPeerVersionTable::Notice& notice) {
  if (!notice.refused &&
      !XNetVersionsCanPlay(notice.peer_version, notice.our_version)) {
    return "System Link: macXenos versions can't play together";
  }
  return notice.refused ? "System Link: refused a different macXenos version"
                        : "System Link: different macXenos version";
}

std::string XNetVersionNoticeText(const XNetPeerVersionTable::Notice& notice) {
  if (!notice.refused &&
      !XNetVersionsCanPlay(notice.peer_version, notice.our_version)) {
    return fmt::format(
        "The macXenos at {} uses System Link networking v{}\n({}); this copy "
        "uses v{}.\nThese versions can't play together. Update both to the "
        "same version.",
        notice.peer, notice.peer_version, DescribePeerBuild(notice),
        notice.our_version);
  }
  if (notice.refused) {
    return fmt::format(
        "The macXenos at {} uses System Link networking v{}\n({}); this copy "
        "uses v{}.\nThis copy refuses other versions (xnet_version_mismatch "
        "= refuse),\nso the game cannot join it. Update both to the same "
        "version.",
        notice.peer, notice.peer_version, DescribePeerBuild(notice),
        notice.our_version);
  }
  return fmt::format(
      "The macXenos at {} uses System Link networking v{}\n({}); this copy "
      "uses v{}.\nUpdate both to the same version.",
      notice.peer, notice.peer_version, DescribePeerBuild(notice),
      notice.our_version);
}

bool XNetDuplicateFilter::Seen(uint32_t sender, uint32_t sequence) const {
  auto it = windows_.find(sender);
  if (it == windows_.end()) {
    return false;
  }
  const int32_t behind = int32_t(it->second.highest - sequence);
  if (behind < 0 || uint32_t(behind) >= kWindow) {
    return false;  // newer, or too old to tell: delivered
  }
  return (it->second.bits >> behind) & 1;
}

void XNetDuplicateFilter::Accept(uint32_t sender, uint32_t sequence) {
  auto it = windows_.find(sender);
  if (it == windows_.end()) {
    if (windows_.size() >= kMaxSenders) {
      auto oldest = windows_.begin();
      for (auto w = windows_.begin(); w != windows_.end(); ++w) {
        if (w->second.last_use < oldest->second.last_use) {
          oldest = w;
        }
      }
      windows_.erase(oldest);
    }
    Window window;
    window.highest = sequence;
    window.bits = 1;
    window.last_use = ++uses_;
    windows_[sender] = window;
    return;
  }
  Window& window = it->second;
  window.last_use = ++uses_;
  const int32_t ahead = int32_t(sequence - window.highest);
  if (ahead > 0) {
    window.bits = uint32_t(ahead) >= kWindow ? 0 : window.bits << ahead;
    window.bits |= 1;
    window.highest = sequence;
  } else if (uint32_t(-ahead) < kWindow) {
    window.bits |= uint64_t(1) << uint32_t(-ahead);
  }
}

std::optional<XNetLanIdentityTracker::Change> XNetLanIdentityTracker::Update(
    const XNetLanIdentity& now) {
  auto remember = [this](const XNetLanIdentity& identity) {
    if (!identity.lan()) {
      return;
    }
    for (const auto& [ip, mac] : history_) {
      if (ip == identity.ip && mac == identity.mac) {
        return;
      }
    }
    history_.emplace_back(identity.ip, identity.mac);
    if (history_.size() > 16) {
      history_.erase(history_.begin());
    }
  };
  if (!known_) {
    known_ = true;
    current_ = now;
    if (now.lan()) {
      last_lan_ip_ = now.ip;
    }
    remember(now);
    return std::nullopt;
  }
  if (now.ip == current_.ip && now.mac == current_.mac) {
    current_.interface_name = now.interface_name;
    return std::nullopt;
  }
  Change change;
  change.before = current_;
  change.after = now;
  if (!now.lan()) {
    change.kind = Change::Kind::kLost;
  } else {
    change.kind = current_.lan() ? Change::Kind::kChanged : Change::Kind::kBack;
    if (last_lan_ip_ && last_lan_ip_ != now.ip) {
      change.previous_lan_ip = last_lan_ip_;
    }
    last_lan_ip_ = now.ip;
  }
  current_ = now;
  remember(now);
  if (!change.before.lan() && !now.lan()) {
    return std::nullopt;  // still no network (only the MAC moved)
  }
  return change;
}

bool XNetLanIdentityTracker::WasOwn(uint32_t ip,
                                    const std::array<uint8_t, 6>& mac) const {
  for (const auto& [own_ip, own_mac] : history_) {
    if (own_ip == ip && own_mac == mac) {
      return true;
    }
  }
  return false;
}

void XNetMovedHosts::Note(uint32_t from, uint32_t to) {
  if (!from || !to || from == to) {
    return;
  }
  for (auto& [old_ip, now_ip] : moved_) {
    if (now_ip == from) {
      now_ip = to;
    }
  }
  moved_[from] = to;
  // Back at an address it once left: that address is its own again.
  moved_.erase(to);
  for (auto it = moved_.begin(); it != moved_.end();) {
    it = it->first == it->second ? moved_.erase(it) : std::next(it);
  }
}

uint32_t XNetMovedHosts::Resolve(uint32_t ip) const {
  auto it = moved_.find(ip);
  return it == moved_.end() ? ip : it->second;
}

namespace {
// "uses System Link networking v1" / "uses an older System Link networking
// version (v1 or earlier)".
std::string OlderPeerVersionText(uint32_t peer_version) {
  return peer_version
             ? fmt::format("System Link networking v{}", peer_version)
             : std::string(
                   "an older System Link networking version (v1 or earlier)");
}
}  // namespace

std::string XNetOlderPeerNoticeTitle() {
  return "System Link: macXenos versions can't play together";
}

std::string XNetOlderPeerNoticeText(const std::string& peer,
                                    uint32_t peer_version,
                                    uint32_t our_version) {
  return fmt::format(
      "The macXenos at {} uses {};\nthis copy uses v{}. These versions "
      "can't play together.\nUpdate both to the same version.",
      peer, OlderPeerVersionText(peer_version), our_version);
}

std::string XNetOlderPeerLogLine(const std::string& peer,
                                 uint32_t peer_version, uint32_t our_version) {
  return fmt::format(
      "XNet: the macXenos at {} uses {}; this copy uses v{}. Its game datagrams carry no game tag and are dropped here, "
      "and this copy's tagged ones are garbage to it: these versions can't "
      "play together. Update both to the same version.",
      peer, OlderPeerVersionText(peer_version), our_version);
}

void XNetSessionKeys::Note(const Id& id, const Key& key) {
  if (id == Id{}) {
    return;
  }
  sessions_.emplace_back(id, key);
}

std::optional<XNetSessionKeys::Key> XNetSessionKeys::Find(const Id& id) const {
  for (auto it = sessions_.rbegin(); it != sessions_.rend(); ++it) {
    if (it->first == id) {
      return it->second;
    }
  }
  return std::nullopt;
}

void XNetSessionKeys::MarkPromoted(const Id& id) {
  if (!IsPromoted(id)) {
    promoted_.push_back(id);
  }
}

bool XNetSessionKeys::IsPromoted(const Id& id) const {
  return std::find(promoted_.begin(), promoted_.end(), id) != promoted_.end();
}

void XNetSessionKeys::ReleasePromoted(const Id& id) {
  promoted_.erase(std::remove(promoted_.begin(), promoted_.end(), id),
                  promoted_.end());
}

std::optional<XNetSessionKeys::Id> XNetSessionKeys::Forget() {
  if (sessions_.empty()) {
    return std::nullopt;
  }
  const Id id = sessions_.back().first;
  sessions_.pop_back();
  if (Find(id) || !IsPromoted(id)) {
    return std::nullopt;  // still in use by another session, or not ours
  }
  ReleasePromoted(id);
  return id;
}

void XNetSessionKeys::Clear() {
  sessions_.clear();
  promoted_.clear();
}

}  // namespace xam
}  // namespace kernel
}  // namespace xe
