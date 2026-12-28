import { getNative } from "../native";
import type { ThemeStrings } from "../i18n";
import { themeFile } from "./theme-files";
import { API, runModule, type ThemeModule } from "./theme-module";
import { signed } from "./theme-signature";

// Two kinds of pack. Version 1 is for anyone to make: passive pictures, sound
// and numbers, never markup, addresses, styles or code. Version 2 is a whole
// theme, with code and styles of its own (theme-module.ts), and is refused
// unless macXenos signed it.
export type PackId = `pack:${string}`;
export type ThemeLayer = {
  image?: string;
  wing?: boolean;
  sky?: boolean;
  depth?: "far" | "near";
  meteor?: boolean;
  box: [number, number, number, number];
  pivot?: [number, number];
  seconds?: number;
  frames?: [number, number, number, number][];
};
type Track = { scene: "night" | "day" | "both"; label: string; credit?: string; src: string; density?: { low: string; high: string } };
// Packs select trusted renderers. Labels, values, actions, accessibility
// and navigation order come from macXenos, including newly added settings.
const menuStyles = {
  categories: ["both", "icons", "labels"],
  list: ["inline", "stacked", "text"],
  buttons: ["panel", "plain"],
  options: ["wrap", "list"],
  headings: ["normal", "compact", "hidden"],
} as const;
export type ThemeMenu = { [K in keyof typeof menuStyles]?: typeof menuStyles[K][number] };

export type ThemePack = {
  menu?: ThemeMenu;
  version: 1 | 2;
  release: string;
  minAppVersion?: string;
  notes?: string;
  experimental?: boolean;
  name: string;
  displayName?: string;
  layout: "tiles" | "blades";
  vignette?: { day: number; night: number };
  ambience?: Track;
  dayAmbience?: Track & { scene: "day" };
  layers: ThemeLayer[];
  day?: ThemeLayer[];
  /** Made for 1.4, whose scenes were part of the app: waiting for its update. */
  retired?: boolean;
  /** Version 2 from here on. What data-layout says while it is on. */
  chrome?: string;
  /** Choosing it opens its Day look, not its Night one. */
  opens?: "day";
  code?: string;
  css?: string;
  strings?: ThemeStrings;
};
/** For anyone's packs; whole themes may be larger. */
export const maxBytes = 2_000_000;
export const maxThemeBytes = 64_000_000;
const prefix = "macxenos-art-";
const packs = new Map<string, ThemePack>();

const packKeys = new Set([
  "version", "release", "minAppVersion", "notes", "experimental", "name", "layout",
  "menu", "vignette", "character", "ambience", "dayAmbience", "layers", "day"
]);
const menuKeys = new Set(Object.keys(menuStyles));
const vignetteKeys = new Set(["day", "night"]);
function isMP3(src: unknown) {
  return typeof src === "string" && /^data:audio\/mpeg;base64,(?:SUQz|\/\/[A-Za-z0-9+\/])[A-Za-z0-9+\/]+={0,2}$/.test(src);
}
const trackKeys = new Set(["scene", "label", "credit", "src", "density"]);
const layerKeys = new Set([
  "image", "wing", "sky", "clouds", "gorge", "oak", "depth", "aurora",
  "meteor", "box", "pivot", "seconds", "frames"
]);
// macXenos 1.4 had these scenes built in, for Comet Cat. They now come with it.
const scenes = ["clouds", "gorge", "oak"] as const;

function checkKeys(obj: Record<string, unknown>, allowedKeys: Set<string>, label: string) {
  for (const key of Object.keys(obj)) {
    if (!allowedKeys.has(key)) throw Error(label);
  }
}

// File format compatibility and content releases evolve independently.
// Unversioned v1 packages are the initial release.
export function releaseOf(value: unknown): string {
  if (value === undefined) return "1.0.0";
  if (typeof value !== "string" || !/^(0|[1-9]\d{0,8})(?:\.(?:0|[1-9]\d{0,8})){2}$/.test(value)) {
    throw Error("Release");
  }
  return value;
}

export function appVersionOf(value: unknown): string | undefined {
  if (value === undefined) return undefined;
  if (typeof value !== "string" || !/^(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})(?:\.(0|[1-9]\d{0,8}))?$/.test(value)) {
    throw Error("MinAppVersion");
  }
  return value;
}

