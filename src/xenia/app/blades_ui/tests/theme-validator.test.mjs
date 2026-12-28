import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import {
  MAX_PIXELS,
  parsePreviewImage,
  parseWebPInfo,
  supportsAppVersion,
  validateCatalog,
  validatePack
} from "../tools/validate-theme.mjs";

// Minimal valid 1×1 lossless static WebP (VP8L).
const ONE_PX_WEBP_B64 = "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==";
const ONE_PX_WEBP_URL = "data:image/webp;base64," + ONE_PX_WEBP_B64;

function makeVP8X(width, height, animated = false) {
  const buf = Buffer.alloc(30);
  buf.write("RIFF", 0, "ascii");
  buf.writeUInt32LE(22, 4);
  buf.write("WEBP", 8, "ascii");
  buf.write("VP8X", 12, "ascii");
  buf.writeUInt32LE(10, 16);
  buf[20] = animated ? 0x02 : 0x00;
  const w = width - 1;
  const h = height - 1;
  buf[24] = w & 0xff;
  buf[25] = (w >> 8) & 0xff;
  buf[26] = (w >> 16) & 0xff;
  buf[27] = h & 0xff;
  buf[28] = (h >> 8) & 0xff;
  buf[29] = (h >> 16) & 0xff;
  return buf;
}

function basePack(overrides = {}) {
  return {
    version: 1,
    name: "Midnight Pines",
    release: "1.0.0",
    minAppVersion: "1.4",
    layout: "tiles",
    menu: { categories: "both", list: "inline", buttons: "plain", options: "wrap", headings: "compact" },
    layers: [{ image: ONE_PX_WEBP_URL, box: [0, 0, 100, 100] }],
    ...overrides
  };
}

test("supportsAppVersion compares X.Y and X.Y.Z cleanly", () => {
  assert.equal(supportsAppVersion("1.4", "1.4"), true);
  assert.equal(supportsAppVersion("1.4", "1.4.0"), true);
  assert.equal(supportsAppVersion("1.4", "1.4+3"), true);
  assert.equal(supportsAppVersion("1.4", "1.4 Experimental"), true);
  assert.equal(supportsAppVersion("1.4.1", "1.4"), false);
  // Published themes ask for 1.4.1, which was released as 1.5.
  assert.equal(supportsAppVersion("1.4.1", "1.5"), true);
  assert.equal(supportsAppVersion("1.4.1", "1.5 Experimental"), true);
  assert.equal(supportsAppVersion("1.5", "1.4.9"), false);
  assert.equal(supportsAppVersion("1.4", "1.10"), true);
  assert.equal(supportsAppVersion(undefined, "1.0"), true);
});

test("parseWebPInfo parses static VP8X and rejects animated WebP", () => {
  const ok = parseWebPInfo(makeVP8X(1920, 1080, false));
  assert.deepEqual(ok, { format: "VP8X", width: 1920, height: 1080 });
  const anim = parseWebPInfo(makeVP8X(100, 100, true));
  assert.match(anim.error, /animated/i);
});

