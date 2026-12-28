// Reviewed offline texture batches. BSD license; see LICENSE.
#ifndef XENIA_GPU_METAL_METAL_TEXTURE_REVIEW_H_
#define XENIA_GPU_METAL_METAL_TEXTURE_REVIEW_H_
#include <istream>
#include <cstdint>
#include <sstream>
#include <string>
#include <unordered_map>
namespace xe::gpu::metal {
struct TextureReviewEntry { uint32_t policy; std::string payload; };
inline bool TextureReviewHex(const std::string& s, size_t size) {
  return s.size() == size && s.find_first_not_of("0123456789abcdef") == std::string::npos;
}
inline bool ParseTextureReview(std::istream& input, const std::string& title,
    std::unordered_map<std::string, TextureReviewEntry>& result) {
  result.clear();
  std::string line;
  if (!std::getline(input, line) || line != "XET_REVIEW 1 " + title) return false;
  std::unordered_map<std::string, TextureReviewEntry> parsed;
  while (std::getline(input, line)) {
    if (line.size() > 128 || parsed.size() >= 128) return false;
    std::istringstream row(line);
    std::string id, policy, payload, extra;
    if (!(row >> id >> policy >> payload) || (row >> extra) ||
        !TextureReviewHex(id, 32) || !TextureReviewHex(payload, 32) ||
        (policy != "0" && policy != "1" && policy != "2") || parsed.count(id)) return false;
    parsed.emplace(id, TextureReviewEntry{uint32_t(policy[0]-'0'), payload});
  }
  if (!input.eof()) return false;
  result = std::move(parsed);
  return true;
}
}  // namespace xe::gpu::metal
#endif
