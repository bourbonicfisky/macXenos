/* Moving a cursor over tiles of different sizes, for themes that lay their rows
   out in two directions (theme-module.ts, Hub). */
export type Cell = { c: number; r: number; w: number; h: number };

/** Set while one category hands the cursor to the next (blade-menu.tsx takes it). */
export const arriving: { current: { side: "left" | "right"; row: number } | null } = { current: null };

/** The tile the d-pad reaches from `from`, or -1 at the group's edge. */
export function tileToward(cells: Cell[], from: number, key: string): number {
  const at = cells[from];
  if (!at) return -1;
  const across = key === "ArrowLeft" || key === "ArrowRight";
  let best = -1, least = Infinity;
  cells.forEach((to, index) => {
    const gap = key === "ArrowLeft" ? at.c - (to.c + to.w) : key === "ArrowRight" ? to.c - (at.c + at.w)
      : key === "ArrowUp" ? at.r - (to.r + to.h) : to.r - (at.r + at.h);
    if (gap < 0) return;
    // Beside it, not diagonal; the topmost or leftmost of several.
    const [a, aSize, b, bSize] = across ? [at.r, at.h, to.r, to.h] : [at.c, at.w, to.c, to.w];
    if (b >= a + aSize || a >= b + bSize) return;
    const cost = gap * 10 + b;
    if (cost < least) { least = cost; best = index; }
  });
  return best;
}

/** Coming in from the next category lands on the near side, at the same height. */
export function tileAtEdge(cells: Cell[], columns: number, side: "left" | "right", row: number): number {
  const column = side === "left" ? 0 : columns - 1;
  return Math.max(0, cells.findIndex(({ c, r, w, h }) => c <= column && column < c + w && r <= row && row < r + h));
}
