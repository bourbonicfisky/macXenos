import { getPreferences, setPreference } from "./preferences";
import { useSyncExternalStore } from "react";
import {
  allowedPack, appVersionOf, demo, experimentalEnabled, experimentalToken,
  install, installed, maxBytes, newer, nightId, packFor, releaseOf,
  supportsAppVersion, themesReady
} from "./theme-pack";
import { showToast } from "./toast";
import { t } from "../i18n";

export type Entry = {
  file: string;
  name: string;
  release: string;
  minAppVersion?: string;
  notes?: string;
  experimental?: boolean;
  preview?: string;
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
  const response = await fetch(url, {
    cache: "no-store",
    credentials: "omit",
    redirect: "error",
    headers,
    signal: AbortSignal.timeout(20000)
  });
  if (!response.ok || !response.body) throw Error("Unavailable");
  const reader = response.body.getReader();
  let size = 0;
  const chunks: BlobPart[] = [];
  for (;;) {
    const { value, done } = await reader.read();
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

export function parseEntries(entries: unknown): Entry[] {
  const names = new Set<string>();
  if (!Array.isArray(entries) || entries.length > 100) throw Error("Catalog");
  return entries.map(e => {
    if (!e || typeof e !== "object" || Array.isArray(e) ||
        typeof e.name !== "string" || !/^[\p{L}\p{N} _.-]{1,32}$/u.test(e.name) ||
        !e.name.trim() || names.has(e.name) || typeof e.file !== "string" ||
        !/^[a-z0-9-]+\.macxenostheme$/.test(e.file) ||
        (e.experimental !== undefined && typeof e.experimental !== "boolean")) throw Error("Entry");
    if (e.name === demo && (e.file !== "comet-cat.macxenostheme" || e.experimental)) throw Error("Demo");
    names.add(e.name);
    const preview = typeof e.preview === "string" && previewName.test(e.preview) ? e.preview : undefined;
    const minAppVersion = appVersionOf(e.minAppVersion);
    if (e.notes !== undefined && (typeof e.notes !== "string" || e.notes.length > 600)) throw Error("Entry");
    const notes = typeof e.notes === "string" && e.notes.trim() ? e.notes.trim() : undefined;
    const experimental = e.experimental === true ? true : undefined;
    return { name: e.name, file: e.file, release: releaseOf(e.release), minAppVersion, notes, experimental, preview };
  });
}

// Compare only the installed set, including inactive packs. One shared
// manifest avoids sending the player's theme list to the server.
function upgrades(entries: Entry[]) {
  const byName = new Map(entries.map(e => [e.name, e]));
  return installed().flatMap(pack => {
    const entry = byName.get(pack.name);
    return entry && allowedPack(entry) && supportsAppVersion(entry.minAppVersion) &&
      newer(entry.release, pack.release) ? [entry] : [];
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
  const names = new Set(installed().map(pack => pack.name));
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
  const current = packFor("pack:" + entry.name);
  if (!current) return;
  const file = await download(entry.file, maxBytes, Boolean(entry.experimental));
  const id = await install(file, entry, current);
  reconcileOffers();
  const active = getPreferences().theme;
  if (nightId(active) === id) setPreference("theme", packFor(active) ? active : id);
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
  // Native Sparkle is the only scheduler. A launch check may arrive
  // before the web view exists, and navigation may replay the same token.
  window.addEventListener("xenia-update-check", async event => {
    await themesReady;
    const token = (event as CustomEvent).detail;
    if (typeof token !== "string" || !token || token === last || !installed().length) return;
    last = token;
    try { localStorage.setItem(checkKey, token); } catch { /* In-memory deduplication. */ }
    void catalog(true).catch(() => { /* Quiet checks preserve installed versions when offline. */ });
  });
}
