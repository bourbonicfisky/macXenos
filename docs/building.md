# Building macXenos

These steps build macXenos from source on a Mac. Most people don't need to
do this: release builds are on [macxenos.com](https://macxenos.com).

macXenos builds on macOS only. The Windows and Linux build files from Xenia
Canary have been removed. The Windows and Linux source code is still in the
tree so changes from Xenia Canary and Xenia Edge can be brought over cleanly,
but it isn't built or tested here.

## What you need

- A Mac with Apple silicon, running macOS 15 or later. Intel builds are made
  by cross-compiling on Apple silicon (see [Universal builds](#universal-builds)).
- **Xcode**, not just the Command Line Tools. The build compiles Metal
  shaders with `xcrun metal`. On Xcode 26 and later, install the Metal
  toolchain if Xcode hasn't already:
  `xcodebuild -downloadComponent MetalToolchain`.
- [Homebrew](https://brew.sh) packages:

  ```sh
  brew install cmake ninja python
  ```

  If you want the optional Vulkan (MoltenVK) developer comparator backend
  (`-DXENIA_GPU_VULKAN=ON`), also install `molten-vk` and `vulkan-loader`.
- Node.js 22 or later, only if you change the dashboard
  (`src/xenia/app/blades_ui`).

## Getting the source

```sh
git clone --recursive <repository URL> macxenos
cd macxenos
```

If you cloned without `--recursive`, fetch the submodules:

```sh
git submodule update --init --recursive
```

## Building

```sh
# Configure (native Metal is ON by default; Vulkan/MoltenVK is OFF by default).
cmake --preset default

# Write build/version.h (CMake doesn't generate it).
python3 tools/build/generate_version_header.py --source-root . --output build/version.h

# Build the emulator.
cmake --build build --config Release --target macXenos
```

To include the optional Vulkan (MoltenVK) comparator backend for development,
configure with `-DXENIA_GPU_VULKAN=ON`.

The program is written to `build/bin/macOS/Release/macXenos`.

The first build takes a while because it also builds `dxilconv`, the
library that converts Xbox 360 shaders into a form Apple's Metal Shader
Converter can read. Later builds only rebuild what changed.

Build configurations:

| Configuration | Use it for |
| --- | --- |
| `Release` | Playing and performance testing. |
| `Debug` | Stepping through code in a debugger. |
| `Checked` | Debug plus AddressSanitizer, for memory bugs. |

Add `-DXENIA_BUILD_TESTS=ON` to the configure step to build the test
suites as well. They land next to the emulator in `build/bin/macOS/<Configuration>/`.

## Running a development build

The emulator generates code at run time, which macOS allows only for signed
programs that ask for it. Sign the binary with the development entitlements
after each build:

```sh
codesign --force --sign - \
  --entitlements src/xenia/app/xenia.entitlements \
  build/bin/macOS/Release/macXenos
```

Then start it, optionally with a game:

```sh
build/bin/macOS/Release/macXenos "/path/to/game.iso"
```

A bare binary writes its log next to itself. The packaged app writes it to
`~/Library/Application Support/macXenos/xenia.log`.

### Command-line options

Any setting from `macXenos.config.toml` can be overridden for one run as
`--<name>=<value>`. Run `build/bin/macOS/Release/macXenos --help` for the full
list. Common flags for development and testing:

| Option | Effect |
| --- | --- |
| `<path>` (or `--target=<path>`) | Launch a game (`.iso`, `.xex`, or STFS package) directly. |
| `--gpu=<metal\|vulkan\|null>` | Choose the graphics backend (`metal` is default; `vulkan` requires `-DXENIA_GPU_VULKAN=ON`). |
| `--apu=<any\|coreaudio\|sdl\|nop>` | Choose the audio backend (`any` defaults to native CoreAudio on macOS; `sdl` keeps SDL3 available for comparison). |
| `--hid=<any\|sdl\|keyboard\|scripted\|nop>` | Choose the input backend. Combine `--hid=scripted` with `--input_script=<toml>` to replay scripted controller input. |
| `--config=<path>` | Load a specific config file instead of the default one. |
| `--storage_root=<dir>` / `--portable` | Use an alternate storage folder, or run in portable mode beside the app/binary. |
| `--log_file=<path>`, `--log_level=<0-3>`, `--log_to_stdout=<true\|false>` | Control where logs go and how verbose they are (`0`=error, `1`=warning, `2`=info, `3`=debug). |
| `--draw_resolution_scale_x=<1-3>`, `--draw_resolution_scale_y=<1-3>` | Override internal rendering resolution scale. |
| `--fullscreen=<true\|false>`, `--vsync=<true\|false>`, `--apply_patches=<true\|false>` | Override fullscreen, VSync, or game patches for a run. |
| `--screenshot_path=<dir>`, `--screenshot_interval=<sec>`, `--screenshot_interval_ms=<ms>`, `--log_fps_interval=<sec>` | Capture periodic guest-output screenshots or `GuestFps` log lines during unattended test runs. |

When launching the packaged app from Terminal, pass flags after `--args`:

```sh
open -n /Applications/macXenos.app --args --log_level=3 "/path/to/game.iso"
```

## Packaging the app

`tools/build/package_mac.sh` turns a Release build into `macXenos.app` and a
`.dmg` under `build/dist/`.

For your own use, sign it ad hoc:

```sh
tools/build/package_mac.sh --adhoc
```

For a release, copy `.env.example` to `.env`, fill in your Developer ID
signing identity, and run it without `--adhoc`. Add `--notarize` to submit
the app to Apple for notarization. The comment at the top of the script
lists every option, including the version string and the update feed.

## Universal builds

A Universal 2 app (Apple silicon and Intel) needs an x86_64 build next to
the native one. `xb` doesn't do cross-compiles, so use CMake directly.
`CMAKE_SYSTEM_NAME` has to be set, or CMake ignores the processor setting:

```sh
cmake -S . -B build-x86_64 -G "Ninja Multi-Config" \
  -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
  -DCMAKE_SYSTEM_NAME=Darwin -DCMAKE_SYSTEM_PROCESSOR=x86_64 \
  -DCMAKE_OSX_ARCHITECTURES=x86_64 -DXENIA_GPU_METAL=ON
cp build/version.h build-x86_64/version.h
cmake --build build-x86_64 --config Release --target macXenos
```

The configure output should say `XE_TARGET_X86_64=TRUE`. Then package both
slices together:

```sh
tools/build/package_mac.sh \
  --x86_64 build-x86_64/bin/macOS/Release/macXenos
```

If you built with `-DXENIA_GPU_VULKAN=ON` and want to bundle MoltenVK too,
pass `--with-vulkan --x86_64-libs <folder with x86_64 Vulkan libraries>`.

## Code style

C++ follows the inherited Xenia [style guide](dev/xenia/style_guide.md).
Format changes with `clang-format` before committing.

## More for developers

- [Developer documentation](dev/README.md): the app's interface and
  documentation inherited from Xenia.
- [Dashboard (Blades) README](../src/xenia/app/blades_ui/README.md): building
  and testing the app's front end.
