// Which saved textures the dashboard offers to delete, and in what order.
import assert from "node:assert/strict";
import { test } from "node:test";
import { sortSets, whyUnneeded } from "../src/ui/texture-sets.ts";

const set = (more = {}) => ({
  titleFolder: "Game [00000001]",
  titleName: "Game",
  titleId: "00000001",
  filter: "metalfx-2x",
  generated: true,
  keep: false,
  bytes: 10,
  fileCount: 1,
  ...more
});
const games = [{ titleId: "00000001" }, { titleId: "0000000a" }];
const why = (more, current = "metalfx-2x", list = games, running = "") =>
  whyUnneeded(set(more), current, list, running);

test("a set in use is needed", () => {
  assert.equal(why({}), null);
  assert.equal(why({ titleId: "0000000A" }), null);
});

test("another upscaler's or model's set is not", () => {
  assert.equal(why({ filter: "sharp-2x" }), "upscaler");
  assert.equal(why({ filter: "coreml-2x-A" }, "coreml-2x-B"), "upscaler");
  // With upscaling off nothing says which will be used next.
  assert.equal(why({ filter: "sharp-2x" }, ""), null);
});

test("a game that is gone has no use for its set", () => {
  assert.equal(why({ titleId: "00000009" }), "library");
  // No game list yet, or a game in it that might be this one.
  assert.equal(why({ titleId: "00000009" }, "metalfx-2x", []), null);
  assert.equal(why({ titleId: "00000009" }, "metalfx-2x", [...games, { titleId: "" }]), null);
  assert.equal(why({ titleId: "" }), null);
});

test("kept sets, exported originals and the running game's are never offered", () => {
  const old = { filter: "sharp-2x", titleId: "00000009" };
  assert.equal(why({ ...old, keep: true }), null);
  assert.equal(why({ ...old, filter: "dumps", generated: false }), null);
  assert.equal(why(old, "metalfx-2x", games, "00000009"), null);
});

test("the games using the most come first, their sets together", () => {
  const sorted = sortSets([
    set({ titleFolder: "A", bytes: 50 }),
    set({ titleFolder: "B", bytes: 30 }),
    set({ titleFolder: "B", filter: "sharp-2x", bytes: 40 })
  ]);
  assert.deepEqual(sorted.map((s) => [s.titleFolder, s.bytes]), [["B", 40], ["B", 30], ["A", 50]]);
});
