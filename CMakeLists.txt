cmake_minimum_required(VERSION 3.20)
if(APPLE)
  # OBJC (plain Objective-C, .m) is needed for the vendored SDL3's CoreAudio/
  # Cocoa backend; without it CMake compiles .m as Objective-C++ and applies the
  # C++ standard flag, which clang rejects ("-std=gnu++2a not allowed with
  # Objective-C"). OBJCXX (.mm) is used by Xenia's own Cocoa glue.
  project(xenia LANGUAGES C CXX OBJC OBJCXX)
  set(CMAKE_OBJCXX_STANDARD 20)
  set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
else()
  project(xenia LANGUAGES C CXX)
endif()

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_C_STANDARD 17)
set(CMAKE_C_STANDARD_REQUIRED ON)

# Detect target architecture.
# - VS generator: CMAKE_GENERATOR_PLATFORM (from -A flag) takes priority.
# - Ninja/Makefiles: CMAKE_SYSTEM_PROCESSOR (set via -DCMAKE_SYSTEM_NAME
#   + -DCMAKE_SYSTEM_PROCESSOR for cross-compile, or auto-detected natively).
if(CMAKE_GENERATOR_PLATFORM)
  if(CMAKE_GENERATOR_PLATFORM STREQUAL "ARM64")
    set(XE_TARGET_AARCH64 TRUE)
    set(XE_TARGET_X86_64 FALSE)
  else()
    set(XE_TARGET_AARCH64 FALSE)
    set(XE_TARGET_X86_64 TRUE)
  endif()
elseif(CMAKE_SYSTEM_PROCESSOR MATCHES "aarch64|ARM64|arm64")
  set(XE_TARGET_AARCH64 TRUE)
  set(XE_TARGET_X86_64 FALSE)
else()
  set(XE_TARGET_AARCH64 FALSE)
  set(XE_TARGET_X86_64 TRUE)
endif()
message(STATUS "Target architecture: XE_TARGET_AARCH64=${XE_TARGET_AARCH64} XE_TARGET_X86_64=${XE_TARGET_X86_64} (CMAKE_SYSTEM_PROCESSOR=${CMAKE_SYSTEM_PROCESSOR})")

# Options
option(XENIA_BUILD_TESTS "Build test suites" OFF)
option(XENIA_BUILD_MISC "Build misc subprojects (trace viewers, shader compiler, vfs-dump, demos)" OFF)
# GPU backends. On Apple, native Metal is the default product backend and
# Vulkan (via MoltenVK) is an opt-in developer comparator.
if(APPLE)
  set(_xenia_gpu_metal_default ON)
  set(_xenia_gpu_vulkan_default OFF)
else()
  set(_xenia_gpu_metal_default OFF)
  set(_xenia_gpu_vulkan_default ON)
endif()
option(XENIA_GPU_METAL "Build the native Metal GPU backend (Apple)" ${_xenia_gpu_metal_default})
if(APPLE AND XENIA_GPU_METAL)
  add_compile_definitions(XE_GPU_METAL=1)
endif()
option(XENIA_GPU_VULKAN "Build the Vulkan GPU backend (macOS via MoltenVK, opt-in comparator)" ${_xenia_gpu_vulkan_default})
if(XENIA_GPU_VULKAN)
  add_compile_definitions(XE_GPU_VULKAN=1)
endif()

# Toggle profiler
add_compile_definitions(XE_OPTION_PROFILING=0)
add_compile_definitions(XE_OPTION_PROFILING_UI=0)

if(XENIA_BUILD_TESTS)
  enable_testing()
  include(${PROJECT_SOURCE_DIR}/third_party/catch/contrib/Catch.cmake)
endif()

