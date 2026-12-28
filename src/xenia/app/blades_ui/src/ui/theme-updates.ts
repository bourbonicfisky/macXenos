import { getPreferences, setPreference } from "./preferences";
import { useSyncExternalStore } from "react";
import {
  validTitle, allowedPack, appVersionOf, demo, experimentalEnabled, experimentalToken,
  install, kept, keptPack, maxThemeBytes, newer, nightId, packFor, releaseOf,
  supportsAppVersion, themesReady, type ThemePack
} from "./theme-pack";
import { showToast } from "./toast";
import { getLanguage, t } from "../i18n";

/** One release of a theme, as a file on macXenos.com. */
export type Version = {
  file: string;
  release: string;
  minAppVersion?: string;
  /** The last macXenos it works in, when a later one needs a newer release. */
  maxAppVersion?: string;
  notes?: string;
};
/** A theme on macXenos.com. The release it speaks of is the newest this app can
    use; `versions` has all of those, newest first. */
export type Entry = Version & {
  name: string;
  displayName?: string;
  experimental?: boolean;
  preview?: string;
  /** What it is, in a line, by language. */
  description?: Record<string, string>;
  versions: Version[];
};
const base = "https://macxenos.com/themes/";

export async function download(file: string, limit: number, experimental = false) {
  if (!/^[a-z0-9-]+\.macxenostheme$/.test(file) && file !== "index.json") throw Error("Entry");
  if (experimental) {
    if (!experimentalEnabled) throw Error("Edition");
    const token = experimentalToken();
    const headers: Record<string, string> = token ? { "X-MacXenos-Access": token } : {};
    return fetchUrl(base + "download.php?file=" + encodeURIComponent(file), file, limit, headers);
  }
  return fetchUrl(base + file, file, limit);
}

const previewName = /^[a-z0-9-]{1,96}\.(jpg|webp|png)$/;
export async function previewFile(file: string) {
  if (!previewName.test(file)) throw Error("Preview");
  return fetchUrl(base + file, file, 160_000);
}

async function fetchUrl(url: string, file: string, limit: number, headers?: Record<string, string>) {
  // A slow connection may take its time; one that stops sending may not.
  const quiet = new AbortController();
  let timer = 0;
  const heard = () => {
    clearTimeout(timer);
    timer = window.setTimeout(() => quiet.abort(), 20000);
  };
  heard();
  try { return await receive(url, file, limit, quiet.signal, heard, headers); }
  finally { clearTimeout(timer); }
}

async function receive(url: string, file: string, limit: number, signal: AbortSignal, heard: () => void,
                       headers?: Record<string, string>) {
  const response = await fetch(url, {
    cache: "no-store",
    credentials: "omit",
    redirect: "error",
    headers,
    signal
  });
  if (!response.ok || !response.body) throw Error("Unavailable");
  const reader = response.body.getReader();
  let size = 0;
  const chunks: BlobPart[] = [];
  for (;;) {
    const { value, done } = await reader.read();
    heard();
    if (done) return new File(chunks, file);
    size += value.byteLength;
    if (size > limit) {
      await reader.cancel();
      throw Error("Size");
    }
    chunks.push(new Uint8Array(value));
  }
}

const cacheKey = "macxenos-theme-offers";
const checkKey = "macxenos-theme-check";
const listeners = new Set<() => void>();
let offers: Entry[] = [];
let pending: Promise<unknown[]> | undefined;

const fileName = /^[a-z0-9-]{1,96}\.macxenostheme$/;
function parseVersion(e: any): Version {
  if (!e || typeof e !== "object" || typeof e.file !== "string" || !fileName.test(e.file) ||
      (e.notes !== undefined && (typeof e.notes !== "string" || e.notes.length > 600))) throw Error("Entry");
  return {
    file: e.file, release: releaseOf(e.release), minAppVersion: appVersionOf(e.minAppVersion),
    maxAppVersion: appVersionOf(e.maxAppVersion), notes: e.notes?.trim() || undefined
  };
}
/** "1.4" as a last version still takes in 1.4.0, but not 1.4.1. */
const fits = ({ minAppVersion, maxAppVersion }: Version) => supportsAppVersion(minAppVersion) &&
  (!maxAppVersion || !supportsAppVersion(maxAppVersion) || !supportsAppVersion(after(maxAppVersion)));
