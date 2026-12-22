# Preferences blades

Original interface by Greg Gant: its design, artwork and code. Reuse requires
credit to Greg Gant as its creator (see the top-level README's License
section).

The app's Preferences, drawn as the Xbox 360 Blades dashboard (2005–08):
metal tabs stacked down both edges, one saturated blade open in the middle, a
focus list on the left of it and a pane on the right that follows the cursor.
The look and the components come from the macXenos site
(`xenia-mac-site`, see its `RESUME.md` for the design notes: the tab curve,
the faceted highlight, the tone tokens).

It is the app's whole front end: the start screen (Home, with recent games),
every setting, profiles, the music player and the in-game dashboard. Open it
over a game with a tap of a controller's Guide button, F6 (both configurable
under System), ⌘, (the application menu's Settings…), or the View,
Controller and Console menus, which open it on their own blade. While it is
open over a game the game is frozen and muted (`dashboard_freezes_game`). A
hash picks the blade and, optionally, the row: `#controller/hotkeys`.

## All Games and game folders

Home's All games opens a sub-blade (`src/ui/all-games.tsx`) that slides out
over the dashboard, as the 360's game library did: every game in the user's
game folders plus every game played here, with icons, achievements and
gamerscore from the signed-in profile. X steps through four orders: most
recently played, alphabetical, then each backwards (least recently played,
reverse alphabetical). Y switches between the list and a grid of cards (the
icon, the name under it, then achievements and gamerscore), where ← → ↑ ↓
move across the cards. Both choices are remembered in the page's local
storage; `#all-games` opens it directly. Its tab reads whose library it is
("ds’s game library"; "game library" with nobody signed in), where the other
sub-blades' tabs carry the gamertag alone. Home's Game folders pane lists the folders and offers Edit
folders, a second sub-blade from the right (`src/ui/folder-editor.tsx`,
`#game-folders`) that adds them and removes them on a second A, and Refresh
folders. Both sub-blades share `src/ui/sub-blade.tsx`.

The app side is `../game_library.{h,cc}`: folders live in
`<storage_root>/game_folders.toml`; a background scan finds disc images,
unpacked games (a folder with default.xex) and downloaded game packages,
reads each one's title ID (and a package's name and icon) without starting
it, and caches that in `game_index.toml`. `blades_model.cc` merges the scan
with the play history (`recent.toml`, which now keeps every game played; the
`recent_titles_entry_amount` setting only limits the File menu) into
`allGames`.

The legends stack their face buttons as the 360 did (`src/ui/legend.tsx`):
Y over X on the left, B over A on the right, listing only the ones that apply.

## Checks and tests

Run these before committing a change to the page (`dist/` is checked in and
is what the app ships):

| Command | What it does |
|---|---|
| `npm run build` | Type-checks and builds `dist/`. |
| `npm run check` | Fails if `src/mock-cvars.json` no longer matches the emulator's `DEFINE_*` settings (fix: `npm run gen:cvars`), if the page doesn't type-check, if the dashboard's text fails its checks (see Languages), if `dist/` isn't what the sources build to, or if the app's menu and dialog text (`../localization/`) isn't what the catalogs give (fix for both: `npm run build`). |
| `npm test` | Unit tests (`tests/*.test.mjs`), then smoke tests (`tests/smoke.mjs`): every blade opens, B and Y on the blades, the stacked legend, All Games (open, move, the four sort orders, the card view, back), Game Folders (add, two-press remove), the Game folders pane, the Dashboard sounds pane, Russian on every blade, and every language. |
| `npm run layout -- <dir>` | Every pane in every language: text that is cut off or wraps where it shouldn't, against English's own, and a screenshot of each blade per language in `<dir>`. |
| `npm run screens -- record <dir>` then `compare <dir>` | Screenshots of a fixed set of states, byte for byte, for changes meant to look the same (a stylesheet refactor). Differing ones are written beside the originals. |

The tests run the page on the mock in a headless Chromium (Chrome,
Chromium, Helium, Brave or Edge, or `BLADES_BROWSER`) with the clock frozen
and reduced motion on, so screenshots repeat exactly. Node 22 or later.

Setting names are checked at compile time: `CvarName` (`src/native.ts`) is
the keys of `mock-cvars.json`, so a name the emulator doesn't define is a type
error. The state the app sends is checked once at runtime against
`NativeState`; a mismatch is logged as a "Blades page:" line in the app log.
`XE_BLADES_STATE_DUMP=<file>` makes the app write each state it sends to that
file, for comparing two builds or capturing real state.

