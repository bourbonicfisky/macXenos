#!/usr/bin/env node
// Standalone validator for macXenos .macxenostheme packages (version 1, anyone's
// pictures and sounds; version 2, macXenos's own signed themes) and hosted
// themes/index.json catalogs. Runs offline with zero third-party dependencies.
//
// Usage:
//   npm run validate:theme -- <pack.macxenostheme | index.json | themes-dir> [...]
//   npm run validate:theme -- --app-version 1.4 themes/
//   npm run validate:theme -- --json path/to/theme.macxenostheme

import { existsSync, lstatSync, readFileSync, statSync } from "node:fs";
import { basename, dirname, join, resolve } from "node:path";
import { createPublicKey, verify } from "node:crypto";
import { fileURLToPath, pathToFileURL } from "node:url";

export const MAX_PACK_BYTES = 2_000_000;
export const MAX_THEME_BYTES = 64_000_000;
export const MAX_CATALOG_BYTES = 65_536;
export const MAX_PREVIEW_BYTES = 160_000;
export const MAX_PREVIEW_WIDTH = 1280;
export const MAX_PREVIEW_HEIGHT = 720;
export const MAX_PIXELS = 12_000_000;
export const DEMO_NAME = "Comet Cat";
export const DEMO_FILE = "comet-cat.macxenostheme";

const MENU_STYLES = {
  categories: ["both", "icons", "labels"],
  list: ["inline", "stacked", "text"],
  buttons: ["panel", "plain"],
  options: ["wrap", "list"],
  headings: ["normal", "compact", "hidden"]
};

const PACK_KEYS = new Set([
  "version", "release", "minAppVersion", "notes", "experimental", "name", "layout",
  "menu", "vignette", "character", "ambience", "dayAmbience", "layers", "day"
]);
const MENU_KEYS = new Set(Object.keys(MENU_STYLES));
const VIGNETTE_KEYS = new Set(["day", "night"]);
const TRACK_KEYS = new Set(["scene", "label", "credit", "src", "density"]);
const LAYER_KEYS = new Set([
  "image", "wing", "sky", "clouds", "gorge", "oak", "depth", "aurora",
  "meteor", "box", "pivot", "seconds", "frames"
]);
const ENTRY_KEYS = new Set([
  "name", "displayName", "file", "release", "minAppVersion", "maxAppVersion", "notes", "experimental", "preview", "description", "versions"
]);
const VERSION_KEYS = new Set(["file", "release", "minAppVersion", "maxAppVersion", "notes"]);
const SIGNED_KEYS = new Set(["version", "name", "release", "theme", "signature"]);
const THEME_KEYS = new Set([
  "version", "api", "release", "minAppVersion", "notes", "experimental", "name", "displayName", "chrome", "opens",
  "menu", "vignette", "ambience", "dayAmbience", "code", "css", "strings", "licenses"
]);

const NAME_RE = /^[\p{L}\p{N} _.-]{1,32}$/u;
const RELEASE_RE = /^(0|[1-9]\d{0,8})(?:\.(?:0|[1-9]\d{0,8})){2}$/;
const APP_VER_RE = /^(0|[1-9]\d{0,8})\.(0|[1-9]\d{0,8})(?:\.(0|[1-9]\d{0,8}))?$/;
const SLUG_FILE_RE = /^[a-z0-9-]{1,96}\.macxenostheme$/;
const PREVIEW_RE = /^[a-z0-9-]{1,96}\.(jpg|webp|png)$/;
const WEBP_DATA_RE = /^data:image\/webp;base64,UklGR[A-Za-z0-9+/]+=*$/;
const MP3_DATA_RE = /^data:audio\/mpeg;base64,(?:SUQz|\/\/[A-Za-z0-9+/])[A-Za-z0-9+/]+={0,2}$/;

function parseAppVersion(value) {
  const m = /^(\d+)\.(\d+)(?:\.(\d+))?/.exec(String(value).trim());
  if (!m) return null;
  return [Number(m[1]), Number(m[2]), Number(m[3] ?? 0)];
}

export function supportsAppVersion(minAppVersion, appVersion) {
  if (!minAppVersion || !appVersion) return true;
  const req = parseAppVersion(minAppVersion);
  const act = parseAppVersion(appVersion);
  if (!req || !act) return false;
  for (let i = 0; i < 3; i++) {
    if (act[i] !== req[i]) return act[i] > req[i];
  }
  return true;
}