function after(version: string) {
  const [major, minor, patch = 0] = version.split(".").map(Number);
  return `${major}.${minor}.${patch + 1}`;
}

export function parseEntries(entries: unknown): Entry[] {
  const names = new Set<string>();
  if (!Array.isArray(entries) || entries.length > 100) throw Error("Catalog");
  return entries.map(e => {
    const newest = parseVersion(e);
    if (!validTitle(e.name) || names.has(e.name) ||
        (e.displayName !== undefined && !validTitle(e.displayName)) ||
        (e.experimental !== undefined && typeof e.experimental !== "boolean") ||
        (e.versions !== undefined && (!Array.isArray(e.versions) || e.versions.length > 50))) throw Error("Entry");
    names.add(e.name);
    const all = [newest, ...(e.versions ?? []).map(parseVersion)]
      .filter((v, i, list) => list.findIndex(other => other.release === v.release) === i)
      .sort((a, b) => newer(a.release, b.release) ? -1 : 1);
    if (e.name === demo && (e.experimental || !all.every(v => v.file.startsWith("comet-cat")))) throw Error("Demo");
    const versions = all.filter(fits);
    const words = typeof e.description === "string" ? { en: e.description } : e.description;
    const description = words && typeof words === "object" && !Array.isArray(words) && typeof words.en === "string" &&
      Object.values(words).every(text => typeof text === "string" && text.length <= 200) ? words : undefined;
    return {
      ...versions[0] ?? all[0], name: e.name, displayName: e.displayName, experimental: e.experimental === true ? true : undefined,
      preview: typeof e.preview === "string" && previewName.test(e.preview) ? e.preview : undefined,
      description, versions
    };
  });
}
export const describe = ({ description }: Entry) => description?.[getLanguage()] ?? description?.en;

// Someone who went back to an older release is not asked to update until there
// is one they have not seen.
const pinKey = "macxenos-theme-pins";
function pins(): Record<string, string> {
  try { return JSON.parse(localStorage.getItem(pinKey) ?? "{}") ?? {}; } catch { return {}; }
}
function pin(name: string, seen?: string) {
  const all = pins();
  if (seen) all[name] = seen;
  else delete all[name];
  try { localStorage.setItem(pinKey, JSON.stringify(all)); } catch { /* This session only. */ }
}

// Compare only the installed set, including inactive packs. One shared
// manifest avoids sending the player's theme list to the server.
function upgrades(entries: Entry[]) {
  const byName = new Map(entries.map(e => [e.name, e]));
  const held = pins();
  return kept().flatMap(pack => {
    const entry = byName.get(pack.name);
    return entry && allowedPack(entry) && entry.versions.length &&
      newer(entry.release, held[pack.name] ?? pack.release) && newer(entry.release, pack.release) ? [entry] : [];
  });
}

async function fetchCatalog() {
  const index = JSON.parse(await (await download("index.json", 65536)).text());
  if (index?.version !== 1 || !Array.isArray(index.themes) || index.themes.length > 100)
    throw Error("Catalog");
  return index.themes as unknown[];
}

export async function catalog(installedOnly = false) {
  await themesReady;
  const all = await (pending ??= fetchCatalog().finally(() => { pending = undefined; }));
  const names = new Set(kept().map(pack => pack.name));
  const relevant = installedOnly ? all.filter(e =>
    e && typeof e === "object" && "name" in e && typeof e.name === "string" &&
    names.has(e.name) && allowedPack(e as { experimental?: boolean })
  ) : all;
  const entries = parseEntries(relevant);
  publishOffers(entries, installedOnly);
  const fresh = offers.filter(e => announced.get(e.name) !== e.release);
  if (fresh.length) {
    for (const e of fresh) announced.set(e.name, e.release);
    const [first] = fresh;
    const extra = fresh.length > 1 ? "  +" + (fresh.length - 1) : "";
    showToast(t("themes.available"), first.name + " v" + first.release + extra, { sound: false });
  }
  return entries;
}

// A pane visit and a native check can share the same catalog request.
const announced = new Map<string, string>();

const prompts = new Map<string, string>();

export function shouldPrompt(entry: Entry) {
  return prompts.get(entry.name) === entry.release;
}