Styles live in `src/styles/`, all inside Tailwind's cascade layers: `tokens`,
`blade` (the deck, tabs and legend), `content` (rows, panes, controls),
`sound-offer` and `sub-blade`. Only the narrow-window and reduced-motion
overrides in `globals.css` sit outside the layers, on purpose. Tab shapes
are keyed on `data-bend` (`left` or `right`), which deck blades and
sub-blade tabs both set.

## Languages

The dashboard and the app's own menus are in English, Danish, German,
Spanish, French, Italian, Japanese, Korean, Dutch, Norwegian Bokmål, Polish,
Brazilian Portuguese, Russian, Finnish, Swedish, and Simplified and
Traditional Chinese.
How to add a language or correct one, for translators:
[docs/translating.md](../../../../docs/translating.md). Russian is foxsetDev's
(public PR #4); the others are machine-assisted and await review by native
speakers. Game content and the emulated console's own language (System >
Language and region) are separate from the dashboard's language, and changing
one never changes the other.

- **The text.** `src/i18n/en.ts` is every message in English, keyed
  `"area.thing"`: the one source for every language. Messages take `{name}`
  placeholders and ICU plurals (`{count, plural, one {# game} other {# games}}`,
  `src/i18n/format.ts`). `MessageKey` types every key, so a key that doesn't
  exist fails the build.
- **A translation** is one file, `src/i18n/catalogs/<code>.ts` (the codes in
  `src/i18n/locales.ts`), exporting every message:
  `export default { "legend.back": "…" } satisfies Catalog`. It is picked up
  without other wiring and appears under System > Dashboard language, named
  in its own language. At run time any key a catalog lacks shows in English.
- **The app's menus** (the menu bar, About, alert titles, open-panel titles)
  are the `native.*` messages of the same files. `npm run build` writes them
  as `../localization/<code>.lproj/Localizable.strings`
  (`tools/native-strings.mjs`), keyed by the English text, which the native
  code looks up with `NSLocalizedString`; `package_mac.sh` copies them into
  `Contents/Resources` and the CMake build beside the binary. They follow the
  Mac's language, as every Mac app's menus do, not the Dashboard language.
- **Which language.** Dashboard language defaults to Same as my Mac: the first
  of the Mac's preferred languages (the app reports them; `NSLocale`) that has
  a translation, a regional variant reading its language's (pt-BR reads `pt`,
  fr-CA `fr`, es-MX `es`), else English. Taiwan, Hong Kong and Macau, and any
  `zh-Hant` tag, read Traditional Chinese; other Chinese reads Simplified.
  Every Portuguese reads the Brazilian catalog (`pt-BR`, written as Apple's
  `pt.lproj` for the menus). Norwegian of any kind reads Bokmål.
- **Numbers, dates, times and lists** go through Intl in the active language
  (`formatNumber`, `formatPercent`, `formatDate`, `formatTime`, `formatList`
  in `src/i18n/index.ts`; `t()` formats its numbers the same way), in the
  Mac's regional variant of it when it has one.
- **Fonts.** Selawik and Michroma carry Latin only; other scripts fall back
  to the Mac's faces, named outright for Japanese (Hiragino Sans), Korean
  (Apple SD Gothic Neo) and Chinese (PingFang SC, PingFang TC) in
  `globals.css`. Korean breaks lines between words, Chinese and Japanese
  between characters. Tab labels run along the ribbon in every script.
- **Checks** (`npm run check`, `tools/i18n.mjs`): every English key is used
  (a `native.*` one by the native code); every translation has all of
  English's keys and no others, keeps each message's placeholders, and gives
  each plural its own language's categories (Intl.PluralRules: none the
  language lacks, and every one a whole number selects there, plus `other`);
  the generated `.strings` match the catalogs; and English written straight
  into a `.tsx` instead of through `t()` never grows.
  `tools/i18n-baseline.json` holds each file's count of such text; the
  entries left are names kept as written (CPU, Discord, Guide, Back + Start).
  Convert a file, then `npm run i18n:baseline` to lock the lower count in.
  `npm run i18n` prints the report, with each language's coverage.
