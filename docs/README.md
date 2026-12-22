# macXenos documentation

## Using macXenos

- [User guide](user_guide.md): installing, adding games, the dashboard,
  controllers, graphics settings, and where your files are kept.
- [Game compatibility](compatibility.md): the games tested regularly, how far
  each test goes, and how fast they run.
- [System Link compatibility](system_link_compatibility.md): games tested
  playing together between Macs on a local network.
- [Troubleshooting](troubleshooting.md): games that won't start, graphics
  problems, slow games, and how to report a problem.
- [Release notes](releases/): what changed in each build.

## Working on macXenos

- [Building macXenos](building.md): building, running and packaging from
  source on a Mac.
- [Translating macXenos](translating.md): adding a language to the dashboard
  and the app's menus, or correcting one.
- [Creating dashboard themes](../src/xenia/app/blades_ui/THEMES.md): theme
  package format, safety rules, validation tool, and hosting guide for
  third-party authors and agents.
- [Developer documentation](dev/README.md): the app's interface, ideas for
  later, and documentation inherited from Xenia.

## Layout

| Path | What's there |
| --- | --- |
| `user_guide.md`, `compatibility.md`, `system_link_compatibility.md`, `troubleshooting.md` | Documentation for players |
| `building.md` | Building from source |
| `translating.md` | Translating the dashboard and the menus |
| `releases/` | Release notes, one file per build |
| `dev/` | Developer documentation, including documentation inherited from Xenia |
| `game_configs/` | Built-in per-game settings, copied into the app by the build |
| `game_patches/` | Built-in game patches (fixes for bugs in a game's own code), copied into the app by the build; see its README |
| `acknowledgements/` | Third-party license notices shown in the app |