export function deferUpdate(entry: Entry) {
  prompts.delete(entry.name);
  reconcileOffers();
}

export async function updateTheme(entry: Entry) {
  const current = keptPack(entry.name);
  if (!current) return;
  // The offer may come from the last session's cache, so ask for the newest
  // release the server has now.
  const listed = (await fetchCatalog()).filter(e =>
    e && typeof e === "object" && "name" in e && e.name === entry.name);
  entry = upgrades(parseEntries(listed))[0] ?? entry;
  await replace(entry, entry, current);
  pin(entry.name);
  reconcileOffers();
}

/** Brings an installed theme up to date as it is chosen; nothing when there is
    no newer release to fetch. Someone who went back to an older one keeps it, and
    offline, or on any failure, so does everyone. */
export function freshen(name: string): Promise<void> | undefined {
  const offered = () => offers.find(offer => offer.name === name);
  if (!navigator.onLine || !(pending || offered())) return;
  return (async () => {
    // The list is still on its way: wait for it, though not for long.
    if (pending) await Promise.race([catalog(), new Promise(done => setTimeout(done, 4000))]);
    const entry = offered();
    if (entry) await updateTheme(entry);
  })().catch(() => { /* It stays on offer. */ });
}

/** Puts another release in place of the installed one, older or newer. */
export async function useVersion(entry: Entry, version: Version) {
  const current = keptPack(entry.name);
  if (!current || current.release === version.release) return;
  await replace(entry, version, current, true);
  pin(entry.name, version.release === entry.release ? undefined : entry.release);
  reconcileOffers();
}

async function replace(entry: Entry, version: Version, current: ThemePack, chosen = false) {
  const file = await download(version.file, maxThemeBytes, Boolean(entry.experimental));
  const id = await install(file, { ...version, name: entry.name, experimental: entry.experimental }, current, chosen);
  const active = current.retired ? savedTheme() : getPreferences().theme;
  if (nightId(active) === id) setPreference("theme", packFor(active) ? active as typeof id : id);
}
/** The theme last chosen, even while it waits for an update. */
function savedTheme() {
  try { return localStorage.getItem("macxenos-theme") ?? ""; } catch { return ""; }
}

/** Themes made for 1.4 cannot be shown until they are updated, so that is done
    without asking. Offline it is tried again next time. */
async function renew() {
  await themesReady;
  if (!kept().some(pack => pack.retired)) return;
  const entries = parseEntries((await fetchCatalog()).filter(e => e && typeof e === "object" && "name" in e &&
    kept().some(pack => pack.retired && pack.name === e.name)));
  for (const entry of upgrades(entries)) await updateTheme(entry).catch(() => { /* It is offered as well. */ });
}

function publishOffers(entries: Entry[], prompt = false) {
  offers = upgrades(entries);
  if (prompt && navigator.onLine) {
    for (const e of offers) {
      if (announced.get(e.name) === e.release) continue;
      prompts.set(e.name, e.release);
      announced.set(e.name, e.release);
    }
  }
  try { localStorage.setItem(cacheKey, JSON.stringify(offers)); } catch { /* Session only. */ }
  for (const listener of listeners) listener();
}

export function reconcileOffers() {
  publishOffers(offers);
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

export function useThemeUpdates() {
  return useSyncExternalStore(subscribe, () => offers);
}

{
  let last = "";
  try {
    last = localStorage.getItem(checkKey) ?? "";
    const cached = parseEntries(JSON.parse(localStorage.getItem(cacheKey) ?? "[]"));
    void themesReady.then(() => publishOffers(cached, true));
  } catch { /* Ignore damaged cached metadata. */ }
  void renew().catch(() => { /* Next launch. */ });
  // Native Sparkle is the only scheduler. A launch check may arrive
  // before the web view exists, and navigation may replay the same token.
  window.addEventListener("xenia-update-check", async event => {
    await themesReady;
    const token = (event as CustomEvent).detail;
    if (typeof token !== "string" || !token || token === last || !kept().length) return;
    last = token;
    try { localStorage.setItem(checkKey, token); } catch { /* In-memory deduplication. */ }
    void catalog(true).catch(() => { /* Quiet checks preserve installed versions when offline. */ });
  });
}
