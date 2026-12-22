import { themeFile } from "./theme-files";

// Theme artwork is passive raster data. Only numeric coordinates and timing
// reach CSS, never markup, external URLs or author-supplied styles.
export type PackId = `pack:${string}`;
type Layer = {
  image?: string;
  wing?: boolean;
  sky?: boolean;
  clouds?: boolean;
  gorge?: boolean;
  oak?: boolean;
  depth?: "far" | "near";
  aurora?: boolean;
  meteor?: boolean;
  box: [number, number, number, number];
  pivot?: [number, number];
  seconds?: number;
  frames?: [number, number, number, number][];
};
type Track = { scene: "night" | "day" | "both"; label: string; credit?: string; src: string };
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
  version: 1;
  release: string;
  name: string;
  layout: "tiles" | "blades";
  vignette?: { day: number; night: number };
  character?: "tuxedo-cat";
  ambience?: Track;
  dayAmbience?: Track & { scene: "day" };
  layers: Layer[];
  day?: Layer[];
};
export const maxBytes = 2_000_000;
const prefix = "macxenos-art-";
const packs = new Map<string, ThemePack>();

// File format compatibility and content releases evolve independently.
// Unversioned v1 packages are the initial release.
export function releaseOf(value: unknown): string {
  if (value === undefined) return "1.0.0";
  if (typeof value !== "string" || !/^(0|[1-9]\d{0,8})(?:\.(?:0|[1-9]\d{0,8})){2}$/.test(value)) {
    throw Error("Release");
  }
  return value;
}

export function newer(candidate: string, current: string) {
  const a = candidate.split(".").map(Number), b = current.split(".").map(Number);
  return (a[0] - b[0] || a[1] - b[1] || a[2] - b[2]) > 0;
}

function tuple(value: unknown, length: number) {
  return Array.isArray(value) && value.length === length &&
    value.every(n => Number.isFinite(n) && Math.abs(n) <= 400);
}

export function parsePack(text: string): ThemePack {
  if (text.length > maxBytes || new TextEncoder().encode(text).byteLength > maxBytes) throw Error("Size");
  const pack = JSON.parse(text);
  if (pack?.version !== 1 || typeof pack.name !== "string" ||
      !/^[\p{L}\p{N} _.-]{1,32}$/u.test(pack.name) || !pack.name.trim() ||
      !["tiles", "blades"].includes(pack.layout) || !Array.isArray(pack.layers) ||
      !pack.layers.length || pack.layers.length > 16) throw Error("Header");
  pack.release = releaseOf(pack.release);
  if (pack.menu !== undefined) {
    if (!pack.menu || typeof pack.menu !== "object" || Array.isArray(pack.menu)) throw Error("Menu");
    for (const [key, values] of Object.entries(menuStyles)) {
      const value = pack.menu[key];
      if (value !== undefined && !(values as readonly string[]).includes(value)) throw Error("Menu");
    }
  }
  if (pack.vignette !== undefined && ![pack.vignette?.day, pack.vignette?.night]
      .every(value => Number.isFinite(value) && value >= 0 && value <= 1)) throw Error("Vignette");
  if (pack.dayAmbience !== undefined && (!pack.day || pack.dayAmbience?.scene !== "day" ||
      pack.ambience?.scene !== "night")) throw Error("Day audio");
  for (const track of [pack.ambience, pack.dayAmbience]) {
    if (track === undefined) continue;
    if (!["night","day","both"].includes(track?.scene) ||
      typeof track.label !== "string" || !track.label.trim() || track.label.length > 32 ||
      (track.credit !== undefined && (typeof track.credit !== "string" || track.credit.length > 240)) ||
      typeof track.src !== "string" || !/^data:audio\/mpeg;base64,(?:SUQz|\/\/[A-Za-z0-9+\/])[A-Za-z0-9+\/]+={0,2}$/.test(track.src))
      throw Error("Audio");
  }
  if (pack.day !== undefined && (!Array.isArray(pack.day) || !pack.day.length || pack.day.length > 16))
    throw Error("Day");
  if (pack.character !== undefined && pack.character !== "tuxedo-cat") throw Error("Character");
  for (const layer of [...pack.layers, ...(pack.day ?? [])]) {
    if ((layer?.meteor !== undefined && (typeof layer.meteor !== "boolean" ||
        (layer.meteor && (!layer.frames || layer.wing || layer.aurora)))) ||
        (layer?.aurora !== undefined && typeof layer.aurora !== "boolean") ||
        (layer?.depth !== undefined && !["near","far"].includes(layer.depth)) ||
        (layer?.oak !== undefined && typeof layer.oak !== "boolean") ||
        (layer?.gorge !== undefined && typeof layer.gorge !== "boolean") ||
        (layer?.clouds !== undefined && typeof layer.clouds !== "boolean") ||
        (layer?.sky !== undefined && typeof layer.sky !== "boolean") ||
        !tuple(layer?.box, 4) || layer.box[2] <= 0 || layer.box[3] <= 0 ||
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
  return pack;
}

// Only the packaging step stamps this on the signed Patreon Experimental copy.
export const downloadsEnabled = document.documentElement.dataset.edition === "patreon-experimental";
export const demo = "Comet Cat";
export const allowed = (name: string) => downloadsEnabled || name === demo;
const filenames = new Map<string, string>();
export function nightId(id: string) { return id.replace(/^day:/, "pack:"); }
export function removable(id: string) { return packs.has(nightId(id)); }
export function packFor(id: string) {
  const pack = packs.get(nightId(id));
  return id.startsWith("day:") && !pack?.day ? undefined : pack;
}
export function installed() { return Array.from(packs.values()); }
export function packId(pack: ThemePack): PackId { return `pack:${pack.name}`; }

export async function install(file: File, expected?: { name: string; release: string; file: string }, replacing?: ThemePack) {
  if (!downloadsEnabled && (expected?.name !== demo || expected.file !== "comet-cat.macxenostheme")) throw Error("Edition");
  if (file.size > maxBytes) throw Error("Size");
  const text = await file.text();
  const pack = parsePack(text);
  if (expected && (pack.name !== expected.name || pack.release !== expected.release)) throw Error("Mismatch");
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
    if (packs.get(id) !== replacing || !newer(pack.release, replacing.release)) throw Error("Stale");
  } else if (packs.has(id)) throw Error("Duplicate");
  const filename = filenames.get(id) ?? expected?.file ?? pack.name + ".macxenostheme";
  await themeFile(replacing
    ? { action: "replace", file: filename, text, name: pack.name, release: replacing.release }
    : { action: "create", file: filename, text, name: pack.name });
  filenames.set(id, filename);
  packs.set(id, pack);
  return id;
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
    try {
      const text = await themeFile({ action: "read", file });
      if (typeof text !== "string") continue;
      const pack = parsePack(text);
      if (!allowed(pack.name)) continue;
      const id = packId(pack);
      const current = packs.get(id);
      if (!current || newer(pack.release, current.release)) {
        packs.set(id, pack);
        filenames.set(id, file);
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
      if (!allowed(pack.name) || key !== prefix + id) continue;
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
