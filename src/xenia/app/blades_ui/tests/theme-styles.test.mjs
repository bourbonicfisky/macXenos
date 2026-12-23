import assert from "node:assert/strict";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { basename, join } from "node:path";
import test from "node:test";
import { ROOT, themes } from "../tools/build-theme.mjs";

const escape = name => name.replace(/[^\w-]/g, c => "\\" + c);

// The app's page has only the classes the app itself uses, and is built
// without looking at themes. A theme brings any others in its style.css.
test("a theme uses no class that neither it nor the app has", () => {
  const assets = join(ROOT, "dist/assets");
  const app = readdirSync(assets).filter(file => file.endsWith(".css")).map(file => readFileSync(join(assets, file), "utf8")).join("");
  for (const dir of themes()) {
    const own = existsSync(join(dir, "style.css")) ? readFileSync(join(dir, "style.css"), "utf8") : "";
    for (const file of readdirSync(dir).filter(name => name.endsWith(".tsx")))
      for (const [, list] of readFileSync(join(dir, file), "utf8").matchAll(/className="([^"]+)"/g))
        for (const name of list.split(/\s+/))
          assert.ok(app.includes("." + escape(name)) || own.includes("." + name), `${basename(dir)}/${file}: ${name}`);
  }
});