function isPlainObject(v) {
  return !!v && typeof v === "object" && !Array.isArray(v);
}

function checkUnknownKeys(obj, allowed, path, errors) {
  for (const key of Object.keys(obj)) {
    if (!allowed.has(key)) errors.push(`${path}: unknown key "${key}"`);
  }
}

function isTuple(v, len) {
  return Array.isArray(v) && v.length === len &&
    v.every((n) => typeof n === "number" && Number.isFinite(n) && Math.abs(n) <= 400);
}

/** Parse static WebP dimensions from raw bytes. Rejects animated WebP. */
export function parseWebPInfo(buf) {
  if (buf.length < 30) return { error: "WebP data too short" };
  if (buf.toString("ascii", 0, 4) !== "RIFF" || buf.toString("ascii", 8, 12) !== "WEBP") {
    return { error: "not a RIFF/WEBP container" };
  }
  const tag = buf.toString("ascii", 12, 16);
  if (tag === "VP8 ") {
    if (buf[23] !== 0x9d || buf[24] !== 0x01 || buf[25] !== 0x2a) {
      return { error: "invalid VP8 keyframe signature" };
    }
    const width = buf.readUInt16LE(26) & 0x3fff;
    const height = buf.readUInt16LE(28) & 0x3fff;
    return { format: "VP8", width, height };
  }
  if (tag === "VP8L") {
    if (buf[20] !== 0x2f) return { error: "invalid VP8L signature" };
    const bits = buf.readUInt32LE(21);
    const width = (bits & 0x3fff) + 1;
    const height = ((bits >>> 14) & 0x3fff) + 1;
    return { format: "VP8L", width, height };
  }
  if (tag === "VP8X") {
    if ((buf[20] & 0x02) !== 0) return { error: "animated WebP is not allowed" };
    const width = (buf[24] | (buf[25] << 8) | (buf[26] << 16)) + 1;
    const height = (buf[27] | (buf[28] << 8) | (buf[29] << 16)) + 1;
    return { format: "VP8X", width, height };
  }
  return { error: `unsupported WebP chunk "${tag}"` };
}

/** Parse dimensions of a preview image (.jpg, .png, or .webp). */
export function parsePreviewImage(buf, ext) {
  if (ext === ".webp") return parseWebPInfo(buf);
  if (ext === ".png") {
    const sig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    if (buf.length < 24 || !buf.subarray(0, 8).equals(sig) || buf.toString("ascii", 12, 16) !== "IHDR") {
      return { error: "invalid PNG header" };
    }
    return { format: "PNG", width: buf.readUInt32BE(16), height: buf.readUInt32BE(20) };
  }
  if (ext === ".jpg") {
    if (buf.length < 4 || buf[0] !== 0xff || buf[1] !== 0xd8) {
      return { error: "invalid JPEG header" };
    }
    let pos = 2;
    while (pos + 4 <= buf.length) {
      while (pos < buf.length && buf[pos] === 0xff) pos++;
      if (pos >= buf.length) break;
      const marker = buf[pos++];
      if (marker === 0xd9 || marker === 0xda) break; // EOI / SOS
      if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) continue;
      if (pos + 2 > buf.length) break;
      const len = buf.readUInt16BE(pos);
      if (len < 2 || pos + len > buf.length) break;
      const isSof = (marker >= 0xc0 && marker <= 0xc3) ||
        (marker >= 0xc5 && marker <= 0xc7) ||
        (marker >= 0xc9 && marker <= 0xcb) ||
        (marker >= 0xcd && marker <= 0xcf);
      if (isSof && len >= 7) {
        return { format: "JPEG", height: buf.readUInt16BE(pos + 3), width: buf.readUInt16BE(pos + 5) };
      }
      pos += len;
    }
    return { error: "JPEG SOF frame dimensions not found" };
  }
  return { error: `unsupported preview extension "${ext}"` };
}

/** The key macXenos trusts, from the app's own source. */
function trustedKey() {
  const source = readFileSync(join(dirname(fileURLToPath(import.meta.url)), "../src/ui/theme-signature.ts"), "utf8");
  const point = Buffer.from(/PUBLIC = "([^"]+)"/.exec(source)[1], "base64");
  return createPublicKey({ format: "jwk", key: {
    kty: "EC", crv: "P-256", x: point.subarray(1, 33).toString("base64url"), y: point.subarray(33).toString("base64url")
  } });
}

