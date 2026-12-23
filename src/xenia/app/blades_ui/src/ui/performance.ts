// How much each animated theme may ask of this Mac. Every scene takes its frame
// rate and picture size from here, so that a new theme cannot forget to.
import { getNative } from "../native";

export type Tier = "full" | "balanced" | "light";

/** What the chip's graphics can carry. The lines follow Geekbench's Metal
    scores: M4 Max and faster are full; under about 60,000 (M1 to M4) is light. */
export function tierOf(chip: string, lowPower = false): Tier {
  const [, generation, size] = /^Apple M(\d+)(?: (Pro|Max|Ultra))?/.exec(chip) ?? [];
  const n = Number(generation);
  // Not told yet: the middle, until the app says. Any other chip is slower.
  const tier = !chip ? "balanced" : !n ? "light" :
    size === "Ultra" && n >= 2 || size === "Max" && n >= 4 ? "full" :
    size || n >= 5 ? "balanced" : "light";
  return lowPower ? tier === "full" ? "balanced" : "light" : tier;
}
export function tier(): Tier {
  const { chip, lowPower } = getNative().mac;
  return tierOf(chip, lowPower);
}

/** Widest picture, in pixels, a scene may draw. */
const WIDEST = {
  /** Every surface shaded for real. */
  heavy: { full: 3840, balanced: 1920, light: 1280 },
  /** The same in WebGL, which has no upscaler. */
  plain: { full: 2560, balanced: 1920, light: 1280 },
  /** A sky and points of light. */
  sky: { full: 3840, balanced: 2560, light: 1920 }
} as const;
export const widest = (scene: keyof typeof WIDEST, level = 1, on = tier()) => Math.round(WIDEST[scene][on] * level);

/** How wide to draw a heavy scene that will fill `across` pixels, and whether
    the neural upscaler then doubles it. Past what the Mac may draw it is drawn
    at half size: up to 1080p of drawing, for anything under an M4 Max. */
export function plan(across: number, level = 1, on = tier()): { width: number; double: boolean } {
  const most = widest("heavy", level, on);
  if (across <= most) return { width: across, double: false };
  const half = across <= 1920 ? across / 2 : Math.max(across / 2, 1280);
  return { width: Math.round(Math.min(most, half)), double: true };
}

/** Steps a scene comes down by when it cannot keep up, and where it stops. */
export const LOWER = .8, LOWEST = .5;

/**
 * A scene's clock. `due` gives the milliseconds since the last frame when it is
 * time for another, else 0. When 60 frames take a sixth too long, `level` drops,
 * and scenes draw smaller; at the bottom, frames come less often.
 */
export function pacer(fps = 30) {
  let previous = 0, seen = 0, taken = 0, step = 1000 / fps;
  return {
    level: 1,
    /** After a pause, so that the wait does not count as a late frame. */
    restart(now: number) { previous = now; seen = taken = 0; },
    due(now: number) {
      const gap = now - previous;
      // A little early is on time: screens refresh in steps of their own.
      if (gap < step - 3) return 0;
      previous = now;
      taken += Math.min(gap, step * 4);
      if (++seen === 60) {
        if (taken > 60 * step * 7 / 6) {
          if (this.level > LOWEST) this.level = Math.max(LOWEST, this.level * LOWER);
          else step = 1000 / 20;
        }
        seen = taken = 0;
      }
      return Math.min(100, gap);
    }
  };
}
