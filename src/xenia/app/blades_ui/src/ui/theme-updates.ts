import { getPreferences, setPreference } from "./preferences";
import { useSyncExternalStore } from "react";
import { packFor, install, maxBytes, nightId, allowed, demo, themesReady, downloadsEnabled, installed, newer, releaseOf } from "./theme-pack";
import { showToast } from "./toast";
import { t } from "../i18n";

export type Entry = { file: string; name: string; release: string; preview?: string };
const base = "https://macxenos.com/themes/";

export async function download(file: string, limit: number) {
  if (!/^[a-z0-9-]+\.macxenostheme$/.test(file) && file !== "index.json") throw Error("Entry");
  if (!downloadsEnabled && file !== "index.json" && file !== "comet-cat.macxenostheme") throw Error("Edition");
  return fetchFile(file, limit);
}

const previewName = /^[a-z0-9-]{1,96}\.(jpg|webp|png)$/;
export async function previewFile(file: string) {
  if (!previewName.test(file)) throw Error("Preview");
  return fetchFile(file, 160_000);
}

async function fetchFile(file: string, limit: number) {
  const response = await fetch(base + file, {
    cache: "no-store", credentials: "omit", redirect: "error", signal: AbortSignal.timeout(20000)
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
    if (typeof e?.name !== "string" || !/^[\p{L}\p{N} _.-]{1,32}$/u.test(e.name) ||
        !e.name.trim() || names.has(e.name) || typeof e.file !== "string" ||
        !/^[a-z0-9-]+\.macxenostheme$/.test(e.file)) throw Error("Entry");
    if (e.name === demo && e.file !== "comet-cat.macxenostheme") throw Error("Demo");
    names.add(e.name);
    const preview = typeof e.preview === "string" && previewName.test(e.preview) ? e.preview : undefined;
    return { name: e.name, file: e.file, release: releaseOf(e.release), preview };
  });
}

// Compare only the installed set, including inactive packs. One shared
// manifest avoids sending the player's theme list to the server.
function upgrades(entries: Entry[]) {
  const byName = new Map(entries.map(e => [e.name, e]));
  return installed().flatMap(pack => {
    const entry = byName.get(pack.name);
    return entry && newer(entry.release, pack.release) ? [entry] : [];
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
    allowed(e.name) && (!installedOnly || names.has(e.name))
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
  const file = await download(entry.file, maxBytes);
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
