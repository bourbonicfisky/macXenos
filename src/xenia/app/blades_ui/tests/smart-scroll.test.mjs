import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  buildSmartScrollIndex,
  SMART_SCROLL_ENGAGE_MS,
  SMART_SCROLL_ENGAGE_STEPS,
  SMART_SCROLL_LETTER_INTERVAL_MS,
  SMART_SCROLL_STREAK_TIMEOUT_MS,
  SMART_SCROLL_THRESHOLD,
  SmartScrollController,
  titleBucketKey
} from "../src/ui/smart-scroll.ts";

describe("smart-scroll bucket indexing", () => {
  it("normalizes Latin letters, diacritics, digits, and punctuation", () => {
    assert.equal(titleBucketKey("Halo 3"), "H");
    assert.equal(titleBucketKey("bioshock"), "B");
    assert.equal(titleBucketKey("Élite Beat"), "E");
    assert.equal(titleBucketKey("007: Blood Stone"), "#");
    assert.equal(titleBucketKey("50 Cent: Blood on the Sand"), "#");
    assert.equal(titleBucketKey("...Test"), "T");
    assert.equal(titleBucketKey("!!!"), "#");
    assert.equal(titleBucketKey(""), "#");
  });

  it("builds ordered buckets for alpha and alphaReverse", () => {
    const games = [
      { name: "007", lastPlayed: 0 },
      { name: "Alan Wake", lastPlayed: 0 },
      { name: "Assassin's Creed", lastPlayed: 0 },
      { name: "BioShock", lastPlayed: 0 },
      { name: "Halo 3", lastPlayed: 0 }
    ];
    const alpha = buildSmartScrollIndex(games, "alpha", (g) => g.name);
    assert.deepEqual(
      alpha.buckets.map((b) => [b.key, b.firstIndex, b.lastIndex, b.count]),
      [
        ["#", 0, 0, 1],
        ["A", 1, 2, 2],
        ["B", 3, 3, 1],
        ["H", 4, 4, 1]
      ]
    );
    assert.deepEqual(alpha.itemToBucket, [0, 1, 1, 2, 3]);

    const rev = [...games].reverse();
    const alphaRev = buildSmartScrollIndex(rev, "alphaReverse", (g) => g.name);
    assert.deepEqual(
      alphaRev.buckets.map((b) => b.key),
      ["H", "B", "A", "#"]
    );
  });

  it("groups played titles under Recent and unplayed titles by letter in recent sort", () => {
    const games = [
      { name: "Halo 3", lastPlayed: 1_700_000_000 },
      { name: "BioShock", lastPlayed: 1_699_000_000 },
      { name: "Alan Wake", lastPlayed: 0 },
      { name: "Crysis 3", lastPlayed: 0 }
    ];
    const idx = buildSmartScrollIndex(games, "recent", (g) => g.name);
    assert.deepEqual(
      idx.buckets.map((b) => ({ key: b.key, isRecent: !!b.isRecent, first: b.firstIndex, count: b.count })),
      [
        { key: "★", isRecent: true, first: 0, count: 2 },
        { key: "A", isRecent: false, first: 2, count: 1 },
        { key: "C", isRecent: false, first: 3, count: 1 }
      ]
    );
  });
});

