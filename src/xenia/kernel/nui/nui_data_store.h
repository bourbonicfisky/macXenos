/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2026 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

#ifndef XENIA_KERNEL_NUI_NUI_DATA_STORE_H_
#define XENIA_KERNEL_NUI_NUI_DATA_STORE_H_

#include <cstdint>
#include <filesystem>
#include <mutex>
#include <string>
#include <vector>

namespace xe {
namespace kernel {
namespace nui {

// Persistent store for Kinect titles' identity (Kinect ID) runtime blobs:
// named identity databases ("NuiIdentity"), per-profile identity cache,
// per-profile biometric data, and system enrollment bindings.
class NuiDataStore {
 public:
  enum class Kind {
    kNamed,
    kProfileCache,
    kProfileBiometric,
    kSystem,
  };

  explicit NuiDataStore(std::filesystem::path root) : root_(std::move(root)) {}

  bool Read(Kind kind, const std::string& key, uint64_t& version_out,
            std::vector<uint8_t>& data_out);
  bool Write(Kind kind, const std::string& key, uint64_t version,
             const uint8_t* data, size_t size);
  void Delete(Kind kind, const std::string& key);

  static std::string ProfileKey(uint64_t xuid);

 private:
  std::filesystem::path PathFor(Kind kind, const std::string& key) const;

  std::filesystem::path root_;
  std::mutex mutex_;
};

}  // namespace nui
}  // namespace kernel
}  // namespace xe

#endif  // XENIA_KERNEL_NUI_NUI_DATA_STORE_H_
