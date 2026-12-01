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

namespace xe {
namespace kernel {
namespace xam {

namespace {
constexpr uint8_t kFrameMagic[4] = {'X', 'Q', 'O', 'S'};
constexpr uint8_t kExtensionMagic[4] = {'X', 'M', 'X', 'V'};
constexpr size_t kXnAddrMacOffset = 10;  // ina, inaOnline, wPortOnline
}  // namespace

uint32_t XNetAdvertisedProtocolVersion() {
  const int32_t override_version = cvars::xnet_protocol_version_override;
  if (override_version >= 0 && override_version <= 0xFFFF) {
    return uint32_t(override_version);
  }
  return kXNetMacXenosProtocolVersion;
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
  }
  if (out) {
    *out = std::move(hello);
  }
  return true;
}

std::optional<XNetPeerVersionTable::Notice> XNetPeerVersionTable::NoticeIfNew(
    uint32_t key, const Peer& peer, uint32_t our_version) {
  if (peer.version == our_version) {
    return std::nullopt;
  }
  auto& shown = noticed_[key];
  if (std::find(shown.begin(), shown.end(), peer.version) != shown.end()) {
    return std::nullopt;
  }
  shown.push_back(peer.version);
  Notice notice;
  notice.key = key;
  notice.peer = peer.label;
  notice.peer_version = peer.version;
  notice.our_version = our_version;
  notice.source = peer.source;
  notice.build = peer.build;
  return notice;
}

std::optional<XNetPeerVersionTable::Notice> XNetPeerVersionTable::OnHello(
    uint32_t key, const std::string& peer_label, const XNetHello& hello,
    uint32_t our_version, Clock::time_point now) {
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
  return NoticeIfNew(key, peer, our_version);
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

std::vector<XNetPeerVersionTable::Notice> XNetPeerVersionTable::Expire(
    Clock::time_point now, uint32_t our_version) {
  std::vector<Notice> notices;
  std::lock_guard<std::mutex> lock(mutex_);
  for (auto& [key, peer] : peers_) {
    if (!peer.awaiting || now < peer.deadline) {
      continue;
    }
    peer.awaiting = false;
    peer.source = Source::kSilent;
    peer.version = 0;
    peer.build.clear();
    if (auto notice = NoticeIfNew(key, peer, our_version)) {
      notices.push_back(std::move(*notice));
    }
  }
  return notices;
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
  return fmt::format(
      "XNet: the macXenos at {} uses System Link networking v{} ({}); this "
      "copy uses v{}. Guest traffic still flows, but games may refuse joins. "
      "Update both to the same version.",
      notice.peer, notice.peer_version, DescribePeerBuild(notice),
      notice.our_version);
}

std::string XNetVersionNoticeTitle() {
  return "System Link: different macXenos version";
}

std::string XNetVersionNoticeText(const XNetPeerVersionTable::Notice& notice) {
  return fmt::format(
      "The macXenos at {} uses System Link networking v{}\n({}); this copy "
      "uses v{}.\nUpdate both to the same version.",
      notice.peer, notice.peer_version, DescribePeerBuild(notice),
      notice.our_version);
}

}  // namespace xam
}  // namespace kernel
}  // namespace xe