/** One of macXenos's own themes: signed, with code. */
function validateTheme(outer, bytes, { appVersion }) {
  const errors = [], warnings = [];
  const fail = () => ({ ok: false, errors, warnings, stats: { bytes } });
  if (bytes > MAX_THEME_BYTES) errors.push(`theme size ${bytes.toLocaleString()} bytes exceeds ${MAX_THEME_BYTES.toLocaleString()} byte limit`);
  checkUnknownKeys(outer, SIGNED_KEYS, "root", errors);
  if (typeof outer.theme !== "string" || typeof outer.signature !== "string") {
    errors.push("a version 2 theme needs theme and signature strings");
    return fail();
  }
  if (!verify("sha256", Buffer.from(outer.theme), { key: trustedKey(), dsaEncoding: "ieee-p1363" }, Buffer.from(outer.signature, "base64")))
    errors.push("not signed by macXenos: only its own themes may carry code");
  let theme;
  try { theme = JSON.parse(outer.theme); } catch (e) { errors.push(`invalid JSON in theme: ${e.message}`); }
  if (!isPlainObject(theme)) return fail();
  checkUnknownKeys(theme, THEME_KEYS, "theme", errors);
  if (theme.version !== 2 || theme.api !== 1) errors.push("theme must have version 2 and api 1");
  if (theme.name !== outer.name || theme.release !== outer.release) errors.push("name and release differ inside and outside the signature");
  if (theme.displayName !== undefined && (typeof theme.displayName !== "string" || !NAME_RE.test(theme.displayName) || !theme.displayName.trim())) errors.push("displayName is invalid");
  if (typeof theme.name !== "string" || !NAME_RE.test(theme.name)) errors.push("name is invalid");
  if (typeof theme.release !== "string" || !RELEASE_RE.test(theme.release)) errors.push("release must be semver X.Y.Z");
  if (typeof theme.minAppVersion !== "string" || !APP_VER_RE.test(theme.minAppVersion) || !supportsAppVersion("1.4.1", theme.minAppVersion))
    errors.push("minAppVersion must be 1.4.1 or later");
  else if (appVersion && !supportsAppVersion(theme.minAppVersion, appVersion))
    errors.push(`pack requires macXenos ${theme.minAppVersion}+ (target --app-version is ${appVersion})`);
  if (theme.name === DEMO_NAME && theme.experimental) errors.push(`${DEMO_NAME} is the free demo and must not set experimental: true`);
  if (typeof theme.code !== "string" || !theme.code) errors.push("code is missing");
  return {
    ok: !errors.length, errors, warnings, pack: theme,
    stats: { name: theme.name, release: theme.release, minAppVersion: theme.minAppVersion ?? null,
      experimental: Boolean(theme.experimental), layout: "theme", bytes, imageLayers: 0, totalPixels: 0 }
  };
}

