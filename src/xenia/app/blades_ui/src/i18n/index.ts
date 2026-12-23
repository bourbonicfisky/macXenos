import { useSyncExternalStore } from "react";
import { AVAILABLE, CATALOGS } from "./catalogs";
import { en, type MessageKey } from "./en";
import { format, pseudo, type MessageParams } from "./format";
import { localeForTag, matchLocale, SOURCE_LOCALE, type LocaleCode } from "./locales";

/**
 * The dashboard's text in the reader's language.
 *
 *   t("legend.back")                      "Back"
 *   t("allGames.achievements", { unlocked: 3, total: 50 })
 *
 * The language is the Dashboard language preference (System > Dashboard):
 * "Same as my Mac" by default, which picks the first of the Mac's preferred
 * languages that has a translation, else English. Any key a translation
 * lacks falls back to English.
 *
 * The pseudo-locale (PSEUDO), offered only in development and used by the
 * tests, accents every message so text that bypasses t() stands out.
 *
 * Numbers, dates, times and lists are formatted with Intl in the same
 * language (formatNumber, formatPercent, formatDate, formatTime, formatList),
 * in the Mac's own regional variant of it when it has one: a Mac set to
 * Canadian French reads the French text with fr-CA dates.
 */

export type { MessageKey } from "./en";
export { AVAILABLE } from "./catalogs";
export { LOCALES, type LocaleCode } from "./locales";

export const PSEUDO = "en-XA";
export type LanguageChoice = "system" | LocaleCode | typeof PSEUDO;
export type ActiveLanguage = LocaleCode | typeof PSEUDO;

let choice: LanguageChoice = "system";
// The Mac's preferred languages, most preferred first: the app reports them
// (NSLocale); in a browser, the browser's.
let systemLanguages: readonly string[] = typeof navigator === "undefined" ? [] : navigator.languages;
let active: ActiveLanguage = resolve();
const listeners = new Set<() => void>();

function resolve(): ActiveLanguage {
  if (choice === PSEUDO) return PSEUDO;
  if (choice !== "system") return AVAILABLE.includes(choice) ? choice : SOURCE_LOCALE;
  return matchLocale(systemLanguages, AVAILABLE);
}

function update() {
  const next = resolve();
  const changed = next !== active;
  active = next;
  if (typeof document !== "undefined") {
    document.documentElement.lang = next === PSEUDO ? "en" : next;
    document.title = t("dashboard.pageTitle");
  }
  if (!changed) return;
  for (const listener of listeners) listener();
}

/** Called by preferences.ts when the Dashboard language preference changes. */
export function setLanguageChoice(next: LanguageChoice) {
  choice = next;
  update();
}

/** Called with the app's state: the Mac's languages, when it reports them. */
export function setSystemLanguages(tags: readonly string[]) {
  if (!tags.length || tags.join() === systemLanguages.join()) return;
  systemLanguages = tags;
  update();
}

export function getLanguage(): ActiveLanguage {
  return active;
}

/**
 * The locale Intl formats in: the first of the Mac's languages that reads
 * the active language (en-GB, fr-CA, zh-Hant-TW), else the language itself.
 */
export function intlLocale(): string {
  if (active === PSEUDO) return "en";
  for (const tag of systemLanguages) {
    if (localeForTag(tag) !== active) continue;
    try {
      return Intl.getCanonicalLocales(tag)[0] ?? active;
    } catch {
      // Not a tag Intl knows; try the next.
    }
  }
  return active;
}

/** The text for `key` in the current language; English for any key the
    translation lacks. */
export function t(key: MessageKey, params?: MessageParams): string {
  if (active === PSEUDO) return format(pseudo(en[key]), params, "en");
  const message = CATALOGS[active]?.[key] ?? en[key];
  return format(message, params, intlLocale());
}

/** A theme's own words, by language, as its pack brings them. */
export type ThemeStrings = Record<string, Record<string, string>>;
let themeStrings: ThemeStrings = {};
/** Called when the theme changes (preferences.ts). */
export function setThemeStrings(strings: ThemeStrings = {}) { themeStrings = strings; }

/** t() for a theme: its own words first, then the dashboard's. */
export function themeText(key: string, params?: MessageParams): string {
  const own = themeStrings[active]?.[key] ?? themeStrings.en?.[key];
  if (own === undefined) return key in en ? t(key as MessageKey, params) : key;
  return format(active === PSEUDO ? pseudo(themeStrings.en[key]) : own, params, intlLocale());
}

export function formatNumber(value: number, options?: Intl.NumberFormatOptions): string {
  return new Intl.NumberFormat(intlLocale(), options).format(value);
}

/** 0.24 -> "24%" ("24 %" in French and German, "%24" in Turkish). */
export function formatPercent(fraction: number): string {
  return formatNumber(fraction, { style: "percent", maximumFractionDigits: 0 });
}

export function formatDate(date: Date, options: Intl.DateTimeFormatOptions): string {
  return new Intl.DateTimeFormat(intlLocale(), options).format(date);
}

export function formatTime(date: Date): string {
  return formatDate(date, { hour: "numeric", minute: "2-digit" });
}

/** ["a", "b", "c"] -> "a, b and c" ("a, b ou c" with "disjunction"). */
export function formatList(items: readonly string[], type: Intl.ListFormatType = "conjunction"): string {
  return new Intl.ListFormat(intlLocale(), { type }).format(items);
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/** The current language; a component using it redraws when it changes. */
export function useLanguage(): ActiveLanguage {
  return useSyncExternalStore(subscribe, getLanguage, getLanguage);
}