- **Tests**: `tests/i18n.test.mjs` (language matching, plurals, placeholders,
  every catalog's completeness, the `.strings` formats, the scanner) and
  smoke tests that switch to the pseudo-locale (`en-XA`, development only:
  every word accented, so untranslated text stands out), to Russian across
  every blade, and to every language in turn. `npm run layout -- <dir>` opens
  every pane in every language and lists text that is cut off or wraps where
  it shouldn't, against English's own, with a screenshot of each blade.

## Sounds are downloaded, not shipped

The dashboard's sounds are Microsoft's, so neither the repository nor the app
carries them. On first launch the page offers to download a fan-made pack
("Xbox 360 Blades" by squabbled, published on DeckThemes); System > Dashboard
sounds offers it again later. The app fetches the zip, checks it against a
pinned SHA-256, and unpacks the six sounds it uses into
`<storage_root>/dashboard_sounds` (`dashboard_sounds_mac.mm`, which also holds
the by-ear mapping from the pack's Steam Deck names). Until then the dashboard
is silent. For `npm run dev`, copy those files into `public/dash-sounds/`,
which is git-ignored.

## How it fits together

| Piece | Where |
|---|---|
| The page (React, Vite, Tailwind) | `src/` here, built into `dist/` |
| Hosting it over the game (WKWebView, URL scheme, controller forwarding) | `../blades_overlay_mac.{h,mm}` |
| The state it shows and the changes it makes | `../blades_model.{h,cc}` |
| Opening, closing, the system-UI pause | `EmulatorWindow::ShowPreferences` and friends |

The app serves `dist/` from its own `xenia-blades://` scheme (copied beside the
binary as `blades/` by the build, and into `Contents/Resources/blades` by
`tools/build/package_mac.sh`), so absolute paths like `/fonts/...` work as on
the web.

The app pushes its whole state as one JSON object (`NativeState` in
`src/native.ts`): every config setting with its type, value and default, the
running and selected renderer, the controllers, their bindings and hotkeys,
the console's own settings (XConfig) and the game speed. The page posts small
messages back (`NativeMessage`): set or reset a setting, change a console
setting, reassign a controller, rebind a button, close. Settings apply and
save as they are chosen.

While Preferences is open over a game, the console's system UI is up: the
game gets the system-UI notification (most pause, as under the guide) and
sees no controller input. Closing lowers it again.

## Blades

`src/content/blades.tsx` orders them; each has its own file. Home is the
dashboard you land on when no game was given at launch (Profiles, if there is
no profile yet): what is playing, recent games, Open a game, Hide menu.
Graphics, Controller, Audio, CPU and Profiles carry the settings most people
change, in player-facing words. System opens with the Dashboard's own look
and sound (kept in the page's local storage), then the console's settings.
System > Color vision offers Off, Red–green, and Blue–yellow palettes. The
accessible palettes use neutral surfaces, contrasting selection fills and focus outlines,
and labeled cues in both day and night themes. The choice applies immediately
and persists across launches; Off restores the original palette. It affects
the dashboard only, leaving game rendering and artwork unchanged.

Advanced lists every setting in the config file by category, with a search,
a warning, and Reset to defaults at the end.

The dashboard opens with a tap of Guide on a controller (or Back + Start),
F6 (or F7, F8, F10) and ⌘,; the button and key are settings
(`preferences_button`, `preferences_key`, Controller > Dashboard shortcut).

A setting that only one renderer reads is shown only while that renderer runs
or is selected for the next launch (`content/visibility.ts`). Settings that
take effect at the next launch are listed in `NEXT_LAUNCH`
(`src/ui/settings-controls.tsx`); changing one while a game runs offers a
tray that restarts the game.

## Controls

Every control is shaped for the dashboard's sub-menu (`src/ui/blade-menu.tsx`):
A opens a row's settings, ↑ ↓ move between groups, ← → choose, B goes back,
and B at the top closes Preferences.

- Options: a row of sheets, one radiogroup (`Options`, `Toggle`).
- More than eight choices: a drop-down (`src/ui/dropdown.tsx`).
- Values on a scale: a slider that ← → step (`Slider`).
- Text and numbers: a field (`TextField`).
- Lists of switches: checkboxes (`Check`).

A controller drives it too (`src/ui/gamepad.ts`), from the page's Gamepad API
and from the app's own controllers while Preferences is open.

## Building

The built `dist/` is checked in, so building the app needs no Node.

    npm install
    npm run build     # type-checks, then writes dist/

Rebuild and commit `dist/` with any change under `src/`.

`npm run dev` runs the page in a browser against a mock of the app
(`src/mock.ts`, `src/mock-cvars.json`). Regenerate the mock's settings after
adding or changing one:

    python3 tools/gen-mock-cvars.py "$(cd ../.. && pwd)" src/mock-cvars.json

In the app, the page's errors land in the emulator log as `Blades page:`
lines, and Safari's Develop menu can inspect it.

## Dashboard theme files

See [THEMES.md](THEMES.md) for the complete `.macxenostheme` v1 specification, safety rules, agent authoring workflow, and CLI validation (`npm run validate:theme`).

Choose System → Theme → ↓ Comet Cat to download the free demo. After
installation, choose Comet Cat in the theme list. Every layout has the same
picker at System → Theme. Blades is always first. Move between installed
previews with Left and Right and apply with A or Return. Choosing Blades
restores the standard dashboard without removing any downloads. The first scene is Night. On first entry, a four-second
intro holds the close-up before pulling back to reveal the categories; subsequent
launches pull back and fade the UI in immediately without the pause. Press a key,
tap a controller button or click to skip. Still and Reduced Motion skip it automatically.

Use Left and Right to choose a category, then A, Enter or Down to open its
list. A opens the selected setting or runs its action. B goes back one level.
Opening a library or settings view widens the view of the landscape. Under
System → Theme, Menu background turns on a backing for text and icons.
It starts off and is saved separately for each theme across day and night.

The same pane offers shooting stars at Off, ½×, 1× or 2× and a quiet
night cricket loop. Day offers gentle water and distant bird calls. Each
loop starts off, follows the dashboard mute and volume, and pauses when
the dashboard closes. Both loops are embedded and work offline.

The Day loop adapts [Divide Lake](https://freesound.org/people/tim.kahn/sounds/164897/)
by tim.kahn, licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
It crossfades the recording, adjusts its level and layers three pitch-shifted
bird calls from the same recording into quieter stretches.
The Night crickets are synthesized.

Press Y or click Day to switch to the sleeping cat. Press Y again for Night. Each scene keeps
the same menus and controller bindings. Animation → Still or Reduced Motion
stops scene animation. The built-in Day, Night and system choices remain
available in the picker.

The app includes the rendering engine. Theme files are separate downloads.
Blades (built-in), Comet Cat (free download), and installing third-party
`.macxenostheme` files work on every build. Official themes marked
`"experimental": true` are visible (with previews and a Patreon note) on public
builds, and downloadable/loadable on Patreon Experimental builds packaged with
`--patreon-experimental` (plus `--theme-key` / `MACXENOS_THEME_KEY` matching
`themes/download.php` on `macxenos.com`). Private theme packages in `themes/`
are excluded from public exports by `tools/build/export_public.sh`.

### Installation and storage

Native builds keep standalone `.macxenostheme` files in `themes/` under
the emulator storage root. The default location is
`~/Library/Application Support/macXenos/themes/`. Portable mode and custom
storage roots use their own directories. The dashboard scans files when
its web view starts. To test offline, place `comet-cat.macxenostheme`
there and relaunch. Downloaded and imported files also work offline.
Theme selection and display options remain in WebKit preferences. The app
migrates previously cached pack data on startup and skips damaged files.
Removing a theme deletes its file. The browser development page uses
origin-private storage for testing.

To test native file operations in a temporary directory from `blades_ui`:

```sh
clang++ -std=c++20 -fobjc-arc -I../../.. -framework WebKit -framework Foundation ../theme_files_mac.mm tests/theme-files-mac.mm -o /tmp/macxenos-theme-test
/tmp/macxenos-theme-test
```

### Hosting

Serve the contents of `themes/` at `https://macxenos.com/themes/`.
Keep the demo name `Comet Cat` and filename `comet-cat.macxenostheme`.
Opening the Theme pane refreshes `index.json` in both editions. The demo is
available to everyone. The public edition shows other themes greyed out.
When offline the last catalog and preview images remain visible, downloads
are disabled, and installed themes available to the edition still work.
Only an explicit install or update fetches a package.

To add a theme without shipping another emulator build, upload the pack
and a 16:9 preview first. Then add a catalog entry with `name`, `release`,
`file` and `preview` (see `themes/index.json`). The app supports existing
v1 layers and renderers. New renderer types require engine support.
Use a distinct filename for each preview. Lowercase letters, digits and
hyphens with a `.jpg`, `.webp` or `.png` extension are supported. Keep it
under 160,000 bytes and at most 1280 × 720. The app caches thumbnails
by preview filename and release. Change either to refresh an image.
Entries without a usable preview retain their text labels. Include
`themes/.htaccess` on Apache so previews have the same CORS headers
as the manifest and files.


Comet Cat 1.0.8 requires the moonlit oak renderer in test build v20 or later.
When a scheduled check finds an installed theme update, the dashboard shows
the current and available versions. Download replaces that theme. Later
keeps the current copy and offers the update again on the next online launch
using cached metadata. A visit to System → Theme also refreshes the list.
The Theme row shows a pending count until the player updates or removes
those themes.

The same small manifest supplies
installed-theme updates when Sparkle checks the emulator on launch, every
7 or 30 days, or manually. Never disables automatic checks. A pending check
is picked up when the dashboard first loads. The app does not send a list
of themes, check versions for uninstalled themes, or download artwork
until the player chooses an install or update. Set
`Access-Control-Allow-Origin: *` on catalog, preview and package responses for
the app's custom WebKit origin. Use direct HTTPS URLs without redirects.
Requests omit credentials. Public URLs are accessible outside the app.

The version 1 catalog contains up to 100 entries and is limited to 64 KiB.
Each entry has a unique name matching its package and a lowercase filename
using letters, digits and hyphens plus the extension `.macxenostheme`.
Publish a `release` string such as `"1.2.0"` in both the file and its catalog
entry. Bump it for each new package and keep the name stable. The three
components compare numerically. Legacy files and entries without a release
default to `1.0.0`. Publish the package before the catalog. A mismatched
version or name is rejected before overwriting an installed copy.

Installation checks the package identity and decodes both scenes before
writing the file. System → Theme lets players approve individual updates,
including inactive themes. Updates replace the active file atomically
and preserve the selected scene and theme options.

### Version 1 package

The file is UTF-8 JSON up to 2,000,000 bytes. Use the standalone Comet Cat file as
an example. No JavaScript, HTML, shaders or menu definitions are loaded from
a package. The app builds all menu rows, bindings, labels, submenus and
actions. The tile strip iterates those same categories, including optional
ones. Adding an app setting requires no change to a theme.

- Set `version` to 1, `name` to 1–32 letters, numbers, spaces, dots, hyphens
  or underscores, and `layout` to `tiles` or `blades`.
- Optional `menu` selects the built-in renderers for the app's category,
  row, choice and heading data. A pack can leave out any field to use
  the original dashboard behavior. Selection, controller input, commands
  and translated labels always come from the app.

  | Field | Choices | Effect |
  | --- | --- | --- |
  | `categories` | `both`, `icons`, `labels` | Tile strip content |
  | `list` | `inline`, `stacked`, `text` | Values beside or below labels, or rows without icons |
  | `buttons` | `panel`, `plain` | Button surfaces and selection cues |
  | `options` | `wrap`, `list` | Wrapping or vertical radio groups |
  | `headings` | `normal`, `compact`, `hidden` | Detail heading size and visibility |

- `layers` is a back-to-front list of 1–16 layers. Optional `day` is a
  second list with the same format. Together they may contain up to
  12 million decoded pixels.
- Each `image` is a static WebP data URL. `box` is [left, top, width, height]
  in percentages of the scene. Optional `pivot` is [x, y] in layer percentages.
- Optional `frames` contains 2–64 evenly spaced [x, y, degrees, opacity]
  tuples, with offsets relative to layer size. Coordinates and angles are
  bounded to ±400, opacity to 0–1. Supply `seconds` from 1 to 600 per loop.
  Set `aurora` to true to add a shimmering curtain of light to one layer.
  Set `sky` to true on oversized sky layers for independent movement as
  focus changes. Comet Cat uses a 114% × 126% sky to cover the edges.
  Use `depth` of `far` or `near` on mountain layers for different zoom
  rates. Both pivot around the valley at 78% across and 88% down.
  Set `clouds` to true for procedural clouds. Set `gorge` to true
  on a full-screen layer without an image or keyframes to draw the
  sky, river, terrain, trees, oak perch and butterflies in code. The first layer with each flag sets that effect's bounds.
  For a moonlit oak on a transparent background, use `oak: true` in place of
  `gorge` on a full-screen foreground layer. Use one of these meshes per scene.
  Comet Cat requires WebGL on Apple Silicon. Its meshes and shaders
  ship with the app. The theme supplies the scene choices and settings.
  Set `wing` to true for a butterfly with its body on the vertical centerline.
- Mark animated shooting-star layers with `meteor: true` to offer density
  controls. The first layer appears at ½×, all appear at 1× and a second
  pass halfway through each loop appears at 2×. Use two layers for the
  Comet Cat cadence. Keep the moving object's path inside the layer frames.
- Optional `vignette` sets the corner opacity for each scene, for example
  `{"day":0.46,"night":0.07}`. Both values range from 0 to 1. The center
  and dashboard controls stay clear.
- Optional `ambience` contains a `label` of up to 32 characters, a `scene`
  of `night`, `day` or `both`, and `src` as an embedded base64 MP3 data URL
  (`data:audio/mpeg;base64,...`). The size cap includes the audio.
  Optional plain-text `credit` (up to 240 characters) appears below the switch.
  A pack with Day layers and a night track can add a separate `dayAmbience`
  with the same fields and `scene` set to `day`. Each has its own switch.
- Optional `character` set to `tuxedo-cat` selects the app's WebGL cat and its
  fixed branch position. Other themes can omit the character.