export function validatePack(text, { appVersion } = {}) {
  const errors = [];
  const warnings = [];
  const bytes = Buffer.byteLength(text, "utf8");
  if (bytes === 0) errors.push("pack is empty");

  let pack;
  try {
    pack = JSON.parse(text);
  } catch (e) {
    return { ok: false, errors: [`invalid JSON: ${e.message}`], warnings, stats: { bytes } };
  }

  if (!isPlainObject(pack)) {
    return { ok: false, errors: ["root value must be a JSON object"], warnings, stats: { bytes } };
  }
  if (pack.version === 2) return validateTheme(pack, bytes, { appVersion });
  if (bytes > MAX_PACK_BYTES) {
    errors.push(`pack size ${bytes.toLocaleString()} bytes exceeds ${MAX_PACK_BYTES.toLocaleString()} byte limit`);
  }
  checkUnknownKeys(pack, PACK_KEYS, "root", errors);

  if (pack.version !== 1) errors.push(`version must be 1 (got ${JSON.stringify(pack.version)})`);
  if (typeof pack.name !== "string" || !NAME_RE.test(pack.name) || !pack.name.trim()) {
    errors.push("name must be 1–32 letters, numbers, spaces, dots, hyphens or underscores");
  }
  const release = pack.release === undefined ? "1.0.0" : pack.release;
  if (typeof release !== "string" || !RELEASE_RE.test(release)) {
    errors.push(`release must be semver X.Y.Z (got ${JSON.stringify(pack.release)})`);
  } else if (pack.release === undefined) {
    warnings.push('release omitted; defaults to "1.0.0" (set an explicit release for updates)');
  }
  if (pack.minAppVersion !== undefined) {
    if (typeof pack.minAppVersion !== "string" || !APP_VER_RE.test(pack.minAppVersion)) {
      errors.push(`minAppVersion must be X.Y or X.Y.Z (got ${JSON.stringify(pack.minAppVersion)})`);
    } else if (appVersion && !supportsAppVersion(pack.minAppVersion, appVersion)) {
      errors.push(`pack requires macXenos ${pack.minAppVersion}+ (target --app-version is ${appVersion})`);
    }
  } else {
    warnings.push('minAppVersion omitted; consider setting e.g. "1.4" so older builds reject incompatible packs');
  }
  if (pack.experimental !== undefined && typeof pack.experimental !== "boolean") {
    errors.push("experimental must be a boolean");
  }
  if (pack.notes !== undefined && (typeof pack.notes !== "string" || pack.notes.length > 600)) {
    errors.push("notes must be a plain-text string up to 600 characters");
  }
  if (pack.name === DEMO_NAME && pack.experimental === true) {
    errors.push(`${DEMO_NAME} is the free demo and must not set experimental: true`);
  }
  if (!["tiles", "blades"].includes(pack.layout)) {
    errors.push(`layout must be "tiles" or "blades" (got ${JSON.stringify(pack.layout)})`);
  }

  if (pack.menu !== undefined) {
    if (!isPlainObject(pack.menu)) {
      errors.push("menu must be an object");
    } else {
      checkUnknownKeys(pack.menu, MENU_KEYS, "menu", errors);
      for (const [k, allowed] of Object.entries(MENU_STYLES)) {
        if (pack.menu[k] !== undefined && !allowed.includes(pack.menu[k])) {
          errors.push(`menu.${k} must be one of ${allowed.join(", ")} (got ${JSON.stringify(pack.menu[k])})`);
        }
      }
    }
  }

  if (pack.vignette !== undefined) {
    if (!isPlainObject(pack.vignette)) {
      errors.push("vignette must be an object with numeric day and night values in 0..1");
    } else {
      checkUnknownKeys(pack.vignette, VIGNETTE_KEYS, "vignette", errors);
      for (const k of ["day", "night"]) {
        const v = pack.vignette[k];
        if (typeof v !== "number" || !Number.isFinite(v) || v < 0 || v > 1) {
          errors.push(`vignette.${k} must be a number in 0..1`);
        }
      }
    }
  }

  if (pack.character !== undefined && pack.character !== "tuxedo-cat") {
    errors.push(`character must be "tuxedo-cat" or omitted (got ${JSON.stringify(pack.character)})`);
  }

  if (pack.dayAmbience !== undefined) {
    if (!pack.day || pack.dayAmbience?.scene !== "day" || pack.ambience?.scene !== "night") {
      errors.push('dayAmbience requires day layers, dayAmbience.scene === "day", and ambience.scene === "night"');
    }
  }
  for (const [field, track] of [["ambience", pack.ambience], ["dayAmbience", pack.dayAmbience]]) {
    if (track === undefined) continue;
    if (!isPlainObject(track)) {
      errors.push(`${field} must be an object`);
      continue;
    }
    checkUnknownKeys(track, TRACK_KEYS, field, errors);
    if (!["night", "day", "both"].includes(track.scene)) {
      errors.push(`${field}.scene must be "night", "day", or "both"`);
    }
    if (typeof track.label !== "string" || !track.label.trim() || track.label.length > 32) {
      errors.push(`${field}.label must be a non-empty string up to 32 characters`);
    }
    if (track.credit !== undefined && (typeof track.credit !== "string" || track.credit.length > 240)) {
      errors.push(`${field}.credit must be a string up to 240 characters`);
    }
    if (track.density !== undefined) {
      const v = track.density;
      if (!isPlainObject(v) || Object.keys(v).length !== 2 ||
          ![v.low, v.high].every(src => typeof src === "string" && MP3_DATA_RE.test(src))) {
        errors.push(field + ".density requires low and high embedded MP3 data URLs");
      }
    }
    if (typeof track.src !== "string" || !MP3_DATA_RE.test(track.src)) {
      errors.push(`${field}.src must be a valid base64 MP3 data URL (data:audio/mpeg;base64,...)`);
    }
  }

  if (!Array.isArray(pack.layers) || pack.layers.length < 1 || pack.layers.length > 16) {
    errors.push("layers must be an array of 1–16 layers");
  }
  if (pack.day !== undefined && (!Array.isArray(pack.day) || pack.day.length < 1 || pack.day.length > 16)) {
    errors.push("day must be an array of 1–16 layers when present");
  }

  let totalPixels = 0;
  let imageLayers = 0;
  const sceneLists = [
    ["layers", Array.isArray(pack.layers) ? pack.layers : []],
    ["day", Array.isArray(pack.day) ? pack.day : []]
  ];
  for (const [sceneName, list] of sceneLists) {
    let meshCount = 0;
    list.forEach((layer, i) => {
      const loc = `${sceneName}[${i}]`;
      if (!isPlainObject(layer)) {
        errors.push(`${loc}: must be an object`);
        return;
      }
      checkUnknownKeys(layer, LAYER_KEYS, loc, errors);
      for (const flag of ["meteor", "wing", "aurora", "oak", "gorge", "clouds", "sky"]) {
        if (layer[flag] !== undefined && typeof layer[flag] !== "boolean") {
          errors.push(`${loc}.${flag} must be a boolean`);
        }
      }
      if (layer.meteor && (!layer.frames || layer.wing || layer.aurora)) {
        errors.push(`${loc}: meteor layer requires frames and cannot combine with wing or aurora`);
      }
      if (layer.depth !== undefined && !["near", "far"].includes(layer.depth)) {
        errors.push(`${loc}.depth must be "near" or "far"`);
      }
      if (!isTuple(layer.box, 4) || layer.box[2] <= 0 || layer.box[3] <= 0) {
        errors.push(`${loc}.box must be [left, top, width, height] within ±400 with width > 0 and height > 0`);
      }
      if (layer.pivot !== undefined && !isTuple(layer.pivot, 2)) {
        errors.push(`${loc}.pivot must be [x, y] within ±400`);
      }
      if (layer.gorge || layer.oak) {
        meshCount++;
        if (layer.oak && (layer.gorge || layer.clouds)) {
          errors.push(`${loc}: oak cannot combine with gorge or clouds`);
        }
        if (layer.image !== undefined || layer.frames || layer.wing || layer.sky ||
            layer.aurora || layer.meteor || layer.depth) {
          errors.push(`${loc}: procedural gorge/oak layer cannot set image, frames, wing, sky, aurora, meteor, or depth`);
        }
        return;
      }
      if (typeof layer.image !== "string" || !WEBP_DATA_RE.test(layer.image)) {
        errors.push(`${loc}.image must be a static WebP base64 data URL (data:image/webp;base64,UklGR...)`);
      } else {
        const raw = Buffer.from(layer.image.slice("data:image/webp;base64,".length), "base64");
        const info = parseWebPInfo(raw);
        if (info.error) {
          errors.push(`${loc}.image: ${info.error}`);
        } else if (!info.width || !info.height) {
          errors.push(`${loc}.image: zero dimensions (${info.width}x${info.height})`);
        } else {
          imageLayers++;
          totalPixels += info.width * info.height;
        }
      }
      if (layer.frames !== undefined) {
        if (!Array.isArray(layer.frames) || layer.frames.length < 2 || layer.frames.length > 64) {
          errors.push(`${loc}.frames must have 2–64 tuples`);
        } else if (!layer.frames.every((f) => isTuple(f, 4) && f[3] >= 0 && f[3] <= 1)) {
          errors.push(`${loc}.frames entries must be [x, y, deg, opacity] within ±400 and opacity 0..1`);
        }
        if (typeof layer.seconds !== "number" || !Number.isFinite(layer.seconds) ||
            layer.seconds < 1 || layer.seconds > 600) {
          errors.push(`${loc}.seconds must be 1–600 when frames are provided`);
        }
      }
    });
    if (meshCount > 1) {
      warnings.push(`${sceneName}: has ${meshCount} gorge/oak layers; only the first renders`);
    }
  }

  // 1.4 had these scenes in the app. From 1.5 they are part of Comet Cat.
  const retired = pack.character !== undefined ||
    sceneLists.some(([, list]) => list.some(layer => layer?.gorge || layer?.oak || layer?.clouds));
  if (retired) {
    const message = "character, gorge, oak and clouds only work in macXenos 1.4";
    if (appVersion && supportsAppVersion("1.4.1", appVersion)) errors.push(message);
    else warnings.push(message);
  }

  if (totalPixels > MAX_PIXELS) {
    errors.push(`decoded image pixels ${totalPixels.toLocaleString()} exceed ${MAX_PIXELS.toLocaleString()} limit`);
  }
  if (bytes > MAX_PACK_BYTES * 0.9 && bytes <= MAX_PACK_BYTES) {
    warnings.push(`pack uses ${((bytes / MAX_PACK_BYTES) * 100).toFixed(1)}% of the 2,000,000 byte cap (${(MAX_PACK_BYTES - bytes).toLocaleString()} bytes left)`);
  }

  return {
    ok: errors.length === 0,
    errors,
    warnings,
    pack,
    stats: {
      name: pack.name,
      release,
      minAppVersion: pack.minAppVersion ?? null,
      experimental: Boolean(pack.experimental),
      layout: pack.layout,
      bytes,
      imageLayers,
      totalPixels
    }
  };
}