test("validatePack accepts valid pack and rejects unknown keys, bad minAppVersion, and pixel overflow", () => {
  const good = validatePack(JSON.stringify(basePack()), { appVersion: "1.4" });
  assert.equal(good.ok, true, good.errors.join("; "));
  assert.equal(good.stats.totalPixels, 1);

  const tooNew = validatePack(JSON.stringify(basePack({ minAppVersion: "1.5" })), { appVersion: "1.4" });
  assert.equal(tooNew.ok, false);
  assert.ok(tooNew.errors.some((e) => e.includes("1.5")));

  const badKey = validatePack(JSON.stringify(basePack({ script: "alert(1)" })));
  assert.equal(badKey.ok, false);
  assert.ok(badKey.errors.some((e) => e.includes('unknown key "script"')));

  const badWing = validatePack(JSON.stringify(basePack({
    layers: [{ image: ONE_PX_WEBP_URL, box: [0, 0, 100, 100], wing: "yes" }]
  })));
  assert.equal(badWing.ok, false);

  const goodNotes = validatePack(JSON.stringify(basePack({ notes: "Improved night sky contrast." })));
  assert.equal(goodNotes.ok, true, goodNotes.errors.join("; "));
  const longNotes = validatePack(JSON.stringify(basePack({ notes: "x".repeat(601) })));
  assert.equal(longNotes.ok, false);

  // 1.4's own scenes: fine for 1.4, and set aside from 1.5.
  const oak = JSON.stringify(basePack({ layers: [{ box: [0, 0, 100, 100], oak: true }] }));
  assert.equal(validatePack(oak, { appVersion: "1.4" }).ok, true);
  assert.ok(validatePack(oak).warnings.some((w) => w.includes("only work in macXenos 1.4")));
  assert.equal(validatePack(oak, { appVersion: "1.5" }).ok, false);
  // Looks that only macXenos's own themes can have.
  for (const more of [{ chrome: "other" }, { code: "alert(1)" }, { css: "*{}" }, { layers: [{ box: [0, 0, 100, 100], scene: true }] }]) {
    assert.equal(validatePack(JSON.stringify(basePack(more))).ok, false, JSON.stringify(more));
  }

  const huge = "data:image/webp;base64," + makeVP8X(4000, 3001, false).toString("base64");
  assert.ok(4000 * 3001 > MAX_PIXELS);
  const overflow = validatePack(JSON.stringify(basePack({
    layers: [{ image: huge, box: [0, 0, 100, 100] }]
  })));
  assert.equal(overflow.ok, false);
  assert.ok(overflow.errors.some((e) => e.includes("exceed")));
});

test("a theme with code must be signed, inside and out", async () => {
  const { makeTheme, themes } = await import("../tools/build-theme.mjs");
  const { text } = await makeTheme(themes()[0]);
  assert.ok(validatePack(text).errors.some((e) => e.includes("not signed by macXenos")));
  const pack = JSON.parse(text);
  assert.ok(validatePack(JSON.stringify({ ...pack, name: "Other" })).errors.some((e) => e.includes("differ inside")));
});

test("validateCatalog enforces packs/ isolation for experimental themes and preview limits", () => {
  const dir = mkdtempSync(join(tmpdir(), "macxenos-theme-val-"));
  try {
    mkdirSync(join(dir, "packs"));
    const freePack = basePack({ name: "Free Theme" });
    const expPack = basePack({ name: "Supporter Theme", experimental: true, minAppVersion: "1.4" });
    writeFileSync(join(dir, "free-theme.macxenostheme"), JSON.stringify(freePack));
    writeFileSync(join(dir, "packs", "supporter-theme.macxenostheme"), JSON.stringify(expPack));
    const previewBuf = makeVP8X(1280, 720, false);
    assert.deepEqual(parsePreviewImage(previewBuf, ".webp"), { format: "VP8X", width: 1280, height: 720 });
    writeFileSync(join(dir, "preview.webp"), previewBuf);

    writeFileSync(join(dir, "index.json"), JSON.stringify({
      version: 1,
      themes: [
        { name: "Free Theme", file: "free-theme.macxenostheme", release: "1.0.0", minAppVersion: "1.4", preview: "preview.webp" },
        { name: "Supporter Theme", file: "supporter-theme.macxenostheme", release: "1.0.0", minAppVersion: "1.4", experimental: true, preview: "preview.webp" }
      ]
    }));

    const ok = validateCatalog(join(dir, "index.json"), { appVersion: "1.4" });
    assert.equal(ok.ok, true, ok.errors.join("; "));

    // Leaking experimental pack into public root must fail.
    writeFileSync(join(dir, "supporter-theme.macxenostheme"), JSON.stringify(expPack));
    const leaked = validateCatalog(join(dir, "index.json"), { appVersion: "1.4" });
    assert.equal(leaked.ok, false);
    assert.ok(leaked.errors.some((e) => e.includes("packs/")));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
