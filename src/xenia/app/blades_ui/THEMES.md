# Creating macXenos dashboard themes

This guide is for theme authors and coding agents building `.macxenostheme` packages for macXenos.

Blades is built into macXenos, and every other theme is a download. Comet Cat is the free demo, and **every build of macXenos supports installing custom `.macxenostheme` files** via **System → Theme → Install from file…** or by placing files in `<storage_root>/themes/` (default `~/Library/Application Support/macXenos/themes/`).

---

## Core architecture and safety rules

The themes you can make are **purely declarative, passive data packages** (version 1). macXenos's own themes are version 2 packages, which carry code and are signed with the project's key; the app refuses any other package with code. What follows is about version 1.

- **The emulator owns the entire UI.** macXenos generates all categories, settings rows, values, controller bindings, accessibility roles, and translations in all 17 languages. A theme never defines menus, labels, or actions, so adding or renaming emulator settings does not break existing themes.
- **No executable or external content.** A `.macxenostheme` file is UTF-8 JSON containing static WebP artwork, optional base64 MP3 ambient audio, and bounded numeric layout/animation parameters. No HTML, JavaScript, CSS, SVG, custom WebGL shaders, fonts, or external URLs are ever loaded from a theme.
- **Strict budgets enforced on install and by the validator:**
  - Maximum package size: **2,000,000 bytes** (UTF-8 JSON, including embedded images and audio).
  - Maximum decoded artwork pixels across `layers` + `day` combined: **12,000,000 pixels**.
  - Static WebP only (`VP8 `, `VP8L`, or `VP8X` without the animation flag). Animated WebP containers are rejected.
  - Unknown JSON keys are rejected to catch typos and prevent unvalidated payloads.
  - Symlinks and path traversal are rejected by the native macOS storage handler (`src/xenia/app/theme_files_mac.h`).

---

## Version 1 `.macxenostheme` schema

A `.macxenostheme` file is a single JSON object. Only the keys listed below are allowed.

### Top-level fields

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `version` | `1` | Yes | Package format version. Must be `1`. |
| `name` | `string` | Yes | Display name: 1–32 letters, digits, spaces, dots, hyphens, or underscores (`^[\p{L}\p{N} _.-]{1,32}$`). Keep stable across updates. |
| `release` | `string` | Recommended | Theme version in `X.Y.Z` semver (e.g. `"1.0.0"`). Defaults to `"1.0.0"` if omitted. Bump for every update. |
| `minAppVersion` | `string` | Recommended | Minimum macXenos version required, `X.Y` or `X.Y.Z` (e.g. `"1.4"`). Older macXenos builds reject incompatible packs and skip incompatible catalog updates. |
| `notes` | `string` | No | Short plain-text release note (up to 600 characters, about a paragraph) describing what changed in this release. Shown to players in update prompts when also included in `index.json`. |
| `layout` | `"tiles" \| "blades"` | Yes | `"tiles"` uses the icon strip + floating menu over the scene; `"blades"` overlays the scene behind the classic Blades tabs. |
| `experimental` | `boolean` | No | Leave omitted or `false` for third-party and free themes. Set `true` only for official Patreon Experimental–only packs. Non-Experimental builds refuse packs with `experimental: true`. |
| `menu` | `object` | No | Optional presentation tokens controlling how emulator-provided menu data renders (see below). |
| `vignette` | `{ day: number, night: number }` | No | Corner shading opacity (`0` to `1`) for day and night scenes. |
| `layers` | `Layer[]` | Yes | 1–16 back-to-front layers for the default (Night) scene. |
| `day` | `Layer[]` | No | 1–16 back-to-front layers for the Day scene (toggled with `Y`). |
| `ambience` | `Track` | No | Optional embedded MP3 ambient loop (`scene`: `"night"`, `"day"`, or `"both"`). |
| `dayAmbience` | `Track` | No | Optional separate Day MP3 loop. Requires `day` layers, `ambience.scene === "night"`, and `dayAmbience.scene === "day"`. |

### `menu` presentation tokens