export function parseAppVersion(value: string): [number, number, number] | null {
  const match = /^(\d+)\.(\d+)(?:\.(\d+))?/.exec(value.trim());
  if (!match) return null;
  return [Number(match[1]), Number(match[2]), Number(match[3] ?? 0)];
}

export function supportsAppVersion(minAppVersion: string | undefined, current = getNative().appVersion): boolean {
  if (!minAppVersion) return true;
  const required = parseAppVersion(minAppVersion);
  if (!required) return false;
  const actual = parseAppVersion(current);
  // Before native state connects, keep installed packs loaded until appVersion arrives.
  if (!actual) return true;
  for (let i = 0; i < 3; i++) {
    if (actual[i] !== required[i]) return actual[i] > required[i];
  }
  return true;
}

export function newer(candidate: string, current: string) {
  const a = candidate.split(".").map(Number), b = current.split(".").map(Number);
  return (a[0] - b[0] || a[1] - b[1] || a[2] - b[2]) > 0;
}

function tuple(value: unknown, length: number) {
  return Array.isArray(value) && value.length === length &&
    value.every(n => Number.isFinite(n) && Math.abs(n) <= 400);
}

// A signed theme can change its title while keeping its installation and settings ID.
export const themeTitle = (item: { name: string; displayName?: string }) => item.displayName ?? item.name;
export function validTitle(value: unknown) {
  return typeof value === "string" && /^[\p{L}\p{N} _.-]{1,32}$/u.test(value) && !!value.trim();
}
const themeKeys = new Set([
  "version", "api", "release", "minAppVersion", "notes", "experimental", "name", "displayName", "chrome", "opens",
  "menu", "vignette", "ambience", "dayAmbience", "code", "css", "strings", "licenses"
]);
const isText = (value: unknown) => value === undefined || typeof value === "string";

/** Reads either kind of pack. A whole theme is { version: 2, name, release,
    theme, signature }: `theme` is the signed text of the rest. */
export async function openPack(text: string): Promise<ThemePack> {
  if (text.length > maxThemeBytes) throw Error("Size");
  const outer = JSON.parse(text);
  if (outer?.version !== 2) return parsePack(text);
  checkKeys(outer, new Set(["version", "name", "release", "theme", "signature"]), "Header");
  if (typeof outer.theme !== "string" || !await signed(outer.theme, outer.signature)) throw Error("Signature");
  const pack = JSON.parse(outer.theme);
  if (!pack || typeof pack !== "object" || Array.isArray(pack) || pack.version !== 2) throw Error("Header");
  checkHeader(pack);
  if (outer.name !== pack.name || outer.release !== pack.release) throw Error("Header");
  // A theme for a later macXenos says which in minAppVersion.
  if (pack.api !== API) throw Error(pack.minAppVersion ? "AppVersion:" + pack.minAppVersion : "Header");
  checkKeys(pack, themeKeys, "Header");
  if (pack.displayName !== undefined && !validTitle(pack.displayName)) throw Error("Header");
  checkTracks(pack, true);
  if (typeof pack.code !== "string" || !isText(pack.css) || (pack.opens !== undefined && pack.opens !== "day") ||
      (pack.chrome !== undefined && !/^(?!default$|blades$)[a-z][a-z-]{0,31}$/.test(pack.chrome))) throw Error("Header");
  return { ...pack, layout: "tiles", layers: [] };
}

