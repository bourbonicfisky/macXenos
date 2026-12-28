/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Texture pack folder names and the texture review file.

#include <sstream>
#include <string>
#include <unordered_map>

#include "third_party/catch/include/catch.hpp"
#include "xenia/gpu/metal/metal_texture_pack.h"
#include "xenia/gpu/metal/metal_texture_review.h"

namespace xe::gpu::metal {

TEST_CASE("Texture pack folders carry one title ID", "[texture_pack]") {
  CHECK(PackTitle("Ultra Street Fighter IV [434307FC]") == 0x434307FC);
  CHECK(PackTitle("renamed [434307fc] title") == 0x434307FC);
  for (const char* name :
       {"434307FC", "[434307FG]", "[434307FC][454109C1]", "[434307FC]]",
        "[434307F]", "[434307FC"}) {
    CAPTURE(name);
    CHECK_FALSE(PackTitle(name));
  }
}

TEST_CASE("Texture pack names stay inside the pack folder", "[texture_pack]") {
  CHECK(PackComponent("sharp-2x"));
  for (const char* name : {"", "..", ".", "../pack", "a/b", "a\\b"}) {
    CAPTURE(name);
    CHECK_FALSE(PackComponent(name));
  }
}

TEST_CASE("Texture IDs cover chains that stop short of 1x1", "[texture_pack]") {
  auto source = [](uint32_t levels) {
    const uint32_t header[8] = {0x31544558, 1, 1024, 512, levels, 18, 0x688, 0};
    std::vector<uint8_t> data(sizeof(header));
    std::memcpy(data.data(), header, sizeof(header));
    for (uint32_t l = 0; l < levels; ++l) {
      const size_t w = std::max(1u, 1024u >> l), h = std::max(1u, 512u >> l);
      data.resize(data.size() + (w + 3) / 4 * ((h + 3) / 4) * 8, uint8_t(l));
    }
    return data;
  };
  for (uint32_t levels : {1u, 2u, 8u, 11u}) {
    CHECK(!PackCanonicalBytes(source(levels)).empty());
  }
  CHECK(PackCanonicalBytes(source(0)).empty());
  CHECK(PackCanonicalBytes(source(12)).empty());
}

TEST_CASE("Texture review files are all or nothing", "[texture_pack]") {
  std::unordered_map<std::string, TextureReviewEntry> result;
  auto parse = [&](const std::string& text) {
    std::istringstream in(text);
    return ParseTextureReview(in, "55530884", result);
  };
  const std::string header = "XET_REVIEW 1 55530884\n";
  const std::string a(32, 'a'), b(32, 'b');
  const std::string row = a + " 2 " + b + "\n";
  REQUIRE(parse(header + row));
  CHECK(result.size() == 1);
  for (const std::string& bad :
       {"XET_REVIEW 1 454109C1\n" + row, header + row + row,
        header + "../bad 2 garbage\n", header + a + " 3 " + b + "\n"}) {
    CAPTURE(bad);
    CHECK_FALSE(parse(bad));
    CHECK(result.empty());
  }
  std::string rows = header;
  for (uint32_t i = 0; i < 128; ++i) {
    std::string id = a;
    id[0] = "0123456789abcdef"[i / 16];
    id[1] = "0123456789abcdef"[i % 16];
    rows += id + " 0 " + b + "\n";
  }
  CHECK(parse(rows));
  CHECK(result.size() == 128);
  CHECK_FALSE(parse(rows + "80" + a.substr(2) + " 0 " + b + "\n"));
  CHECK(result.empty());
}

}  // namespace xe::gpu::metal
