// Experimental PNG texture packs. BSD license; see LICENSE.
#ifndef XENIA_GPU_METAL_METAL_TEXTURE_PACK_H_
#define XENIA_GPU_METAL_METAL_TEXTURE_PACK_H_
#include <algorithm>
#include <array>
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <string>
#include <vector>
namespace xe::gpu::metal {
inline bool PackComponent(const std::string& s) {
  return !s.empty() && s != "." && s != ".." &&
         s.find_first_of("/\\:") == std::string::npos;
}
inline std::string SanitizePackTitleName(const std::string& raw) {
  std::string out;
  out.reserve(std::min<size_t>(raw.size(), 96));
  bool prev_space = true;
  for (unsigned char ch : raw) {
    if (ch < 0x20 || ch == 0x7F) continue;
    const bool forbidden = ch == '/' || ch == '\\' || ch == ':' || ch == '*' ||
                           ch == '?' || ch == '"' || ch == '<' || ch == '>' ||
                           ch == '|' || ch == '[' || ch == ']';
    const char mapped = forbidden ? ' ' : char(ch);
    if (mapped == ' ' || mapped == '\t') {
      if (!prev_space) {
        out.push_back(' ');
        prev_space = true;
      }
    } else {
      out.push_back(mapped);
      prev_space = false;
    }
    if (out.size() >= 96) break;
  }
  while (!out.empty() && (out.back() == ' ' || out.back() == '.')) {
    out.pop_back();
  }
  while (!out.empty() && (out.front() == ' ' || out.front() == '.')) {
    out.erase(out.begin());
  }
  return out;
}
inline std::string FormatPackTitleHex(uint32_t title) {
  char buf[16];
  std::snprintf(buf, sizeof(buf), "%08X", title);
  return std::string(buf);
}
inline std::string FormatPackTitleFolder(uint32_t title,
                                         const std::string& title_name) {
  const std::string hex = FormatPackTitleHex(title);
  const std::string clean = SanitizePackTitleName(title_name);
  if (clean.empty()) {
    return hex + " [" + hex + "]";
  }
  std::string upper_clean = clean;
  std::transform(upper_clean.begin(), upper_clean.end(), upper_clean.begin(),
                 [](unsigned char c) { return char(std::toupper(c)); });
  if (upper_clean == hex) {
    return hex + " [" + hex + "]";
  }
  return clean + " [" + hex + "]";
}
inline uint32_t PackTitle(const std::string& s) {
  auto a = s.find('['), b = s.find(']');
  if (a == std::string::npos || b != a + 9 ||
      s.find('[', a + 1) != std::string::npos ||
      s.find(']', b + 1) != std::string::npos) return 0;
  uint32_t value = 0;
  for (size_t i = a + 1; i < b; ++i) {
    char c = s[i];
    unsigned n = c >= '0' && c <= '9' ? c - '0' :
                 c >= 'a' && c <= 'f' ? c - 'a' + 10 :
                 c >= 'A' && c <= 'F' ? c - 'A' + 10 : 16;
    if (n == 16) return 0;
    value = (value << 4) | n;
  }
  return value;
}
inline std::filesystem::path ResolveOrUpgradePackTitleFolder(
    const std::filesystem::path& root, uint32_t title,
    const std::string& title_name, bool* ambiguous_out = nullptr) {
  if (ambiguous_out) *ambiguous_out = false;
  if (root.empty() || !title) return {};
  const std::string preferred_name = FormatPackTitleFolder(title, title_name);
  const std::string hex = FormatPackTitleHex(title);
  const std::string fallback_name = hex + " [" + hex + "]";
  std::error_code ec;
  std::filesystem::path found;
  size_t matches = 0;
  std::filesystem::directory_iterator it(root, ec), end;
  for (; !ec && it != end; it.increment(ec)) {
    if (it->is_directory(ec) &&
        PackTitle(it->path().filename().string()) == title) {
      ++matches;
      found = it->path();
    }
  }
  if (matches > 1) {
    if (ambiguous_out) *ambiguous_out = true;
    return {};
  }
  if (!found.empty()) {
    // Automatically upgrade legacy "TITLEID [TITLEID]" folder names to
    // "Game Name [TITLEID]" once we know the game's display name.
    std::string existing_upper = found.filename().string();
    std::transform(existing_upper.begin(), existing_upper.end(),
                   existing_upper.begin(),
                   [](unsigned char c) { return char(std::toupper(c)); });
    if (existing_upper == fallback_name && preferred_name != fallback_name) {
      const auto preferred = root / preferred_name;
      std::error_code rename_ec;
      if (!std::filesystem::exists(preferred, rename_ec)) {
        std::filesystem::rename(found, preferred, rename_ec);
        if (!rename_ec) return preferred;
      }
    }
    return found;
  }
  return root / preferred_name;
}
// Canonicalization is only for external pack identity, never rendering data.
inline std::vector<uint8_t> PackCanonicalBytes(const std::vector<uint8_t>& source) {
  if (source.size() < 32) return {};
  auto word = [&](size_t offset) {
    uint32_t v = 0;
    for (unsigned b = 0; b < 4; ++b) v |= uint32_t(source[offset + b]) << (8 * b);
    return v;
  };
  uint32_t w = word(8), h = word(12), levels = word(16), format = word(20);
  if (word(0) != 0x31544558 || word(4) != 1 || word(24) != 0x688 || word(28) ||
      w < 64 || w > 2048 || h < 64 || h > 2048 || (levels != 1 && ((w & (w - 1)) ||
      (h & (h - 1)))) || (format != 18 && format != 19 && format != 20)) return {};
  uint32_t full_levels = 0;
  for (uint32_t n = std::max(w, h); n; n >>= 1) ++full_levels;
  // Unreal Engine 3 stops its chains a few levels short of 1x1.
  if (!levels || levels > full_levels) {
    return {};
  }
  const uint32_t bpb = format == 18 ? 8 : 16;
  size_t expected = 32;
  for (uint32_t l = 0; l < levels; ++l)
    expected += size_t((std::max(1u, w >> l) + 3) / 4) *
                ((std::max(1u, h >> l) + 3) / 4) * bpb;
  if (source.size() != expected) return {};
  constexpr char domain[] = "macxenos-texture-bc-v1";
  std::vector<uint8_t> data(domain, domain + sizeof(domain)); // Includes NUL.
  data.insert(data.end(), source.begin(), source.end());
  size_t offset = sizeof(domain) + 32;
  for (uint32_t l = 0; l < levels; ++l) {
    uint32_t mw = std::max(1u, w >> l), mh = std::max(1u, h >> l);
    uint32_t bw = (mw + 3) / 4, bh = (mh + 3) / 4;
    if ((mw % 4) || (mh % 4)) {
      for (uint32_t by = 0; by < bh; ++by) for (uint32_t bx = 0; bx < bw; ++bx) {
        size_t block = offset + (size_t(by) * bw + bx) * bpb;
        uint32_t color = 0, color_used = 0, alpha_used = 0;
        uint64_t alpha = 0;
        for (unsigned i = 0; i < 4; ++i) color |= uint32_t(data[block + bpb - 4 + i]) << (8 * i);
        if (format == 20)
          for (unsigned i = 0; i < 6; ++i) alpha |= uint64_t(data[block + 2 + i]) << (8 * i);
        for (uint32_t y = 0; y < 4; ++y) for (uint32_t x = 0; x < 4; ++x) {
          if (bx * 4 + x >= mw || by * 4 + y >= mh) continue;
          unsigned pixel = y * 4 + x;
          color_used |= 1u << ((color >> (2 * pixel)) & 3);
          alpha_used |= 1u << ((alpha >> (3 * pixel)) & 7);
        }
        // Direct endpoint-only selection makes the other endpoint irrelevant.
        if (color_used == 1 || color_used == 2) {
          size_t selected = block + bpb - 8 + (color_used == 2 ? 2 : 0);
          size_t unused = block + bpb - 8 + (color_used == 1 ? 2 : 0);
          data[unused] = data[selected]; data[unused + 1] = data[selected + 1];
        }
        if (format == 20) {
          if (alpha_used == 1) data[block + 1] = data[block];
          if (alpha_used == 2) data[block] = data[block + 1];
        }
        for (uint32_t y = 0; y < 4; ++y) for (uint32_t x = 0; x < 4; ++x) {
          if (bx * 4 + x < mw && by * 4 + y < mh) continue;
          uint32_t pixel = y * 4 + x;
          auto clear = [&](size_t start, uint32_t bits) {
            for (uint32_t bit = pixel * bits; bit < (pixel + 1) * bits; ++bit)
              data[start + bit / 8] &= uint8_t(~(1u << (bit % 8)));
          };
          clear(block + bpb - 4, 2);
          if (format == 20) clear(block + 2, 3);
          if (format == 19) clear(block, 4);
        }
      }
    }
    offset += size_t(bw) * bh * bpb;
  }
  return data;
}
// Decode tightly packed, endian-correct BC1/BC2/BC3 blocks. RGBA components remain
// independent; no color-space or premultiplication conversion is performed.
// External alias for an enhanced top image; live lower mips remain authoritative.
inline std::vector<uint8_t> PackTopBytes(const std::vector<uint8_t>& source) {
  if (PackCanonicalBytes(source).empty()) return {};
  auto word = [&](size_t offset) { uint32_t value = 0; for (unsigned i=0;i<4;++i) value |= uint32_t(source[offset+i]) << (8*i); return value; };
  const size_t size = size_t((word(8)+3)/4) * ((word(12)+3)/4) * (word(20)==18 ? 8 : 16);
  constexpr char domain[] = "macxenos-texture-bc-top-v1";
  std::vector<uint8_t> out(domain, domain+sizeof(domain));
  out.insert(out.end(),source.begin(),source.begin()+32+size);
  for (unsigned i=0;i<4;++i) out[sizeof(domain)+16+i] = i ? 0 : 1;
  return out;
}

inline void PackDecodeBCFormat(const uint8_t* src, uint32_t w, uint32_t h,
                               uint32_t format, uint8_t* dst) {
  const bool bc2 = (format == 19);
  const bool bc3 = (format == 20);
  const bool has_alpha_block = bc2 || bc3;
  const uint32_t bpb = has_alpha_block ? 16u : 8u;
  for (uint32_t by = 0; by < (h + 3) / 4; ++by) {
    for (uint32_t bx = 0; bx < (w + 3) / 4; ++bx) {
      const uint8_t* block = src + (by * ((w + 3) / 4) + bx) * bpb;
      const uint8_t* color = block + (has_alpha_block ? 8 : 0);
      uint16_t c0 = color[0] | uint16_t(color[1]) << 8;
      uint16_t c1 = color[2] | uint16_t(color[3]) << 8;
      std::array<std::array<uint8_t, 4>, 4> c{};
      auto unpack = [](uint16_t v) -> std::array<uint8_t, 4> {
        unsigned r = v >> 11, g = (v >> 5) & 63, b = v & 31;
        return {uint8_t((r << 3) | (r >> 2)), uint8_t((g << 2) | (g >> 4)),
                uint8_t((b << 3) | (b >> 2)), 255};
      };
      c[0] = unpack(c0); c[1] = unpack(c1);
      if (has_alpha_block || c0 > c1) {
        for (int k = 0; k < 3; ++k) {
          c[2][k] = (2 * c[0][k] + c[1][k]) / 3;
          c[3][k] = (c[0][k] + 2 * c[1][k]) / 3;
        }
        c[2][3] = c[3][3] = 255;
      } else {
        for (int k = 0; k < 3; ++k) c[2][k] = (c[0][k] + c[1][k]) / 2;
        c[2][3] = 255;
      }
      std::array<uint8_t, 8> alpha{};
      uint64_t abits = 0;
      if (bc3) {
        alpha[0] = block[0]; alpha[1] = block[1];
        if (alpha[0] > alpha[1]) {
          for (int i = 1; i <= 6; ++i) alpha[i + 1] = ((7 - i) * alpha[0] + i * alpha[1]) / 7;
        } else {
          for (int i = 1; i <= 4; ++i) alpha[i + 1] = ((5 - i) * alpha[0] + i * alpha[1]) / 5;
          alpha[6] = 0; alpha[7] = 255;
        }
        for (int i = 0; i < 6; ++i) abits |= uint64_t(block[2 + i]) << (8 * i);
      } else if (bc2) {
        for (int i = 0; i < 8; ++i) abits |= uint64_t(block[i]) << (8 * i);
      }
      uint32_t bits = uint32_t(color[4]) | uint32_t(color[5]) << 8 |
                      uint32_t(color[6]) << 16 | uint32_t(color[7]) << 24;
      for (uint32_t y = 0; y < 4; ++y) for (uint32_t x = 0; x < 4; ++x) {
        unsigned i = y * 4 + x;
        if (bx * 4 + x >= w || by * 4 + y >= h) continue;
        auto pixel = c[(bits >> (2 * i)) & 3];
        if (bc3) {
          pixel[3] = alpha[(abits >> (3 * i)) & 7];
        } else if (bc2) {
          uint8_t a4 = uint8_t((abits >> (4 * i)) & 0xF);
          pixel[3] = uint8_t((a4 << 4) | a4);
        }
        std::copy(pixel.begin(), pixel.end(), dst + ((by * 4 + y) * w + bx * 4 + x) * 4);
      }
    }
  }
}
}  // namespace xe::gpu::metal
#endif
