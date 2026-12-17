# src/xenia/CMakeLists.txt - Master file for all xenia modules.

# xenia-core (this directory's own sources)
add_library(xenia-core STATIC)
file(GLOB _core_sources   "${CMAKE_CURRENT_SOURCE_DIR}/*.h"
  "${CMAKE_CURRENT_SOURCE_DIR}/*.cc"
)
target_sources(xenia-core PRIVATE ${_core_sources})
target_link_libraries(xenia-core PUBLIC fmt xenia-base)
xe_target_defaults(xenia-core)

# All subdirectories
add_subdirectory(base)
add_subdirectory(cpu)
if(XE_TARGET_X86_64)
  add_subdirectory(cpu/backend/x64)
endif()
if(XE_TARGET_AARCH64)
  add_subdirectory(cpu/backend/a64)
endif()
add_subdirectory(apu)
add_subdirectory(apu/nop)
add_subdirectory(gpu)
add_subdirectory(gpu/null)
# Vulkan/MoltenVK backend is opt-in on macOS (-DXENIA_GPU_VULKAN=ON).
if(XENIA_GPU_VULKAN)
  add_subdirectory(gpu/vulkan)
endif()
add_subdirectory(hid)
add_subdirectory(hid/nop)
add_subdirectory(hid/portal)
add_subdirectory(hid/scripted)
add_subdirectory(kernel)
add_subdirectory(patcher)
add_subdirectory(ui)
if(XENIA_GPU_VULKAN)
  add_subdirectory(ui/vulkan)
endif()
if(APPLE AND XENIA_GPU_METAL)
  add_subdirectory(ui/metal)
endif()
add_subdirectory(vfs)
add_subdirectory(debug/ui)
add_subdirectory(app/discord)
add_subdirectory(app)

# SDL-based modules. On macOS, SDL3 is built from the vendored submodule
# (third_party/CMakeLists.txt) so these provide real audio + joystick.
add_subdirectory(apu/sdl)
add_subdirectory(helper/sdl)
add_subdirectory(hid/sdl)
add_subdirectory(hid/keyboard)

# Platform-conditional modules
if(APPLE)
  add_subdirectory(apu/coreaudio)
endif()
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  add_subdirectory(apu/alsa)
endif()
