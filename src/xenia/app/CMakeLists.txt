# src/xenia/app/CMakeLists.txt - Main macXenos executable.

add_executable(xenia-app)

set_target_properties(xenia-app PROPERTIES OUTPUT_NAME "macXenos")

# Main source
target_sources(xenia-app PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/xenia_main.cc
)

# Other app sources (emulator_window, profile_dialogs, etc.)
xe_platform_sources(xenia-app ${CMAKE_CURRENT_SOURCE_DIR})

# Platform-specific entry points
if(APPLE)
  # macOS: Cocoa entry (windowed_app_main_mac.cc) + a non-GTK AVX check, instead
  # of the GTK-coupled posix files.
  target_sources(xenia-app PRIVATE
    ${PROJECT_SOURCE_DIR}/src/xenia/base/main_init_mac.cc
    ${PROJECT_SOURCE_DIR}/src/xenia/ui/windowed_app_main_mac.cc
  )
  # The default x86_64 __PAGEZERO is 4 GB, which makes the entire sub-4 GB
  # address space unmappable - including the x64 code cache's fixed ranges
  # (indirection table 0x80000000, generated code 0xA0000000/0xB0000000).
  # Shrink __PAGEZERO so those ranges can be mapped (also relocates __TEXT).
  # arm64 must NOT shrink it: macOS 26 SIGKILLs any sub-default __PAGEZERO, so
  # the a64 code cache is relocated above 4 GB instead (64-bit indirection
  # table; see code_cache_base.h / a64_backend.cc).
  if(NOT XE_TARGET_AARCH64)
    target_link_options(xenia-app PRIVATE -Wl,-pagezero_size,0x1000)
  endif()
  if(XE_TARGET_X86_64)
    # The AVX check must run on non-AVX CPUs, so don't build it with AVX.
    set_source_files_properties(
      ${PROJECT_SOURCE_DIR}/src/xenia/base/main_init_mac.cc
      PROPERTIES COMPILE_OPTIONS "-msse2;-mno-avx"
    )
  endif()
else()
  target_sources(xenia-app PRIVATE
    ${PROJECT_SOURCE_DIR}/src/xenia/base/main_init_posix.cc
    ${PROJECT_SOURCE_DIR}/src/xenia/ui/windowed_app_main_posix.cc
  )
  if(XE_TARGET_X86_64)
    set_source_files_properties(
      ${PROJECT_SOURCE_DIR}/src/xenia/base/main_init_posix.cc
      PROPERTIES COMPILE_OPTIONS "-msse2;-mno-avx"
    )
  endif()
endif()

target_compile_definitions(xenia-app PRIVATE
  XBYAK_NO_OP_NAMES
  XBYAK_ENABLE_OMITTED_OPERAND
)

# Core libraries (all platforms)
target_link_libraries(xenia-app PRIVATE
  xenia-apu
  xenia-apu-nop
  xenia-base
  xenia-core
  xenia-cpu
  xenia-gpu
  xenia-gpu-null
  xenia-hid
  xenia-hid-nop
  xenia-hid-scripted
  xenia-kernel
  xenia-patcher
  xenia-ui
  xenia-vfs
  # Third-party
  aes_128
  capstone
  fmt
  dxbc
  discord-rpc
  imgui
  libavcodec
  libavutil
  mspack
  snappy
  xxhash
)

# Vulkan/SPIR-V backend (opt-in on macOS via -DXENIA_GPU_VULKAN=ON).
if(XENIA_GPU_VULKAN)
  target_link_libraries(xenia-app PRIVATE
    xenia-gpu-vulkan
    xenia-ui-vulkan
    glslang-spirv
  )
endif()

# Native Metal backend (Apple only, default ON).
if(APPLE AND XENIA_GPU_METAL)
  target_link_libraries(xenia-app PRIVATE xenia-gpu-metal-backend)
endif()

# Non-Android specific
target_link_libraries(xenia-app PRIVATE
  xenia-app-discord
  xenia-debug-ui
)
# Native CoreAudio backend (Apple only, default on macOS; SDL kept as fallback).
if(APPLE)
  target_link_libraries(xenia-app PRIVATE xenia-apu-coreaudio)
endif()

# SDL audio/input. On macOS SDL3 is built from the vendored submodule, so the
# app links the SDL modules on all desktop platforms (audio is registered;
# SDL HID remains unregistered on macOS until input is wired separately).
target_link_libraries(xenia-app PRIVATE
  xenia-apu-sdl
  xenia-helper-sdl
  xenia-hid-sdl
  xenia-hid-keyboard
)

# Architecture-specific backend
if(XE_TARGET_X86_64)
  target_link_libraries(xenia-app PRIVATE xenia-cpu-backend-x64)
elseif(XE_TARGET_AARCH64)
  target_link_libraries(xenia-app PRIVATE xenia-cpu-backend-a64)
endif()

# Platform-specific libraries
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  target_link_libraries(xenia-app PRIVATE
    xenia-apu-alsa
    X11
    xcb
    X11-xcb
    SDL2
  )
