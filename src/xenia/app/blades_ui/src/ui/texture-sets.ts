import type { RecentTitle, TextureCacheEntry } from "../native";

/** Why a game's saved textures can go without being missed. */
export type Unneeded = "upscaler" | "library";

export const setKey = (entry: Pick<TextureCacheEntry, "titleFolder" | "filter">) =>
  `${entry.titleFolder}\0${entry.filter}`;

/**
 * Whether nothing uses a set any more: another upscaler (or AI model) is in
 * use, or the game is neither in a game folder nor among those played here.
 * Never one the player keeps, exported originals (somebody may be working on
 * them), or the running game's.
 */
export function whyUnneeded(
  entry: TextureCacheEntry,
  currentSet: string,
  games: readonly RecentTitle[],
  runningTitleId = ""
): Unneeded | null {
  if (!entry.generated || entry.keep) return null;
  const id = entry.titleId.toUpperCase();
  if (id && id === runningTitleId.toUpperCase()) return null;
  if (currentSet && entry.filter !== currentSet) return "upscaler";
  // Games whose ID isn't known yet might be this one.
  if (id && games.length && games.every((game) => game.titleId && game.titleId.toUpperCase() !== id)) {
    return "library";
  }
  return null;
}

/** The games using the most space first; a game's sets stay together. */
export function sortSets(entries: readonly TextureCacheEntry[]): TextureCacheEntry[] {
  const total = new Map<string, number>();
  for (const entry of entries) {
    total.set(entry.titleFolder, (total.get(entry.titleFolder) ?? 0) + entry.bytes);
  }
  return [...entries].sort(
    (a, b) =>
      total.get(b.titleFolder)! - total.get(a.titleFolder)! ||
      a.titleFolder.localeCompare(b.titleFolder) ||
      b.bytes - a.bytes ||
      a.filter.localeCompare(b.filter)
  );
}