# Multi-config generators (VS, Ninja Multi-Config)
get_property(_is_multi_config GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(_is_multi_config)
  set(CMAKE_CONFIGURATION_TYPES "Checked;Debug;Release" CACHE STRING "" FORCE)
endif()

# Custom Checked configuration (ASan + debug runtime)
set(CMAKE_C_FLAGS_CHECKED "${CMAKE_C_FLAGS_DEBUG}" CACHE STRING "" FORCE)
set(CMAKE_CXX_FLAGS_CHECKED "${CMAKE_CXX_FLAGS_DEBUG}" CACHE STRING "" FORCE)
set(CMAKE_EXE_LINKER_FLAGS_CHECKED "${CMAKE_EXE_LINKER_FLAGS_DEBUG}" CACHE STRING "" FORCE)
set(CMAKE_SHARED_LINKER_FLAGS_CHECKED "${CMAKE_SHARED_LINKER_FLAGS_DEBUG}" CACHE STRING "" FORCE)
set(CMAKE_STATIC_LINKER_FLAGS_CHECKED "${CMAKE_STATIC_LINKER_FLAGS_DEBUG}" CACHE STRING "" FORCE)

# Platform name for output paths
if(APPLE)
  set(XE_PLATFORM_NAME "macOS")
else()
  set(XE_PLATFORM_NAME "Linux")
endif()

# Output directories
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/bin/${XE_PLATFORM_NAME}")
set(CMAKE_LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/bin/${XE_PLATFORM_NAME}")
set(CMAKE_ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/obj/${XE_PLATFORM_NAME}")

# Create scratch/ if needed
file(MAKE_DIRECTORY "${PROJECT_SOURCE_DIR}/scratch")

# Python for shader compilation scripts
find_package(Python3 REQUIRED COMPONENTS Interpreter)

# Keep the embedded branch and commit synchronized even when building directly
# with `cmake --build` rather than through xenia-build.py. CMake watches the
# active worktree state below and reruns configuration after commits, checkouts,
# rebases, and resets. The generator preserves version.h's timestamp when its
# contents are unchanged, so ordinary incremental builds remain no-ops.
set(XE_VERSION_HEADER "${CMAKE_BINARY_DIR}/version.h")
set(XE_VERSION_GENERATOR
    "${PROJECT_SOURCE_DIR}/tools/build/generate_version_header.py")
execute_process(
  COMMAND "${Python3_EXECUTABLE}"
          "${XE_VERSION_GENERATOR}"
          --source-root "${PROJECT_SOURCE_DIR}"
          --output "${XE_VERSION_HEADER}"
  RESULT_VARIABLE XE_VERSION_RESULT
)
if(NOT XE_VERSION_RESULT EQUAL 0)
  message(FATAL_ERROR "Failed to generate ${XE_VERSION_HEADER}")
endif()

find_package(Git QUIET)
if(Git_FOUND)
  set(XE_GIT_CONFIGURE_DEPENDS "${XE_VERSION_GENERATOR}")
  # refs/tags: a new release tag changes XE_BUILD_VERSION (git tag writes a
  # loose ref there, which touches the directory).
  foreach(XE_GIT_PATH HEAD logs/HEAD packed-refs refs/tags)
    execute_process(
      COMMAND "${GIT_EXECUTABLE}" -C "${PROJECT_SOURCE_DIR}"
              rev-parse --git-path "${XE_GIT_PATH}"
      OUTPUT_VARIABLE XE_GIT_DEPENDENCY
      OUTPUT_STRIP_TRAILING_WHITESPACE
      ERROR_QUIET
      RESULT_VARIABLE XE_GIT_PATH_RESULT
    )
    if(XE_GIT_PATH_RESULT EQUAL 0)
      get_filename_component(
        XE_GIT_DEPENDENCY "${XE_GIT_DEPENDENCY}" ABSOLUTE
        BASE_DIR "${PROJECT_SOURCE_DIR}"
      )
      if(EXISTS "${XE_GIT_DEPENDENCY}")
        list(APPEND XE_GIT_CONFIGURE_DEPENDS "${XE_GIT_DEPENDENCY}")
      endif()
    endif()
  endforeach()

  execute_process(
    COMMAND "${GIT_EXECUTABLE}" -C "${PROJECT_SOURCE_DIR}"
            symbolic-ref -q HEAD
    OUTPUT_VARIABLE XE_GIT_HEAD_REF
    OUTPUT_STRIP_TRAILING_WHITESPACE
    ERROR_QUIET
    RESULT_VARIABLE XE_GIT_HEAD_REF_RESULT
  )
  if(XE_GIT_HEAD_REF_RESULT EQUAL 0 AND XE_GIT_HEAD_REF)
    execute_process(
      COMMAND "${GIT_EXECUTABLE}" -C "${PROJECT_SOURCE_DIR}"
              rev-parse --git-path "${XE_GIT_HEAD_REF}"
      OUTPUT_VARIABLE XE_GIT_HEAD_REF_PATH
      OUTPUT_STRIP_TRAILING_WHITESPACE
      ERROR_QUIET
    )
    get_filename_component(
      XE_GIT_HEAD_REF_PATH "${XE_GIT_HEAD_REF_PATH}" ABSOLUTE
      BASE_DIR "${PROJECT_SOURCE_DIR}"
    )
    if(EXISTS "${XE_GIT_HEAD_REF_PATH}")
      list(APPEND XE_GIT_CONFIGURE_DEPENDS "${XE_GIT_HEAD_REF_PATH}")
    endif()
  endif()

  if(XE_GIT_CONFIGURE_DEPENDS)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
                 ${XE_GIT_CONFIGURE_DEPENDS})
  endif()
endif()

# Include helpers
include(cmake/XeniaHelpers.cmake)

# Global include directories (these apply to all targets via directory scope)
include_directories(
  ${PROJECT_SOURCE_DIR}
  ${PROJECT_SOURCE_DIR}/src
  ${CMAKE_BINARY_DIR}
)
# Third-party headers as SYSTEM to suppress warnings under -Werror
include_directories(SYSTEM
  ${PROJECT_SOURCE_DIR}/third_party
)

# Global defines
add_compile_definitions(
  VULKAN_HPP_NO_TO_STRING
  IMGUI_DISABLE_DEFAULT_FONT
  USE_CPP17  # Tabulate
)

# Prevent ASan error from ImGUI
add_compile_definitions($<$<NOT:$<CONFIG:Checked>>:IMGUI_USE_STB_SPRINTF>)

# Static library define
add_compile_definitions(_LIB)

# ==============================================================================
# Platform-specific global settings
# ==============================================================================

# Clang/GCC
if(XE_TARGET_X86_64)
  if(APPLE)
    # macOS 13+ on Intel requires Haswell+ (BMI1/BMI2/POPCNT/LZCNT/MOVBE/F16C).
    # Avoid -mavx2/-mfma globally because Clang 256-bit AVX2 auto-vectorization
    # inside host loops triggers Cascade Lake Xeon AVX2 turbo downclocking
    # (measured -8.5% on Mac Pro Gears 1x). Explicit AVX2 paths (e.g.
    # copy_and_swap_32_unaligned) use __attribute__((target("avx2"))).
    add_compile_options(-mavx -mbmi -mbmi2 -mpopcnt -mlzcnt -mmovbe -mf16c)
  else()
    add_compile_options(-mavx)
  endif()
endif()

# Disable specific warnings for C++
add_compile_options(
  $<$<COMPILE_LANGUAGE:CXX>:-Wno-switch>
  $<$<COMPILE_LANGUAGE:CXX>:-Wno-attributes>
)

# Clang-specific C++ warnings
if(CMAKE_CXX_COMPILER_ID MATCHES "Clang")
  add_compile_options(
    $<$<COMPILE_LANGUAGE:CXX>:-Wno-deprecated-register>
    $<$<COMPILE_LANGUAGE:CXX>:-Wno-deprecated-volatile>
    $<$<COMPILE_LANGUAGE:CXX>:-Wno-deprecated-enum-enum-conversion>
  )

  # Check Clang version for newer warnings
  if(CMAKE_CXX_COMPILER_VERSION VERSION_GREATER_EQUAL 20)
    add_compile_options(
      $<$<COMPILE_LANGUAGE:CXX>:-Wno-deprecated-literal-operator>
      $<$<COMPILE_LANGUAGE:CXX>:-Wno-nontrivial-memcall>
    )
  endif()
  if(CMAKE_CXX_COMPILER_VERSION VERSION_GREATER_EQUAL 21)
    add_compile_options(
      $<$<COMPILE_LANGUAGE:CXX>:-Wno-character-conversion>
    )
  endif()
elseif(CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
  # GCC-specific
  add_compile_options(
    $<$<COMPILE_LANGUAGE:CXX>:-Wno-unused-result>
    $<$<COMPILE_LANGUAGE:CXX>:-Wno-volatile>
    $<$<COMPILE_LANGUAGE:CXX>:-Wno-template-id-cdtor>
    $<$<COMPILE_LANGUAGE:CXX>:-Wno-return-type>
    $<$<COMPILE_LANGUAGE:CXX>:-Wno-deprecated>
    -fpermissive  # HACK
  )
  add_link_options(-fpermissive)
  # GCC: do not use -Werror
endif()

# C-specific warnings
add_compile_options(
  $<$<COMPILE_LANGUAGE:C>:-Wno-implicit-function-declaration>
  $<$<COMPILE_LANGUAGE:C>:-Wno-incompatible-pointer-types>
)

if(APPLE)
  # macOS-specific settings.
  # Default the minimum macOS version to 15.0 when it is unset OR empty. A bare
  # `set(... CACHE STRING)` is a no-op if the cache already holds the variable
  # (even as an empty string), in which case the compiler falls back to the
  # build SDK version (e.g. 26 on a Tahoe host) and the binary refuses to run
  # on older macOS. FORCE past an empty cache entry, but respect an explicit
  # value the user passed via -DCMAKE_OSX_DEPLOYMENT_TARGET=.
  if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
    set(CMAKE_OSX_DEPLOYMENT_TARGET "15.0" CACHE STRING "Minimum macOS version"
        FORCE)
  endif()
  add_compile_options(
    $<$<COMPILE_LANGUAGE:CXX>:-Wno-shorten-64-to-32>
    -Wno-deprecated-declarations
    # -Wno-character-conversion is not recognized by all Apple clang versions
    # (e.g. clang-1700); guard it so -Werror -Wunknown-warning-option doesn't fail.
    $<$<COMPILE_LANGUAGE:CXX>:-Wno-unknown-warning-option>
    # The Cocoa/Metal windowing sources (window_mac.mm, surface_mac.mm) are
    # written for ARC (use __bridge_transfer/__bridge_retained). Compile all
    # Objective-C++ with ARC; the .mm sources contain no manual retain/release.
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>
  )
  add_link_options(-Wl,-no_warn_duplicate_libraries)
  link_libraries(
    "-framework CoreFoundation"
    "-framework Foundation"
    "-framework IOKit"
    # Cocoa windowing + CAMetalLayer surface (window_mac.mm / surface_mac.mm).
    "-framework AppKit"
    "-framework QuartzCore"
    "-framework Metal"
    # Local Network permission check (kernel/xam/xnet_local_network.cc).
    "-framework Network"
    dl
    pthread
    # macOS keeps iconv in a separate libiconv (glibc bundles it on Linux).
    iconv
  )
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  # GTK3 via pkg-config
  find_package(PkgConfig REQUIRED)
  pkg_check_modules(GTK3 REQUIRED gtk+-x11-3.0)
  include_directories(${GTK3_INCLUDE_DIRS})
  link_directories(${GTK3_LIBRARY_DIRS})
  add_compile_options(${GTK3_CFLAGS_OTHER})

  # Global Linux libraries
  link_libraries(stdc++fs dl lz4 pthread rt)

  # Link groups for executables (resolves circular deps)
  set(CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS} -Wl,--start-group")
  set(CMAKE_CXX_STANDARD_LIBRARIES "${CMAKE_CXX_STANDARD_LIBRARIES} -Wl,--end-group")
endif()

# --- Per-configuration flags ---
# Checked
string(APPEND CMAKE_C_FLAGS_CHECKED " -fsanitize=address")
string(APPEND CMAKE_CXX_FLAGS_CHECKED " -fsanitize=address")
string(APPEND CMAKE_EXE_LINKER_FLAGS_CHECKED " -fsanitize=address")
add_compile_definitions(
  $<$<CONFIG:Checked>:DEBUG>
)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  add_compile_definitions($<$<CONFIG:Checked>:_GLIBCXX_DEBUG>)
endif()

# Debug
add_compile_definitions(
  $<$<CONFIG:Debug>:DEBUG>
  $<$<CONFIG:Debug>:_NO_DEBUG_HEAP=1>
)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  add_compile_definitions($<$<CONFIG:Debug>:_GLIBCXX_DEBUG>)
endif()

# Release
add_compile_definitions(
  $<$<CONFIG:Release>:NDEBUG>
  $<$<CONFIG:Release>:_NO_DEBUG_HEAP=1>
)
add_compile_options($<$<CONFIG:Release>:-O3>)
# Link-time optimization (use lld and llvm-ar/ranlib to avoid system
# linker/archiver LTO plugin version mismatch with clang's bitcode)
add_compile_options($<$<CONFIG:Release>:-flto=thin>)
add_link_options($<$<CONFIG:Release>:-flto=thin>)
# lld avoids a system linker/archiver LTO-plugin mismatch on Linux. On macOS
# the default linker (ld64) does thin-LTO natively and lld is not installed,
# so don't force it there.
if(NOT APPLE)
  add_link_options($<$<CONFIG:Release>:-fuse-ld=lld>)
endif()
find_program(LLVM_AR NAMES llvm-ar)
find_program(LLVM_RANLIB NAMES llvm-ranlib)
if(LLVM_AR)
  set(CMAKE_AR "${LLVM_AR}" CACHE FILEPATH "" FORCE)
endif()
if(LLVM_RANLIB)
  set(CMAKE_RANLIB "${LLVM_RANLIB}" CACHE FILEPATH "" FORCE)
endif()
# No symbols in release
string(REPLACE "-g" "" CMAKE_C_FLAGS_RELEASE "${CMAKE_C_FLAGS_RELEASE}")
string(REPLACE "-g" "" CMAKE_CXX_FLAGS_RELEASE "${CMAKE_CXX_FLAGS_RELEASE}")

# ==============================================================================
# Subdirectories
# ==============================================================================
set_property(GLOBAL PROPERTY USE_FOLDERS ON)

# Third-party libraries first (no -Werror applied to these)
set(CMAKE_FOLDER "third_party")
add_subdirectory(third_party)

# Xenia source modules (xe_target_defaults applies -Werror)
set(CMAKE_FOLDER "src")
add_subdirectory(src/xenia)

set(CMAKE_FOLDER "")