export function validateCatalog(indexPath, { appVersion } = {}) {
  const errors = [];
  const warnings = [];
  const dir = dirname(indexPath);
  const text = readFileSync(indexPath, "utf8");
  const bytes = Buffer.byteLength(text, "utf8");
  if (bytes > MAX_CATALOG_BYTES) {
    errors.push(`index.json is ${bytes} bytes (max ${MAX_CATALOG_BYTES})`);
  }

  let catalog;
  try {
    catalog = JSON.parse(text);
  } catch (e) {
    return { ok: false, errors: [`invalid JSON in index.json: ${e.message}`], warnings, entries: [] };
  }

  if (!isPlainObject(catalog) || catalog.version !== 1 || !Array.isArray(catalog.themes) || catalog.themes.length > 100) {
    return { ok: false, errors: ["index.json must have version: 1 and a themes array of up to 100 entries"], warnings, entries: [] };
  }

  const seenNames = new Set();
  // Packs too large for the repository: their size and SHA-256, by file name.
  let elsewhere = {};
  const listPath = join(dir, "packs", "elsewhere.json");
  if (existsSync(listPath)) {
    try { elsewhere = JSON.parse(readFileSync(listPath, "utf8")); } catch { /* Reported below. */ }
    if (!isPlainObject(elsewhere) || !Object.keys(elsewhere).length || !Object.entries(elsewhere).every(([file, it]) => SLUG_FILE_RE.test(file) && isPlainObject(it) &&
        Number.isInteger(it.bytes) && it.bytes > 0 && it.bytes <= MAX_THEME_BYTES && /^[0-9a-f]{64}$/.test(it.sha256))) {
      errors.push("packs/elsewhere.json must map file names to { bytes, sha256 }");
      elsewhere = {};
    }
  }
  const seenFiles = new Set();
  const entries = [];

  catalog.themes.forEach((entry, idx) => {
    const loc = `themes[${idx}]`;
    if (!isPlainObject(entry)) {
      errors.push(`${loc}: must be an object`);
      return;
    }
    checkUnknownKeys(entry, ENTRY_KEYS, loc, errors);
    if (entry.displayName !== undefined && (typeof entry.displayName !== "string" || !NAME_RE.test(entry.displayName) || !entry.displayName.trim())) errors.push(`${loc}: displayName is invalid`);
    if (typeof entry.name !== "string" || !NAME_RE.test(entry.name) || !entry.name.trim()) {
      errors.push(`${loc}.name is invalid`);
    } else if (seenNames.has(entry.name)) {
      errors.push(`${loc}: duplicate theme name "${entry.name}"`);
    } else {
      seenNames.add(entry.name);
    }

    if (typeof entry.file !== "string" || !SLUG_FILE_RE.test(entry.file)) {
      errors.push(`${loc}.file must match ^[a-z0-9-]{1,96}\\.macxenostheme$`);
    } else if (seenFiles.has(entry.file)) {
      errors.push(`${loc}: duplicate filename "${entry.file}"`);
    } else {
      seenFiles.add(entry.file);
    }

    const release = entry.release === undefined ? "1.0.0" : entry.release;
    if (typeof release !== "string" || !RELEASE_RE.test(release)) {
      errors.push(`${loc}.release must be semver X.Y.Z`);
    }
    if (entry.minAppVersion !== undefined && (typeof entry.minAppVersion !== "string" || !APP_VER_RE.test(entry.minAppVersion))) {
      errors.push(`${loc}.minAppVersion must be X.Y or X.Y.Z`);
    }
    if (entry.experimental !== undefined && typeof entry.experimental !== "boolean") {
      errors.push(`${loc}.experimental must be a boolean`);
    }
    if (entry.notes !== undefined && (typeof entry.notes !== "string" || entry.notes.length > 600)) {
      errors.push(`${loc}.notes must be a plain-text string up to 600 characters`);
    }
    if (entry.name === DEMO_NAME && (entry.file !== DEMO_FILE || entry.experimental === true)) {
      errors.push(`${loc}: ${DEMO_NAME} must use file "${DEMO_FILE}" and must not be experimental`);
    }

    // Validate preview image if present
    if (entry.preview !== undefined) {
      if (typeof entry.preview !== "string" || !PREVIEW_RE.test(entry.preview)) {
        errors.push(`${loc}.preview must be lowercase letters/digits/hyphens ending in .jpg, .webp, or .png`);
      } else {
        const previewPath = join(dir, entry.preview);
        if (!existsSync(previewPath)) {
          errors.push(`${loc}: preview file missing: ${previewPath}`);
        } else if (lstatSync(previewPath).isSymbolicLink()) {
          errors.push(`${loc}: preview file must not be a symlink: ${previewPath}`);
        } else {
          const buf = readFileSync(previewPath);
          if (buf.length > MAX_PREVIEW_BYTES) {
            errors.push(`${loc}: preview ${entry.preview} is ${buf.length} bytes (max ${MAX_PREVIEW_BYTES})`);
          }
          const ext = entry.preview.slice(entry.preview.lastIndexOf("."));
          const info = parsePreviewImage(buf, ext);
          if (info.error) {
            errors.push(`${loc}: preview ${entry.preview}: ${info.error}`);
          } else if (info.width > MAX_PREVIEW_WIDTH || info.height > MAX_PREVIEW_HEIGHT) {
            errors.push(`${loc}: preview ${entry.preview} is ${info.width}×${info.height} (max ${MAX_PREVIEW_WIDTH}×${MAX_PREVIEW_HEIGHT})`);
          }
        }
      }
    }

    if (entry.description !== undefined && (!isPlainObject(entry.description) || typeof entry.description.en !== "string" ||
        !Object.values(entry.description).every(text => typeof text === "string" && text && text.length <= 200))) {
      errors.push(`${loc}.description must map language codes to up to 200 characters, with "en"`);
    }
    const versions = entry.versions === undefined ? [] : entry.versions;
    if (!Array.isArray(versions) || versions.length > 50) errors.push(`${loc}.versions must be an array of up to 50`);
    else versions.forEach((version, i) => {
      const at = `${loc}.versions[${i}]`;
      if (!isPlainObject(version)) return errors.push(`${at}: must be an object`);
      checkUnknownKeys(version, VERSION_KEYS, at, errors);
      if (typeof version.file !== "string" || !SLUG_FILE_RE.test(version.file)) errors.push(`${at}.file is invalid`);
      else if (seenFiles.has(version.file)) errors.push(`${at}: duplicate filename "${version.file}"`);
      else {
        seenFiles.add(version.file);
        checkFile(version, version.release, at);
      }
    });
    for (const { maxAppVersion } of [entry, ...(Array.isArray(versions) ? versions : [])]) {
      if (maxAppVersion !== undefined && (typeof maxAppVersion !== "string" || !APP_VER_RE.test(maxAppVersion)))
        errors.push(`${loc}: maxAppVersion must be X.Y or X.Y.Z`);
    }

    // Cross-check referenced pack file
    if (typeof entry.file === "string" && SLUG_FILE_RE.test(entry.file)) checkFile(entry, release, loc);

    function checkFile(version, release, loc) {
      const { file, minAppVersion, maxAppVersion } = version;
      const expectedPath = entry.experimental === true
        ? join(dir, "packs", file)
        : join(dir, file);
      if (entry.experimental === true && existsSync(join(dir, file))) {
        errors.push(`${loc}: experimental pack ${file} must live in packs/, not the public root`);
      }
      const kept = entry.experimental === true ? elsewhere[file] : undefined;
      if (!existsSync(expectedPath) && kept) {
        warnings.push(`${loc}: ${file} is kept on the site only (npm run check:site-packs compares it)`);
      } else if (!existsSync(expectedPath)) {
        errors.push(`${loc}: referenced pack missing at ${expectedPath}`);
      } else if (lstatSync(expectedPath).isSymbolicLink()) {
        errors.push(`${loc}: pack file must not be a symlink: ${expectedPath}`);
      } else {
        const res = validatePack(readFileSync(expectedPath, "utf8"), { appVersion: maxAppVersion ?? appVersion });
        for (const err of res.errors) errors.push(`${loc} (${file}): ${err}`);
        for (const warn of res.warnings) warnings.push(`${loc} (${file}): ${warn}`);
        if (res.pack) {
          if (res.pack.name !== entry.name) {
            errors.push(`${loc}: catalog name "${entry.name}" !== pack name "${res.pack.name}"`);
          }
          const packRelease = res.pack.release ?? "1.0.0";
          if (packRelease !== release) {
            errors.push(`${loc}: catalog release "${release}" !== pack release "${packRelease}"`);
          }
          if ((res.pack.minAppVersion ?? undefined) !== (minAppVersion ?? undefined)) {
            errors.push(`${loc}: catalog minAppVersion ${JSON.stringify(minAppVersion)} !== pack minAppVersion ${JSON.stringify(res.pack.minAppVersion)}`);
          }
          if (Boolean(res.pack.experimental) !== Boolean(entry.experimental)) {
            errors.push(`${loc}: catalog experimental (${Boolean(entry.experimental)}) !== pack experimental (${Boolean(res.pack.experimental)})`);
          }
        }
        entries.push({ entry, version, packStats: res.stats });
      }
    }
  });

  return { ok: errors.length === 0, errors, warnings, entries };
}

