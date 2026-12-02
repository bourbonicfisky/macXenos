/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2019 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_XAM_XAM_PRIVATE_H_
#define XENIA_KERNEL_XAM_XAM_PRIVATE_H_

#include "xenia/cpu/export_resolver.h"
#include "xenia/kernel/xam/xam_ordinals.h"

namespace xe {
namespace kernel {
namespace xam {

xe::cpu::Export* RegisterExport_xam(xe::cpu::Export* export_entry);

// Writes the console's own XNADDR (0x24 bytes, the layout
// XNetGetTitleXnAddr returns) to `xnaddr`.
void FillTitleXnAddr(void* xnaddr);

// Translates a guest virtual peer IP (e.g. 0.0.0.1 assigned by
// XNetXnAddrToInAddr) to the peer's host IPv4 address (host byte order),
// and vice versa for incoming packets.
bool XNetResolveVirtualToHostIP(uint32_t guest_ip_host_order,
                                uint32_t* host_ip_host_order);
bool XNetResolveHostToVirtualIP(uint32_t host_ip_host_order,
                                uint32_t* guest_ip_host_order,
                                bool allow_implicit_secure = false);

// Same-Mac System Link (--xnet_local_instance). Copies of macXenos on one Mac
// share its IP address, so each copy N binds the title's ports
// (N-1) * kXNetLocalPortStride above the usual host port and the guest sees
// another copy M at an address that carries M: 127.0.88.M for plain traffic,
// 0.255.88.M once secure (the 0.x.y.z space XNetXnAddrToInAddr hands out).
constexpr uint32_t kXNetLocalInstanceMax = 4;
constexpr uint16_t kXNetLocalPortStride = 100;
constexpr uint32_t kXNetLocalAliasBase = 0x7F005800u;   // 127.0.88.0
constexpr uint32_t kXNetLocalSecureBase = 0x00FF5800u;  // 0.255.88.0
// A socket the title binds to port 0 (or uses unbound) gets a port from its
// copy's own range, [base + (N-1) * span, base + N * span), so a peer can
// tell which copy a random-port packet came from (--xnet_local_ephemeral_ports).
constexpr uint16_t kXNetLocalEphemeralBase = 49152;
constexpr uint16_t kXNetLocalEphemeralSpan = 256;
// This copy's number (1..kXNetLocalInstanceMax), or 0 when the mode is off.
uint32_t XNetLocalInstance();
// Port offset of copy `instance` (0 for copy 1 and when the mode is off).
uint16_t XNetLocalPortOffset(uint32_t instance);
// The copy a guest address names (127.0.88.M or 0.255.88.M), else 0.
uint32_t XNetLocalInstanceFromGuestAddr(uint32_t guest_addr_host_order);
// True for this Mac's own LAN address or the loopback address.
bool XNetIsLocalHostAddr(uint32_t host_ip_host_order);
// True once the title has registered or created a key (secure traffic).
bool XNetHasKeys();
// A guest packet arrived from secure peer `guest_addr` (0.x.y.z): the first
// time, the networking version check asks that peer for its version
// (xnet_protocol.h). Cheap after that.
void XNetNotePeerTraffic(uint32_t guest_addr_host_order);
// A secure game datagram to (outbound) or from peer `guest_addr`: starts the
// version check like XNetNotePeerTraffic, counts toward the peer's game
// session (when a version difference is shown), and returns false when
// --xnet_version_mismatch=refuse drops it.
bool XNetFilterPeerDatagram(uint32_t guest_addr_host_order, bool outbound);
// --xnet_title_isolation (System Link networking v2, xnet_protocol.h): the
// title ID every outgoing game datagram's tag carries (the running title's),
// this process's random sender ID and the next sequence number.
uint32_t XNetGameTagTitle();
uint32_t XNetGameTagSender();
uint32_t XNetNextGameTagSequence();
// A game socket on host port `own_port` dropped a datagram without a game tag
// from `src`:`src_port` (host order): logged once per sender; an older
// macXenos is asked for its version, and told about (once) when it is one.
void XNetNoteUntaggedDatagram(uint32_t src_host_order, uint16_t src_port,
                              uint16_t own_port);
// The title broadcast a System Link datagram (discovery). With
// --xnet_title_isolation, at most every 30 s (10 times per process) this
// asks every macXenos on the LAN for its version with a broadcast hello:
// an older copy that answers (its QoS port is open, as on a hosting copy)
// can't play with this one, and the player is told.
void XNetNoteGameBroadcast();
// A game socket dropped another title's datagram from `src`: logged once per
// sender and title.
void XNetNoteOtherTitleDatagram(uint32_t src_host_order, uint32_t title_id);
// XSessionCreate (host or joiner) with its XSESSION_INFO: the session's
// key exchange key counts as registered with XNet (--xnet_session_keys).
void XNetNoteSessionKey(const uint8_t* session_info);
// XSessionDelete: drops the key of the most recent live session again if
// only the session had registered it.
void XNetForgetSessionKey();
// A title's send (or connect) to host address `dst` failed with host errno
// `error`: EHOSTUNREACH to a LAN address may mean macOS Local Network access
// is off for macXenos; this checks, off the caller's thread, and tells the
// player once per session (xnet_local_network.h, --xnet_local_network_notice).
void XNetNoteLanSendFailure(int error, uint32_t dst_host_order, uint16_t port);

// --log_input_census: logs each new (api, args, result, guest caller) tuple
// once, and per-tuple call counts every 5 s.
void InputCensusNote(const char* api, uint32_t a, uint32_t b, uint32_t c,
                     uint32_t result);

// Registration functions, one per file.
#define XE_MODULE_EXPORT_GROUP(m, n)                                  \
  void Register##n##Exports(xe::cpu::ExportResolver* export_resolver, \
                            KernelState* kernel_state);
#include "xam_module_export_groups.inc"
#undef XE_MODULE_EXPORT_GROUP

}  // namespace xam
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_XAM_XAM_PRIVATE_H_
