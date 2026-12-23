// Copyright 2026 Xenia Canary. Released under the BSD license (see LICENSE).
#pragma once

#include "xenia/app/game_art.h"

namespace xe {
namespace app {

// GameArt's download from x360db (github.com/xenia-manager/x360db): one
// picture by title ID. The title ID is all that is sent.
GameArt::Result DownloadGameArt(uint32_t title_id, const char* kind,
                                std::vector<uint8_t>* jpeg);

}  // namespace app
}  // namespace xe
