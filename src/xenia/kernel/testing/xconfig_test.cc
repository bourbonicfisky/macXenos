/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 macXenos Contributors. All rights reserved.                 *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#include <array>
#include <cstdio>
#include <filesystem>

#include "third_party/catch/include/catch.hpp"
#include "xenia/base/filesystem.h"
#include "xenia/kernel/xconfig.h"

namespace xe {
namespace kernel {
namespace {

bool IsXbox360Oui(const std::array<uint8_t, 6>& mac) {
  static constexpr std::array<std::array<uint8_t, 3>, 5> kOuis = {{
      {0x00, 0x12, 0x5A},
      {0x00, 0x1D, 0xD8},
      {0x00, 0x22, 0x48},
      {0x00, 0x25, 0xAE},
      {0x7C, 0xED, 0x8D},
  }};
  for (const auto& oui : kOuis) {
    if (mac[0] == oui[0] && mac[1] == oui[1] && mac[2] == oui[2]) {
      return true;
    }
  }
  return false;
}

std::filesystem::path MakeTempXConfigPath(const char* tag) {
  std::filesystem::path dir =
      std::filesystem::temp_directory_path() / "xenia_xconfig_test";
  std::filesystem::create_directories(dir);
  std::filesystem::path path = dir / (std::string(tag) + ".bin");
  std::error_code ec;
  std::filesystem::remove(path, ec);
  return path;
}

TEST_CASE("XConfig generates valid random Xbox 360 console MAC addresses",
          "[kernel][xconfig]") {
  const auto mac1 = XConfig::GenerateConsoleMacAddress();
  const auto mac2 = XConfig::GenerateConsoleMacAddress();
  REQUIRE_FALSE(XConfig::IsZeroMacAddress(mac1));
  REQUIRE_FALSE(XConfig::IsZeroMacAddress(mac2));
  REQUIRE(IsXbox360Oui(mac1));
  REQUIRE(IsXbox360Oui(mac2));
  // Unicast bit must be 0.
  REQUIRE((mac1[0] & 0x01) == 0);
  REQUIRE((mac2[0] & 0x01) == 0);
  REQUIRE(mac1 != mac2);
}

TEST_CASE("XConfig assigns MAC on first launch and backfills legacy zero MAC",
          "[kernel][xconfig]") {
  SECTION("Fresh xconfig.bin gets a persisted Xbox 360 MAC") {
    const auto path = MakeTempXConfigPath("fresh");
    std::array<uint8_t, 6> first_mac{};
    {
      XConfig cfg(path);
      first_mac = cfg.GetXConfig()->secured.mac_address;
      REQUIRE_FALSE(XConfig::IsZeroMacAddress(first_mac));
      REQUIRE(IsXbox360Oui(first_mac));

      // Resetting console defaults preserves the assigned console MAC.
      cfg.SetDefaults();
      REQUIRE(cfg.GetXConfig()->secured.mac_address == first_mac);
    }
    // Reloading reads the exact same persisted MAC.
    {
      XConfig reloaded(path);
      REQUIRE(reloaded.GetXConfig()->secured.mac_address == first_mac);
    }
    std::error_code ec;
    std::filesystem::remove(path, ec);
  }

  SECTION("Legacy xconfig.bin with 00:00:00:00:00:00 is upgraded and saved") {
    const auto path = MakeTempXConfigPath("legacy_zero");
    XConfigData legacy{};
    legacy.secured.av_region = X_AV_REGION::NTSCM;
    REQUIRE(XConfig::IsZeroMacAddress(legacy.secured.mac_address));
    FILE* f = xe::filesystem::OpenFile(path, "wb");
    REQUIRE(f != nullptr);
    REQUIRE(fwrite(&legacy, sizeof(XConfigData), 1, f) == 1);
    fclose(f);

    std::array<uint8_t, 6> upgraded_mac{};
    {
      XConfig cfg(path);
      upgraded_mac = cfg.GetXConfig()->secured.mac_address;
      REQUIRE_FALSE(XConfig::IsZeroMacAddress(upgraded_mac));
      REQUIRE(IsXbox360Oui(upgraded_mac));
      // Other fields remain intact.
      REQUIRE(cfg.GetXConfig()->secured.av_region == X_AV_REGION::NTSCM);
    }
    {
      XConfig reloaded(path);
      REQUIRE(reloaded.GetXConfig()->secured.mac_address == upgraded_mac);
    }
    std::error_code ec;
    std::filesystem::remove(path, ec);
  }
}

}  // namespace
}  // namespace kernel
}  // namespace xe
