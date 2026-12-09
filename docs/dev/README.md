# Developer documentation

For building from source, see [Building macXenos](../building.md). For the
app itself, see the [user guide](../user_guide.md).

Background reading: [AMD vs Apple and the challenges of Xbox emulation](metal-explainer.md)
explains why the same shader can pick different texture detail levels on
Apple and AMD GPUs.

## App interface

The macXenos front end (start screen, settings, profiles and the in-game
dashboard) is the Blades page in
[`src/xenia/app/blades_ui`](../../src/xenia/app/blades_ui/README.md), hosted
in a WKWebView over the game. The ImGui settings dialogs it replaced are
gone; add new user-facing settings there, not as dialogs.

## Performance checkpoints

[frame_costs.md](frame_costs.md) and its `frame_costs.tsv`: where each
frame's time goes (command processor, GPU, guest threads) per title, machine
and commit, recorded at checkpoints so gains and regressions show up.

## 1.3 To-Do

Planned features and polish items tracked for the 1.3 release:
[1.3_todo.md](1.3_todo.md) (showing achievements in the Blades dashboard).

## Moonshots

Ambitious features recorded for one day, with what is already known:
[moonshots.md](moonshots.md), kept in the private repository only (custom soundtracks, original Xbox games through
XeFu, frame generation through MetalFX, exact EDRAM output merging, dialogue
enhance, local networking through System Link, multiple dashboard
styles, Rock Band / Guitar Hero guitar controller support).

## System Link networking

[system_link_protocol.md](system_link_protocol.md): the version of the
datagrams and address rules copies of macXenos share for System Link, the
hello format, and when to bump it.

## Release notes

Published release notes are in [`../releases/`](../releases/).
## Inherited Xenia documentation

[`xenia/`](xenia/) holds `cpu.md`, `cpu_todo.md`, `gpu.md`, `kernel.md`,
`instruction_tracing.md`, `style_guide.md` and the PowerPC manuals in
`ppc/`. They come from the Xenia lineage and are useful background, but they
may describe Canary, Windows, Linux, Vulkan, or older source layouts rather
than this macOS Metal fork.

## Build inputs kept outside this directory

`docs/game_configs/` (built-in per-title configs copied into the app) and
`docs/acknowledgements/` (third-party notices shown in the app) are read by
the build. Don't move them without updating the build.