export function parsePack(text: string): ThemePack {
  if (text.length > maxBytes || new TextEncoder().encode(text).byteLength > maxBytes) throw Error("Size");
  const pack = JSON.parse(text);
  if (!pack || typeof pack !== "object" || Array.isArray(pack)) throw Error("Header");
  checkKeys(pack, packKeys, "Header");
  checkHeader(pack);
  if (pack.version !== 1 || !["tiles", "blades"].includes(pack.layout) || !Array.isArray(pack.layers) ||
      !pack.layers.length || pack.layers.length > 16) throw Error("Header");
  if (pack.day !== undefined && (!Array.isArray(pack.day) || !pack.day.length || pack.day.length > 16))
    throw Error("Day");
  checkTracks(pack, !!pack.day);
  if (pack.character !== undefined && pack.character !== "tuxedo-cat") throw Error("Character");
  for (const layer of [...pack.layers, ...(pack.day ?? [])]) {
    if (!layer || typeof layer !== "object" || Array.isArray(layer)) throw Error("Layer");
    checkKeys(layer, layerKeys, "Layer");
    if ((layer.meteor !== undefined && (typeof layer.meteor !== "boolean" ||
        (layer.meteor && (!layer.frames || layer.wing || layer.aurora)))) ||
        (layer.wing !== undefined && typeof layer.wing !== "boolean") ||
        (layer.aurora !== undefined && typeof layer.aurora !== "boolean") ||
        (layer.depth !== undefined && !["near","far"].includes(layer.depth)) ||
        (layer.oak !== undefined && typeof layer.oak !== "boolean") ||
        (layer.gorge !== undefined && typeof layer.gorge !== "boolean") ||
        (layer.clouds !== undefined && typeof layer.clouds !== "boolean") ||
        (layer.sky !== undefined && typeof layer.sky !== "boolean") ||
        !tuple(layer.box, 4) || layer.box[2] <= 0 || layer.box[3] <= 0 ||
        (layer.pivot !== undefined && !tuple(layer.pivot, 2))) throw Error("Layer");
    if (layer.gorge || layer.oak) {
      if (layer.oak && (layer.gorge || layer.clouds)) throw Error("Oak");
      if (layer.image !== undefined || layer.frames || layer.wing || layer.sky || layer.aurora ||
          layer.meteor || layer.depth) throw Error("Gorge");
      continue;
    }
    if (typeof layer.image !== "string" || !/^data:image\/webp;base64,UklGR[A-Za-z0-9+/]+=*$/.test(layer.image))
      throw Error("Image");
    // Simple VP8 or extended still WebP, no animated containers.
    const header = atob(layer.image.slice(23, 63));
    const tag = header.slice(12, 16);
    if (header.slice(8, 12) !== "WEBP" ||
        !(tag === "VP8 " || tag === "VP8L" || (tag === "VP8X" && !(header.charCodeAt(20) & 2))))
      throw Error("Image");
    if (layer.frames !== undefined && (!Array.isArray(layer.frames) ||
        layer.frames.length < 2 || layer.frames.length > 64 ||
        !Number.isFinite(layer.seconds) || layer.seconds < 1 || layer.seconds > 600 ||
        !layer.frames.every((f: number[]) => tuple(f, 4) && f[3] >= 0 && f[3] <= 1)))
      throw Error("Animation");
  }
  pack.retired = !!pack.character || [...pack.layers, ...(pack.day ?? [])]
    .some(layer => scenes.some(scene => layer[scene]));
  return pack;
}

/** What both kinds of pack say about themselves. */
function checkHeader(pack: any) {
  if (typeof pack.name !== "string" ||
      !/^[\p{L}\p{N} _.-]{1,32}$/u.test(pack.name) || !pack.name.trim() ||
      (pack.experimental !== undefined && typeof pack.experimental !== "boolean")) throw Error("Header");
  pack.release = releaseOf(pack.release);
  pack.minAppVersion = appVersionOf(pack.minAppVersion);
  if (pack.notes !== undefined && (typeof pack.notes !== "string" || pack.notes.length > 600)) throw Error("Notes");
  if (pack.menu !== undefined) {
    if (!pack.menu || typeof pack.menu !== "object" || Array.isArray(pack.menu)) throw Error("Menu");
    checkKeys(pack.menu, menuKeys, "Menu");
    for (const [key, values] of Object.entries(menuStyles)) {
      const value = pack.menu[key];
      if (value !== undefined && !(values as readonly string[]).includes(value)) throw Error("Menu");
    }
  }
  if (pack.vignette !== undefined) {
    if (!pack.vignette || typeof pack.vignette !== "object" || Array.isArray(pack.vignette)) throw Error("Vignette");
    checkKeys(pack.vignette, vignetteKeys, "Vignette");
    if (![pack.vignette.day, pack.vignette.night]
        .every(value => Number.isFinite(value) && value >= 0 && value <= 1)) throw Error("Vignette");
  }
}

