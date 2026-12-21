/**
 * Smart large library scrolling for All Games (iPod QuickScroll style).
 *
 * When a library has more than SMART_SCROLL_THRESHOLD (100) games and the
 * "Smart large library scrolling" Dashboard preference is on, holding Up or
 * Down continuously transitions from single-item / single-row scrolling into
 * paced letter-by-letter (or group-by-group) jumping.
 *
 * Crucially, once in letter mode, jumps are strictly paced to
 * SMART_SCROLL_LETTER_INTERVAL_MS (380 ms) regardless of OS keyboard repeat
 * rate (~30 ms) or controller repeat rate (110 ms), so the cursor steps
 * deliberately across letters instead of blasting from A to Z in under a second.
 * Releasing or reversing direction immediately exits letter mode so fine
 * per-game selection feels instant.
 */

export const SMART_SCROLL_THRESHOLD = 100;
/** Consecutive vertical steps in one direction before letter mode can engage. */
export const SMART_SCROLL_ENGAGE_STEPS = 7;
/** Continuous hold duration (ms) in one direction before letter mode engages. */
export const SMART_SCROLL_ENGAGE_MS = 850;
/** Pause (ms) between vertical steps that ends a scroll streak. */
export const SMART_SCROLL_STREAK_TIMEOUT_MS = 480;
/** Strict minimum interval (ms) between letter jumps while in letter mode. */
export const SMART_SCROLL_LETTER_INTERVAL_MS = 380;
/** How long (ms) the letter HUD lingers after the user stops scrolling. */
export const SMART_SCROLL_HUD_HOLD_MS = 950;

export type SmartScrollSort = "recent" | "alpha" | "leastRecent" | "alphaReverse";

export type SmartScrollGame = {
  lastPlayed: number;
};

export type SmartScrollBucket = {
  /** Compact symbol displayed in the HUD and index rail ("★", "#", "A".."Z", year, etc.). */
  key: string;
  /** True when this bucket groups played games in recency sort. */
  isRecent?: boolean;
  /** First item index in the sorted games array belonging to this bucket. */
  firstIndex: number;
  /** Last item index in the sorted games array belonging to this bucket. */
  lastIndex: number;
  /** Number of games in this bucket. */
  count: number;
};

export type SmartScrollIndex = {
  buckets: SmartScrollBucket[];
  /** Maps each game index [0..games.length-1] to its bucket index. */
  itemToBucket: number[];
};

/** Leading letter bucket for a title: Latin A–Z (accent-stripped), "#" for
    digits/symbols, or the uppercased first character for non-Latin scripts. */
export function titleBucketKey(title: string): string {
  const trimmed = title.trim();
  if (!trimmed) return "#";
  // Strip combining marks so É -> E, Ü -> U, Ñ -> N, etc.
  const stripped = trimmed.normalize("NFD").replace(/[\u0300-\u036f]/g, "");
  // Find the first letter or digit (skip leading quotes/punctuation like "(Disc 1)" or "...").
  const match = stripped.match(/[\p{L}\p{N}]/u);
  if (!match) return "#";
  const ch = match[0];
  if (/[0-9]/.test(ch)) return "#";
  const upper = ch.toUpperCase();
  if (/^[A-Z]$/.test(upper)) return upper;
  return upper;
}

/** Build ordered jump buckets matching the exact order of `games`. */
export function buildSmartScrollIndex<T extends SmartScrollGame>(
  games: readonly T[],
  sort: SmartScrollSort,
  titleOf: (game: T) => string
): SmartScrollIndex {
  const buckets: SmartScrollBucket[] = [];
  const itemToBucket: number[] = new Array(games.length);
  if (!games.length) return { buckets, itemToBucket };

  const byRecency = sort === "recent" || sort === "leastRecent";
  // If sorted by recency and many played titles span multiple years, split
  // played titles by year so large played histories stay navigable too.
  let splitPlayedByYear = false;
  if (byRecency) {
    let playedCount = 0;
    const years = new Set<number>();
    for (const game of games) {
      if (game.lastPlayed > 0) {
        playedCount++;
        years.add(new Date(game.lastPlayed * 1000).getFullYear());
      }
    }
    splitPlayedByYear = playedCount > 24 && years.size > 1;
  }

  for (let i = 0; i < games.length; i++) {
    const game = games[i];
    let key: string;
    let isRecent = false;
    if (byRecency && game.lastPlayed > 0) {
      isRecent = true;
      key = splitPlayedByYear ? String(new Date(game.lastPlayed * 1000).getFullYear()) : "★";
    } else {
      key = titleBucketKey(titleOf(game));
    }

    const last = buckets[buckets.length - 1];
    if (last && last.key === key && Boolean(last.isRecent) === isRecent) {
      last.lastIndex = i;
      last.count++;
      itemToBucket[i] = buckets.length - 1;
    } else {
      buckets.push({
        key,
        ...(isRecent ? { isRecent: true } : {}),
        firstIndex: i,
        lastIndex: i,
        count: 1
      });
      itemToBucket[i] = buckets.length - 1;
    }
  }

  return { buckets, itemToBucket };
}