describe("SmartScrollController pacing and state machine", () => {
  // Build a >100-game alphabetical library across letters A..Z (5 games per letter = 130 games).
  const games = [];
  for (let code = 65; code <= 90; code++) {
    const letter = String.fromCharCode(code);
    for (let n = 1; n <= 5; n++) {
      games.push({ name: `${letter} Game ${n}`, lastPlayed: 0 });
    }
  }
  assert.ok(games.length > SMART_SCROLL_THRESHOLD);
  const index = buildSmartScrollIndex(games, "alpha", (g) => g.name);

  it("stays in single-item mode for taps and short holds", () => {
    const ctrl = new SmartScrollController();
    let t = 1000;
    for (let i = 0; i < SMART_SCROLL_ENGAGE_STEPS - 1; i++) {
      const action = ctrl.onVerticalStep(1, i, t, index);
      assert.equal(action.kind, "normal");
      t += 110;
    }
    assert.equal(ctrl.engaged, false);
  });

  it("engages after sustained hold and paces rapid 30ms keyboard repeats without blasting through letters", () => {
    const ctrl = new SmartScrollController();
    let focus = 0;
    let t = 0;

    // Simulate macOS 30ms key repeat: first ~28 steps (< 850ms) stay normal.
    let engagedAt = -1;
    for (let i = 0; i < 40; i++) {
      const action = ctrl.onVerticalStep(1, focus, t, index);
      if (action.kind === "jump") {
        engagedAt = t;
        assert.equal(action.enteredMode, true);
        assert.equal(ctrl.engaged, true);
        focus = action.targetIndex;
        break;
      }
      assert.equal(action.kind, "normal");
      focus++;
      t += 30;
    }
    assert.ok(engagedAt >= SMART_SCROLL_ENGAGE_MS, `expected engage >= ${SMART_SCROLL_ENGAGE_MS}ms, got ${engagedAt}`);

    const startBucket = index.itemToBucket[focus];
    // Next 10 rapid repeats at 30ms intervals (< 380ms) MUST all be suppressed (never blast!).
    for (let k = 1; k <= 10; k++) {
      const action = ctrl.onVerticalStep(1, focus, engagedAt + k * 30, index);
      assert.equal(action.kind, "suppress", `repeat at +${k * 30}ms must be suppressed`);
    }
    assert.equal(index.itemToBucket[focus], startBucket);

    // At +SMART_SCROLL_LETTER_INTERVAL_MS (380ms), exactly one letter jump happens!
    const nextAction = ctrl.onVerticalStep(1, focus, engagedAt + SMART_SCROLL_LETTER_INTERVAL_MS, index);
    assert.equal(nextAction.kind, "jump");
    assert.equal(nextAction.enteredMode, false);
    assert.equal(nextAction.bucketIndex, startBucket + 1);
    assert.equal(nextAction.targetIndex, index.buckets[startBucket + 1].firstIndex);
  });

  it("exits letter mode immediately on release or direction reversal", () => {
    const ctrl = new SmartScrollController();
    let focus = 50;
    let t = 0;
    while (!ctrl.engaged) {
      const action = ctrl.onVerticalStep(1, focus, t, index);
      if (action.kind === "jump") focus = action.targetIndex;
      else focus++;
      t += 120;
    }
    assert.equal(ctrl.engaged, true);

    // Reversing direction exits immediately and allows single-item precision.
    const rev = ctrl.onVerticalStep(-1, focus, t + 50, index);
    assert.equal(rev.kind, "normal");
    assert.equal(ctrl.engaged, false);

    // Re-engage, then test explicit release (keyup).
    t += 1000;
    while (!ctrl.engaged) {
      const action = ctrl.onVerticalStep(1, focus, t, index);
      if (action.kind === "jump") focus = action.targetIndex;
      else focus++;
      t += 120;
    }
    ctrl.release();
    assert.equal(ctrl.engaged, false);
    assert.equal(ctrl.onVerticalStep(1, focus, t + 50, index).kind, "normal");

    // Re-engage, then pause > STREAK_TIMEOUT_MS -> exits cleanly.
    t += 1000;
    while (!ctrl.engaged) {
      const action = ctrl.onVerticalStep(1, focus, t, index);
      if (action.kind === "jump") focus = action.targetIndex;
      else focus++;
      t += 120;
    }
    assert.equal(ctrl.onVerticalStep(1, focus, t + SMART_SCROLL_STREAK_TIMEOUT_MS + 50, index).kind, "normal");
    assert.equal(ctrl.engaged, false);
  });

  it("snaps to current bucket top before stepping backward when holding Up", () => {
    const ctrl = new SmartScrollController();
    // Start at the end of 'K' (index 54) and hold Up until letter mode engages.
    let focus = 54;
    let t = 0;
    let jumped;
    while (true) {
      const action = ctrl.onVerticalStep(-1, focus, t, index);
      if (action.kind === "jump") {
        jumped = action;
        focus = action.targetIndex;
        break;
      }
      focus--;
      t += 130;
    }
    // After stepping up ~7 items from 54 -> 47 ('J' index 45..49), engaging snaps to 'J' start (45).
    assert.equal(focus, index.buckets[jumped.bucketIndex].firstIndex);
    // Next paced Up jump steps cleanly to the previous letter ('I').
    const prev = ctrl.onVerticalStep(-1, focus, t + SMART_SCROLL_LETTER_INTERVAL_MS, index);
    assert.equal(prev.kind, "jump");
    assert.equal(prev.bucketIndex, jumped.bucketIndex - 1);
    assert.equal(prev.targetIndex, index.buckets[jumped.bucketIndex - 1].firstIndex);
  });
});
