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