All fields are optional; omitted fields keep default dashboard behavior. macXenos populates every category, row, label, value, and action automatically.

| Field | Allowed values | Effect |
| --- | --- | --- |
| `categories` | `"both"`, `"icons"`, `"labels"` | Tile strip content (`tiles` layout). |
| `list` | `"inline"`, `"stacked"`, `"text"` | Values beside labels, below labels, or iconless text rows. |
| `buttons` | `"panel"`, `"plain"` | Control button styling and selection cue. |
| `options` | `"wrap"`, `"list"` | Wrapping row or vertical column for radio groups. |
| `headings` | `"normal"`, `"compact"`, `"hidden"` | Detail pane heading size (screen-reader accessible when `"hidden"`). |

### `Layer` object

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `box` | `[left, top, width, height]` | Yes | Layer placement in viewport percentages. All numbers finite within `±400`; `width > 0`, `height > 0`. |
| `image` | `string` | Yes | Static WebP base64 data URL (`data:image/webp;base64,UklGR...`). |
| `pivot` | `[x, y]` | No | Transform origin in layer percentages (default `[50, 50]`), within `±400`. |
| `frames` | `[x, y, deg, opacity][]` | No | 2–64 evenly spaced keyframe tuples. `x`/`y` are layer-relative percent offsets (`±400`), `deg` is rotation (`±400`), `opacity` is `0..1`. |
| `seconds` | `number` | When `frames` set | Loop duration in seconds (`1` to `600`). |
| `sky` | `boolean` | No | Parallax sky layer that shifts smoothly with category/row focus (oversize `box`, e.g. `[-7, -13, 114, 126]`, to cover edges). |
| `depth` | `"far" \| "near"` | No | Differential zoom layer pivoting around `(78%, 88%)`. |
| `meteor` | `boolean` | No | Shooting-star layer controlled by the user’s Off / ½× / 1× / 2× setting. Requires `frames`; cannot combine with `wing` or `aurora`. |
| `wing` | `boolean` | No | Symmetric fluttering layer split on the vertical centerline. |
| `aurora` | `boolean` | No | macXenos 1.4 shimmers this layer. From 1.5 it is only the picture. |

macXenos 1.4 also had scenes of its own that a package could ask for: `character`, `gorge`, `oak` and `clouds`. They are now part of the Comet Cat theme. A package that uses them still works in 1.4, but 1.5 and later set it aside; the validator warns about it.

### `Track` object (`ambience` / `dayAmbience`)

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `scene` | `"night" \| "day" \| "both"` | Yes | Which scene(s) offer this ambient switch. |
| `label` | `string` | Yes | Short switch label (1–32 characters). |
| `credit` | `string` | No | Plain-text attribution shown below the switch (up to 240 characters). |
| `density` | `object` | No | Supply `low` and `high` embedded MP3 data URLs to enable ½× and 2×. Keep the mixes aligned with the normal `src` loop and match its duration. |
| `src` | `string` | Yes | Base64 MP3 data URL (`data:audio/mpeg;base64,...` starting with `ID3` or MPEG sync bytes). |

Ambient loops default to **Off**, obey the dashboard mute and volume preferences, and pause automatically when a game runs.

---

## Minimal example

```json
{
  "version": 1,
  "name": "Midnight Pines",
  "release": "1.0.0",
  "minAppVersion": "1.4",
  "layout": "tiles",
  "menu": {
    "categories": "both",
    "list": "inline",
    "buttons": "plain",
    "options": "wrap",
    "headings": "compact"
  },
  "vignette": { "day": 0.25, "night": 0.15 },
  "layers": [
    {
      "box": [-7, -13, 114, 126],
      "sky": true,
      "image": "data:image/webp;base64,UklGR..."
    },
    {
      "box": [0, 62, 100, 38],
      "depth": "far",
      "image": "data:image/webp;base64,UklGR..."
    }
  ]
}
```

---

## Asset preparation workflow (for agents)

