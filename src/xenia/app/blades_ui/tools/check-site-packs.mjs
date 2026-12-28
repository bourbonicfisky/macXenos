// Compares the packs the repository does not hold (themes/packs/elsewhere.json)
// with what macXenos.com serves. Needs MACXENOS_THEME_KEY in the environment.
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";

const list = JSON.parse(readFileSync(new URL("../themes/packs/elsewhere.json", import.meta.url), "utf8")), key = process.env.MACXENOS_THEME_KEY;
if (!key) { console.error("MACXENOS_THEME_KEY is not set"); process.exit(1); }
const results = await Promise.all(Object.entries(list).map(async ([file, { bytes, sha256 }]) => {
  try {
    const response = await fetch("https://macxenos.com/themes/download.php?file=" + encodeURIComponent(file), { headers: { "X-MacXenos-Access": key }, redirect: "error", signal: AbortSignal.timeout(120_000) });
    if (!response.ok) throw Error(`the site answered ${response.status}`);
    const data = Buffer.from(await response.arrayBuffer());
    if (data.length !== bytes || createHash("sha256").update(data).digest("hex") !== sha256) throw Error("not the file that was published");
    console.log(`ok    ${file}`);
    return true;
  } catch (error) {
    console.log(`FAIL  ${file}: ${error.message}`);
    return false;
  }
}));
process.exit(results.every(Boolean) ? 0 : 1);