function checkTracks(pack: any, day: boolean) {
  if (pack.dayAmbience !== undefined && (!day || pack.dayAmbience?.scene !== "day" ||
      pack.ambience?.scene !== "night")) throw Error("Day audio");
  for (const track of [pack.ambience, pack.dayAmbience]) {
    if (track === undefined) continue;
    if (!track || typeof track !== "object" || Array.isArray(track)) throw Error("Audio");
    checkKeys(track, trackKeys, "Audio");
    if (track.density !== undefined) {
      const variants = track.density;
      if (!variants || typeof variants !== "object" || Array.isArray(variants) ||
          !isMP3(variants.low) || !isMP3(variants.high)) throw Error("Audio density");
      checkKeys(variants, new Set(["low", "high"]), "Audio density");
    }
    if (!["night","day","both"].includes(track.scene) ||
      typeof track.label !== "string" || !track.label.trim() || track.label.length > 32 ||
      (track.credit !== undefined && (typeof track.credit !== "string" || track.credit.length > 240)) ||
      !isMP3(track.src))
      throw Error("Audio");
  }
}


// Packaging stamps an obfuscated build marker on signed Patreon Experimental
// copies so experimental-only themes are gated on both the client and server.
const mask = [0x6d, 0x3a, 0x91, 0xc4, 0x52, 0xe7, 0x18, 0xa3, 0x4f, 0xd6, 0x2b, 0x89, 0x71, 0xf0, 0x3c, 0xbe];
function readAccess(): { enabled: boolean; token: string } {
  const raw = document.querySelector('meta[name="mx-r"]')?.getAttribute("content");
  if (raw) {
    try {
      const bin = atob(raw);
      const out = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) {
        out[i] = bin.charCodeAt(i) ^ mask[i & 15] ^ ((i * 29 + 7) & 0xff);
      }
      const decoded = new TextDecoder().decode(out);
      if (decoded.startsWith("mx1:")) return { enabled: true, token: decoded.slice(4) };
    } catch { /* Treat damaged markers as standard builds. */ }
  }
  if (import.meta.env.DEV && document.documentElement.dataset.edition === "patreon-experimental") {
    return { enabled: true, token: "" };
  }
  return { enabled: false, token: "" };
}

const access = readAccess();
export const experimentalEnabled = access.enabled;
export const experimentalToken = () => access.token;
export const demo = "Comet Cat";
// Free hosted themes and third-party files work for everyone.
// Packs marked experimental require a Patreon Experimental build.
export const allowedPack = (pack: { experimental?: boolean }) => !pack.experimental || experimentalEnabled;
const filenames = new Map<string, string>();
/** Files in the themes folder that hold no theme this app can use. */
const unusable = new Set<string>();
export function nightId(id: string) { return id.replace(/^day:/, "pack:"); }
export function removable(id: string) { return packs.has(nightId(id)); }
const usable = (pack: ThemePack) => !pack.retired && allowedPack(pack) &&
  supportsAppVersion(pack.minAppVersion) && !!runModule(pack);
/** The pack to show for a theme, or none: then the dashboard is Blades. */
export function packFor(id: string) {
  const pack = packs.get(nightId(id));
  if (!pack || !usable(pack)) return undefined;
  return id.startsWith("day:") && pack.version === 1 && !pack.day ? undefined : pack;
}
const none: ThemeModule = {};
/** What the theme brings of its own (theme-module.ts); nothing for Blades. */
export function moduleFor(id: string): ThemeModule {
  const pack = packFor(id);
  return pack && runModule(pack) || none;
}
export function installed() {
  return Array.from(packs.values()).filter(usable);
}
/** Every theme on this Mac that this edition may have, usable yet or not. */
export function kept() { return Array.from(packs.values()).filter(allowedPack); }
export const keptPack = (name: string) => kept().find(pack => pack.name === name);
export function packId(pack: ThemePack): PackId { return `pack:${pack.name}`; }
// Themes open in Night unless they say otherwise. Y switches either way.
export function openingId(id: PackId): PackId | `day:${string}` {
  const pack = packs.get(id);
  return pack?.opens === "day" ? `day:${pack.name}` : id;
}

