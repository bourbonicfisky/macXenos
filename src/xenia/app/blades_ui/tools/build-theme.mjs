// Builds a theme from its sources into one .macxenostheme file.
//
//   node tools/build-theme.mjs themes/src/comet-cat [...] [--out dir]
//   node tools/build-theme.mjs --all --sign --out release/
//
// A theme's folder holds theme.json (what it is, with any sounds as paths),
// index.tsx (its module: see src/ui/theme-module.ts), style.css if it has
// styles, strings.json for words of its own, and licenses.txt for the work of
// others in it. It may import react and "macxenos" (src/theme-api.ts), which the
// app provides, and nothing else from the dashboard.
//
// macXenos only runs themes signed with the project's key. --sign uses the one
// at $MACXENOS_THEME_SIGNING_KEY or ~/.config/macxenos/theme-signing.pem, which
// is in no repository. Without it the file works on the development page only.
import { createPrivateKey, createPublicKey, sign } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, extname, isAbsolute, join, relative, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { build } from "esbuild";

export const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const PROVIDED = ["react", "react/jsx-runtime", "react-dom", "macxenos"];
const TYPES = { ".mp3": "audio/mpeg", ".jpg": "image/jpeg", ".webp": "image/webp" };

/** Every theme here: Comet Cat, and in the private repository the patrons'. */
export function themes() {
  return ["themes/src", "themes/patrons"].map(dir => join(ROOT, dir)).filter(existsSync)
    .flatMap(dir => readdirSync(dir).map(name => join(dir, name))).filter(dir => existsSync(join(dir, "theme.json")));
}

/** The app's own copies of what a theme may import; anything else outside the
    theme's folder is a mistake. */
const provided = dir => ({
  name: "provided",
  setup(build) {
    build.onResolve({ filter: /^[^./]/ }, ({ path }) => PROVIDED.includes(path) ? { path, namespace: "provided" }
      : isAbsolute(path) || path.startsWith("data:") ? undefined : { errors: [{ text: `a theme cannot import ${path}` }] });
    build.onLoad({ filter: /.*/, namespace: "provided" }, ({ path }) =>
      ({ contents: `module.exports = macxenos[${JSON.stringify(path)}];`, loader: "js" }));
    build.onResolve({ filter: /^\./ }, ({ path, resolveDir }) =>
      relative(dir, resolve(resolveDir, path)).startsWith("..") ? { errors: [{ text: `${path} is outside the theme` }] } : undefined);
  }
});

export async function makeTheme(dir, { key } = {}) {
  dir = resolve(dir);
  const about = JSON.parse(readFileSync(join(dir, "theme.json"), "utf8"));
  const { outputFiles } = await build({
    entryPoints: [join(dir, "index.tsx")], bundle: true, write: false, outdir: "/out", minify: true, charset: "utf8",
    format: "iife", globalName: "theme", target: "safari18", jsx: "automatic", legalComments: "none", logLevel: "error",
    loader: { ".jpg": "dataurl", ".webp": "dataurl", ".png": "dataurl", ".svg": "dataurl", ".bin": "dataurl" },
    define: { "import.meta.env.DEV": String(!key) }, plugins: [provided(dir)]
  });
  const text = ext => outputFiles.find(file => extname(file.path) === ext)?.text;
  const read = name => existsSync(join(dir, name)) ? readFileSync(join(dir, name), "utf8") : undefined;
  const embed = track => track && Object.fromEntries(Object.entries(track).map(([name, value]) => [name,
    name === "density" ? embed(value) : TYPES[extname(String(value))]
      ? `data:${TYPES[extname(value)]};base64,${readFileSync(join(dir, value), "base64")}` : value]));
  const theme = JSON.stringify({
    version: 2, api: 1, ...about, ambience: embed(about.ambience), dayAmbience: embed(about.dayAmbience),
    strings: read("strings.json") && JSON.parse(read("strings.json")), licenses: read("licenses.txt"),
    css: text(".css"), code: text(".js") + "\nreturn theme.default;"
  });
  const signature = key ? sign("sha256", Buffer.from(theme), { key, dsaEncoding: "ieee-p1363" }).toString("base64") : "development";
  return { name: about.name, release: about.release, slug: basename(dir),
    text: JSON.stringify({ version: 2, name: about.name, release: about.release, theme, signature }) };
}

export function signingKey() {
  const path = process.env.MACXENOS_THEME_SIGNING_KEY || join(homedir(), ".config/macxenos/theme-signing.pem");
  const key = createPrivateKey(readFileSync(path));
  const { x, y } = createPublicKey(key).export({ format: "jwk" });
  const point = Buffer.concat([Buffer.of(4), Buffer.from(x, "base64url"), Buffer.from(y, "base64url")]).toString("base64");
  if (!readFileSync(join(ROOT, "src/ui/theme-signature.ts"), "utf8").includes(point))
    throw Error(`${path} is not the key this macXenos trusts`);
  return key;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const args = process.argv.slice(2), at = args.indexOf("--out");
  const out = at >= 0 ? args.splice(at, 2)[1] : "themes/build";
  const key = args.includes("--sign") ? signingKey() : undefined;
  mkdirSync(out, { recursive: true });
  for (const dir of args.includes("--all") ? themes() : args.filter(arg => !arg.startsWith("--"))) {
    const { slug, release, text } = await makeTheme(dir, { key });
    const file = join(out, `${slug}-${release.replaceAll(".", "-")}.macxenostheme`);
    writeFileSync(file, text);
    console.log(`${file}  ${(text.length / 1024).toFixed(0)} KB${key ? "" : "  (not signed)"}`);
  }
}
