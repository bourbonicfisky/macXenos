import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { build } from "esbuild";

const { outputFiles } = await build({
  entryPoints: [fileURLToPath(new URL("../src/ui/performance.ts", import.meta.url))],
  bundle: true, write: false, format: "esm", platform: "node", logLevel: "silent",
  // Only the Mac's own state is wanted from there, and only by tier().
  plugins: [{ name: "native", setup(b) {
    b.onResolve({ filter: /\.\.\/native$/ }, () => ({ path: "native", namespace: "stub" }));
    b.onLoad({ filter: /.*/, namespace: "stub" }, () => ({ contents: "export const getNative = () => ({ mac: { chip: '', lowPower: false } });" }));
  } }]
});
const { pacer, plan, tierOf, widest } =
  await import("data:text/javascript;base64," + Buffer.from(outputFiles[0].contents).toString("base64"));

test("each chip gets the tier its graphics can carry", () => {
  const tiers = {
    full: ["M4 Max", "M5 Max", "M2 Ultra", "M3 Ultra", "M5 Ultra", "M7 Max"],
    balanced: ["M1 Pro", "M4 Pro", "M1 Max", "M3 Max", "M1 Ultra", "M5", "M6", "M9 Pro"],
    light: ["M1", "M2", "M3", "M4"]
  };
  for (const [tier, chips] of Object.entries(tiers)) for (const chip of chips) assert.equal(tierOf("Apple " + chip), tier, chip);
  assert.equal(tierOf("Intel(R) Core(TM) i9-9980HK CPU @ 2.40GHz"), "light");
  assert.equal(tierOf(""), "balanced");
  assert.equal(tierOf("Apple M4 Max", true), "balanced");
  assert.equal(tierOf("Apple M6", true), "light");
});

test("only Macs under an M4 Max draw small and enlarge, and M5 and up only past 1080p", () => {
  for (const across of [1280, 1920, 2560, 3840]) assert.deepEqual(plan(across, 1, "full"), { width: across, double: false });
  assert.deepEqual(plan(1920, 1, "balanced"), { width: 1920, double: false });
  assert.deepEqual(plan(2560, 1, "balanced"), { width: 1280, double: true });
  assert.deepEqual(plan(3840, 1, "balanced"), { width: 1920, double: true });
  assert.deepEqual(plan(6016, 1, "balanced"), { width: 1920, double: true });
  assert.deepEqual(plan(1920, 1, "light"), { width: 960, double: true });
  assert.deepEqual(plan(3840, 1, "light"), { width: 1280, double: true });
  assert.ok(plan(3840, .5, "balanced").width === 960 && widest("sky", 1, "light") === 1920);
});

test("scenes keep to 30 frames a second on any screen, and slow scenes give way", () => {
  for (const hz of [60, 120, 144, 240]) {
    const pace = pacer();
    let frames = 0;
    for (let i = 1; i <= hz * 10; i++) if (pace.due(i * 1000 / hz)) frames++;
    assert.ok(frames <= 301 && frames >= 280, `${hz} Hz: ${frames / 10} fps`);
    assert.equal(pace.level, 1);
  }
  const slow = pacer();
  for (let i = 1; i <= 130; i++) slow.due(i * 70);
  assert.ok(slow.level < .7 && slow.level >= .5);
});