export async function install(
  file: File,
  expected?: { name: string; release: string; file: string; experimental?: boolean; minAppVersion?: string },
  replacing?: ThemePack,
  /** The player asked for this release, older or not. */
  chosen = false
) {
  if (expected && !allowedPack(expected)) throw Error("Edition");
  if (file.size > maxThemeBytes) throw Error("Size");
  const text = await file.text();
  const pack = await openPack(text);
  if (!allowedPack(pack)) throw Error("Edition");
  if (!supportsAppVersion(pack.minAppVersion)) throw Error("AppVersion:" + pack.minAppVersion);
  if (expected && (pack.name !== expected.name || pack.release !== expected.release ||
      Boolean(pack.experimental) !== Boolean(expected.experimental) ||
      pack.minAppVersion !== expected.minAppVersion)) throw Error("Mismatch");
  if (pack.retired) throw Error("Retired");
  if (!runModule(pack)) throw Error("Module");
  let pixels = 0;
  for (const layer of [...pack.layers, ...(pack.day ?? [])]) {
    if (!layer.image) continue;
    const image = new Image();
    image.src = layer.image;
    await image.decode();
    pixels += image.naturalWidth * image.naturalHeight;
    if (pixels > 12_000_000) throw Error("Resolution");
  }
  const id = packId(pack);
  // Recheck identity after decoding. Removal or another update while
  // the request was in flight must win. A failed write leaves the old pack.
  if (replacing) {
    if (packs.get(id) !== replacing || !(chosen || newer(pack.release, replacing.release))) throw Error("Stale");
  } else if (packs.has(id)) throw Error("Duplicate");
  const filename = filenames.get(id) ?? freeName(expected?.file ?? pack.name + ".macxenostheme");
  await themeFile(replacing
    ? { action: "replace", file: filename, text, name: pack.name, release: replacing.release }
    : { action: "create", file: filename, text, name: pack.name });
  filenames.set(id, filename);
  packs.set(id, pack);
  return id;
}

/** A damaged or outdated file is left alone, and must not keep its theme from
    being installed again. */
function freeName(file: string) {
  let name = file;
  for (let i = 2; unusable.has(name.toLowerCase()); i++) name = file.replace(/(?=\.macxenostheme$)/, "-" + i);
  return name;
}

export async function removePack(id: string) {
  id = nightId(id);
  const pack = packs.get(id);
  const file = filenames.get(id);
  if (!file || !pack) return;
  await themeFile({ action: "remove", file, name: pack.name, release: pack.release });
  filenames.delete(id);
  packs.delete(id);
}

async function loadThemes() {
  const files = await themeFile({ action: "list" });
  if (!Array.isArray(files)) return;
  for (const file of files) {
    unusable.add(String(file).toLowerCase());
    try {
      const text = await themeFile({ action: "read", file });
      if (typeof text !== "string") continue;
      const pack = await openPack(text);
      if (!allowedPack(pack)) continue;
      const id = packId(pack);
      const current = packs.get(id);
      if (!current || newer(pack.release, current.release)) {
        packs.set(id, pack);
        filenames.set(id, file);
        unusable.delete(file.toLowerCase());
      }
    } catch { /* One damaged file must not block other themes. */ }
  }
  // Migrate legacy imports once. Never discard a failed or conflicting copy.
  for (const key of Object.keys(localStorage)) {
    if (!key.startsWith(prefix)) continue;
    try {
      const text = localStorage.getItem(key)!;
      const pack = parsePack(text);
      const id = packId(pack);
      if (!allowedPack(pack) || key !== prefix + id) continue;
      if (!packs.has(id)) {
        const file = pack.name + ".macxenostheme";
        await themeFile({ action: "create", name: pack.name, file, text });
        filenames.set(id, file);
        packs.set(id, pack);
      }
      if (filenames.has(id) && !newer(pack.release, packs.get(id)!.release)) {
        localStorage.removeItem(key);
      }
    } catch { /* Retry migration next launch. */ }
  }
}

export const themesReady = loadThemes().catch(() => { /* System themes remain available. */ });