function runCli(argv) {
  let appVersion;
  let asJson = false;
  const targets = [];

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--help" || arg === "-h") {
      console.log(`Usage: validate-theme.mjs [--app-version X.Y] [--json] <file-or-dir> [...]

Validates macXenos v1 .macxenostheme files, index.json catalogs, or a hosted
themes directory (index.json + packs + previews).`);
      return 0;
    } else if (arg === "--json") {
      asJson = true;
    } else if (arg === "--app-version") {
      appVersion = argv[++i];
      if (!appVersion || !APP_VER_RE.test(appVersion)) {
        console.error(`error: --app-version must be X.Y or X.Y.Z (got ${JSON.stringify(appVersion)})`);
        return 2;
      }
    } else if (arg.startsWith("-")) {
      console.error(`error: unknown flag ${arg}`);
      return 2;
    } else {
      targets.push(arg);
    }
  }

  if (!targets.length) {
    console.error("error: specify at least one .macxenostheme file, index.json, or directory");
    return 2;
  }

  const results = [];
  let failed = 0;

  for (const rawTarget of targets) {
    const target = resolve(rawTarget);
    if (!existsSync(target)) {
      failed++;
      results.push({ target: rawTarget, ok: false, errors: ["path does not exist"], warnings: [] });
      continue;
    }
    const st = statSync(target);
    if (st.isDirectory()) {
      const idx = join(target, "index.json");
      if (!existsSync(idx)) {
        failed++;
        results.push({ target: rawTarget, ok: false, errors: ["directory has no index.json"], warnings: [] });
        continue;
      }
      const res = validateCatalog(idx, { appVersion });
      if (!res.ok) failed++;
      results.push({ target: rawTarget, kind: "catalog", ...res });
    } else if (basename(target) === "index.json") {
      const res = validateCatalog(target, { appVersion });
      if (!res.ok) failed++;
      results.push({ target: rawTarget, kind: "catalog", ...res });
    } else {
      const res = validatePack(readFileSync(target, "utf8"), { appVersion });
      if (!res.ok) failed++;
      results.push({ target: rawTarget, kind: "pack", ok: res.ok, errors: res.errors, warnings: res.warnings, stats: res.stats });
    }
  }

  if (asJson) {
    console.log(JSON.stringify(results, null, 2));
  } else {
    for (const r of results) {
      if (r.kind === "pack" && r.stats?.name) {
        const s = r.stats;
        const meta = `${s.name} v${s.release}` +
          (s.minAppVersion ? ` (macXenos ${s.minAppVersion}+)` : "") +
          (s.experimental ? " [experimental]" : "") +
          ` · ${s.bytes.toLocaleString()} B · ${s.totalPixels.toLocaleString()} px`;
        console.log(`${r.ok ? "ok   " : "FAIL "} ${r.target} — ${meta}`);
      } else {
        console.log(`${r.ok ? "ok   " : "FAIL "} ${r.target}`);
      }
      for (const warn of r.warnings ?? []) console.log(`  warn: ${warn}`);
      for (const err of r.errors ?? []) console.log(`  err:  ${err}`);
    }
  }
  return failed ? 1 : 0;
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  process.exit(runCli(process.argv.slice(2)));
}