endif()

xe_target_defaults(xenia-app)

if(APPLE)
  # The x64 JIT executes generated code from a private MAP_JIT region (see
  # CodeCacheBase::Initialize); macOS only permits executing such memory when
  # the binary is codesigned with the JIT entitlements. Ad-hoc sign every build
  # so the code cache is executable (without this the guest faults with
  # EXC_BAD_ACCESS code=2 on its first generated instruction).
  add_custom_command(TARGET xenia-app POST_BUILD
    COMMAND codesign -s - --entitlements
            ${CMAKE_CURRENT_SOURCE_DIR}/xenia.entitlements --force
            $<TARGET_FILE:xenia-app>
    COMMENT "Ad-hoc signing macXenos with JIT entitlements"
  )
endif()

# Built-in per-title configs (docs/game_configs/<title id>.config.toml) are
# read from game_configs/ beside the binary (config::LoadGameConfig); the
# bundle packager copies the same folder into Contents/Resources. A target of
# its own that runs on every build, like the blades below: a new or edited
# config alone does not relink the binary, so a POST_BUILD step skipped it.
add_custom_target(xenia-app-game-configs ALL
  COMMAND ${CMAKE_COMMAND} -E remove_directory "$<TARGET_FILE_DIR:xenia-app>/game_configs"
  COMMAND ${CMAKE_COMMAND} -E copy_directory "${CMAKE_SOURCE_DIR}/docs/game_configs" "$<TARGET_FILE_DIR:xenia-app>/game_configs"
  COMMENT "Copying built-in per-title configs")
add_dependencies(xenia-app xenia-app-game-configs)

# Built-in game patches (docs/game_patches/*.patch.toml), read by PatchDB from
# game_patches/ beside the binary or Contents/Resources/game_patches/ ahead of
# the storage root's patches/ folder.
add_custom_target(xenia-app-game-patches ALL
  COMMAND ${CMAKE_COMMAND} -E remove_directory "$<TARGET_FILE_DIR:xenia-app>/game_patches"
  COMMAND ${CMAKE_COMMAND} -E copy_directory "${CMAKE_SOURCE_DIR}/docs/game_patches" "$<TARGET_FILE_DIR:xenia-app>/game_patches"
  COMMENT "Copying built-in game patches")
add_dependencies(xenia-app xenia-app-game-patches)

# The Preferences blades (blades_model.cc reads and writes JSON; the overlay
# hosts the page in WebKit).
target_include_directories(xenia-app PRIVATE
  ${PROJECT_SOURCE_DIR}/third_party/rapidjson/include)
if(APPLE)
  target_link_libraries(xenia-app PRIVATE "-framework WebKit"
                                          "-framework GameController"
                                          "-framework ImageIO"
                                          "-framework UniformTypeIdentifiers"
                                          z)
  # The page is built from src/xenia/app/blades_ui (npm run build) into its
  # dist/, which is checked in so building the app needs no Node. It is read
  # from blades/ beside the binary; the bundle packager copies the same folder
  # into Contents/Resources.
  # A target of its own that runs on every build: a rebuilt page alone does
  # not relink the binary, so a POST_BUILD step would leave the old page.
  # Beside it, the third-party notices the page shows under About >
  # Acknowledgements (docs/acknowledgements/manifest.json). Lenient here: a
  # development build may lack Sparkle; package_mac.sh collects them strictly.
  set(_ack_extra_args)
  if(XENIA_GPU_VULKAN)
    list(APPEND _ack_extra_args --with-vulkan)
  endif()
  add_custom_target(xenia-app-blades ALL
    COMMAND ${CMAKE_COMMAND} -E remove_directory "$<TARGET_FILE_DIR:xenia-app>/blades"
    COMMAND ${CMAKE_COMMAND} -E copy_directory "${CMAKE_CURRENT_SOURCE_DIR}/blades_ui/dist" "$<TARGET_FILE_DIR:xenia-app>/blades"
    # The menus' and dialogs' <code>.lproj tables (blades_ui/tools/native-strings.mjs),
    # beside the binary, where an unbundled binary's main bundle looks.
    COMMAND ${CMAKE_COMMAND} -E copy_directory "${CMAKE_CURRENT_SOURCE_DIR}/localization" "$<TARGET_FILE_DIR:xenia-app>"
    COMMAND "${Python3_EXECUTABLE}" "${PROJECT_SOURCE_DIR}/tools/build/collect_licenses.py"
            --out "$<TARGET_FILE_DIR:xenia-app>/blades/acknowledgements.json"
            --sparkle-dir "${PROJECT_BINARY_DIR}/sparkle/Sparkle-2.10.0/x"
            ${_ack_extra_args}
    COMMENT "Copying the Preferences blades")
  add_dependencies(xenia-app xenia-app-blades)
endif()

# Storage and save migration (storage_migration_mac.cc).
if(APPLE AND XENIA_BUILD_TESTS)
  set(CMAKE_FOLDER "tests")
  add_subdirectory(testing)
endif()