1. **Encode artwork as static WebP** (`cwebp -q 80 input.png -o layer.webp`). Keep total decoded pixels across all layers in `layers` and `day` under `12,000,000` (for example, one 1920×1080 backdrop is ~2.07 MP, leaving plenty of room for parallax hills, foreground silhouettes, and meteors).
2. **Encode ambient audio as compact mono/low-bitrate MP3** (e.g. 64–96 kbps) so the whole JSON stays comfortably under `2,000,000` bytes after base64 expansion (~33% overhead).
3. **Prepare a 16:9 preview thumbnail** (`.jpg`, `.webp`, or `.png`, at most `1280 × 720` and `160,000` bytes) if hosting in a catalog.
4. **Always set `release` and `minAppVersion`** (e.g. `"release": "1.0.0"`, `"minAppVersion": "1.4"`).
5. **Validate before testing or publishing** (see below).

---

## Validating a theme

Run the built-in offline validator from `src/xenia/app/blades_ui/`:

```sh
# Validate a single theme package
npm run validate:theme -- path/to/my-theme.macxenostheme

# Check compatibility against a specific macXenos version
npm run validate:theme -- --app-version 1.4 path/to/my-theme.macxenostheme

# Validate an entire hosted catalog directory (index.json + packs + previews)
npm run validate:theme -- --app-version 1.4 path/to/themes-dir/

# Machine-readable JSON output for agents / CI
npm run validate:theme -- --json path/to/my-theme.macxenostheme
```

The validator checks JSON syntax, unknown keys, byte size (`<= 2,000,000`), semver `release`, `minAppVersion`, static WebP bitstreams and exact decoded pixel count (`<= 12,000,000`), MP3 headers, animation bounds, and (for catalogs) preview dimensions/sizes and catalog-to-pack metadata parity. Exit status is `0` on pass and `1` on any error.

---

## Testing locally in macXenos

1. Open macXenos and go to **System → Theme → Install from file…**, then choose your `.macxenostheme` file.
   *(Or copy the file into `~/Library/Application Support/macXenos/themes/` and restart macXenos.)*
2. Verify all three navigation states in `tiles` layout:
   - Top tile strip (category focus + `Y` Day/Night toggle if `day` layers exist)
   - Expanded category list (row focus, scroll, readability with **Menu background** both Off and On)
   - Settings detail pane and sub-blades (**All games**, **Game folders**)
3. Verify **Animation → Still** and **Reduced motion** pause all animations cleanly.
4. Verify in a second language (e.g. Japanese or Russian) that menu labels remain legible over your artwork.

---

## Hosting catalog format (`index.json`)

Hosted catalogs at `https://macxenos.com/themes/index.json` use version `1` with up to 100 entries (`<= 65,536` bytes):

```json
{
  "version": 1,
  "themes": [
    {
      "name": "Comet Cat",
      "file": "comet-cat.macxenostheme",
      "release": "1.0.10",
      "minAppVersion": "1.4",
      "maxAppVersion": "1.4",
      "notes": "Recorded night crickets with ½×, 1×, and 2× density mixes.",
      "preview": "comet-cat-night.jpg",
      "description": { "en": "Cosmic the tuxedo cat rests on an oak branch under the northern lights at night and above a river gorge by day." },
      "versions": [
        { "release": "1.1.0", "file": "comet-cat-1-1-0.macxenostheme", "minAppVersion": "1.4.1", "notes": "Stars twinkle and the aurora dances." }
      ]
    }
  ]
}
```

- `name`, `release`, `minAppVersion`, and `experimental` in `index.json` must match the `.macxenostheme` file exactly; mismatches are rejected before writing.
- `versions` lists other releases of the same theme, each in a file of its own. The app offers the newest that fits it, and lets players choose among those that do. `maxAppVersion` marks a release only older apps should use. `description` is a line about the theme, by language code (`en` required, up to 200 characters).
- Free themes (`experimental` omitted or `false`) are served directly at `/themes/<file>` with `Access-Control-Allow-Origin: *`.
- Official Patreon Experimental–only themes set `"experimental": true` in both `index.json` and the `.macxenostheme` file. Regular builds still see their name, preview and description (with a lock and a Patreon link), while downloads are gated server-side via `download.php` and client-side by the Experimental build marker.