export type SmartScrollAction =
  | { kind: "normal" }
  | { kind: "suppress" }
  | {
      kind: "jump";
      targetIndex: number;
      bucketIndex: number;
      enteredMode: boolean;
      atBoundary: boolean;
    };

/**
 * Stateful vertical-scroll streak tracker & paced letter jumper.
 * Pure TypeScript with an explicit `now` timestamp so tests can verify exact
 * timing without flaky timers.
 */
export class SmartScrollController {
  private dir: -1 | 1 | 0 = 0;
  private streakSteps = 0;
  private streakStartMs = 0;
  private lastEventMs = 0;
  private letterMode = false;
  private lastJumpMs = 0;

  get engaged(): boolean {
    return this.letterMode;
  }

  reset(): void {
    this.dir = 0;
    this.streakSteps = 0;
    this.streakStartMs = 0;
    this.lastEventMs = 0;
    this.letterMode = false;
    this.lastJumpMs = 0;
  }

  /** Called on keyup / explicit stop so the next tap is always single-item. */
  release(): void {
    this.reset();
  }

  onVerticalStep(
    dir: -1 | 1,
    focusIndex: number,
    now: number,
    index: SmartScrollIndex
  ): SmartScrollAction {
    if (index.buckets.length < 2 || index.itemToBucket.length === 0) {
      this.reset();
      return { kind: "normal" };
    }

    const sameDir = this.dir === dir;
    const withinStreak = sameDir && this.lastEventMs > 0 && now - this.lastEventMs <= SMART_SCROLL_STREAK_TIMEOUT_MS;

    if (!withinStreak) {
      // Fresh press, direction reversal, or pause > timeout: back to single-item precision.
      this.dir = dir;
      this.streakSteps = 1;
      this.streakStartMs = now;
      this.lastEventMs = now;
      this.letterMode = false;
      this.lastJumpMs = 0;
      return { kind: "normal" };
    }

    this.lastEventMs = now;
    this.streakSteps++;

    let enteredMode = false;
    if (!this.letterMode) {
      const elapsed = now - this.streakStartMs;
      if (this.streakSteps >= SMART_SCROLL_ENGAGE_STEPS && elapsed >= SMART_SCROLL_ENGAGE_MS) {
        this.letterMode = true;
        enteredMode = true;
      } else {
        return { kind: "normal" };
      }
    } else if (now - this.lastJumpMs < SMART_SCROLL_LETTER_INTERVAL_MS) {
      // Pacing throttle: absorb rapid keyboard/pad repeats so letters never blast past.
      return { kind: "suppress" };
    }

    const clampedFocus = Math.max(0, Math.min(focusIndex, index.itemToBucket.length - 1));
    const curBucketIdx = index.itemToBucket[clampedFocus] ?? 0;
    const curBucket = index.buckets[curBucketIdx];

    let targetBucketIdx: number;
    let targetIndex: number;
    let atBoundary = false;

    if (dir > 0) {
      if (curBucketIdx < index.buckets.length - 1) {
        targetBucketIdx = curBucketIdx + 1;
        targetIndex = index.buckets[targetBucketIdx].firstIndex;
      } else {
        targetBucketIdx = curBucketIdx;
        targetIndex = curBucket.lastIndex;
        atBoundary = clampedFocus === targetIndex;
      }
    } else {
      if (clampedFocus > curBucket.firstIndex) {
        // When moving up from the middle of a letter, snap to that letter's top first.
        targetBucketIdx = curBucketIdx;
        targetIndex = curBucket.firstIndex;
      } else if (curBucketIdx > 0) {
        targetBucketIdx = curBucketIdx - 1;
        targetIndex = index.buckets[targetBucketIdx].firstIndex;
      } else {
        targetBucketIdx = 0;
        targetIndex = 0;
        atBoundary = clampedFocus === 0;
      }
    }

    this.lastJumpMs = now;
    return {
      kind: "jump",
      targetIndex,
      bucketIndex: targetBucketIdx,
      enteredMode,
      atBoundary
    };
  }
}
