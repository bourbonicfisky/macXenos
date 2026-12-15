// Released under the BSD license. See LICENSE in the root for details.

#include "third_party/catch/include/catch.hpp"
#include "xenia/kernel/util/shim_utils.h"

namespace xe::kernel::xam {

dword_result_t XamAvatarGetMetadataSignedOutProfileCount_entry(
    lpdword_t profile_count_ptr, pointer_t<XAM_OVERLAPPED> overlapped_ptr);

TEST_CASE("Signed-out avatar count overwrites stale guest memory",
          "[kernel][avatar]") {
  uint32_t count = 0xBCBCBCBC;
  const uint32_t result =
      XamAvatarGetMetadataSignedOutProfileCount_entry(&count, nullptr);
  REQUIRE(result == X_STATUS_SUCCESS);
  REQUIRE(count == 0);
}

}  // namespace xe::kernel::xam
