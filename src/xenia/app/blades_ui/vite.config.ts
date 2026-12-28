import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import { execFile } from "node:child_process";
import { existsSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { defineConfig, type Plugin } from "vite";
import { makeTheme, themes } from "./tools/build-theme.mjs";

// In the app, /mac-icons/<category>.png is drawn from the player's own macOS
// (MacIcon in blades_overlay_mac.mm; keep the two lists the same). The
// development server does the same on this Mac. Nothing is copied into dist/.
const macIcons: Record<string, string> = {
  home: "HomeFolderIcon",
  graphics: "com.apple.cinema-display",
  audio: "GenericSpeaker",
  profiles: "VCard",
  system: "ToolbarAdvanced",
  advanced: "ToolbarCustomizeIcon"
};
const macIconServer: Plugin = {
  name: "mac-icons",
  configureServer(server) {
    server.middlewares.use("/mac-icons/", (request, response) => {
      const id = /^\/([a-z]+)\.png/.exec(request.url ?? "")?.[1] ?? "";
      const source = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/" + macIcons[id] + ".icns";
      const missing = () => { response.statusCode = 404; response.end(); };
      if (!macIcons[id] || !existsSync(source)) return missing();
      const out = join(tmpdir(), `macxenos-icon-${process.pid}-${id}-${Math.random()}.png`);
      execFile("sips", ["-s", "format", "png", "-Z", "256", source, "--out", out], error => {
        if (error) return missing();
        response.setHeader("Content-Type", "image/png");
        response.end(readFileSync(out));
        rmSync(out, { force: true });
      });
    });
    // The Mac's own two sounds (sound.ts), from this Mac.
    server.middlewares.use("/mac-sounds/", (request, response) => {
      const name = /^\/(Tink|Pop)\.wav/.exec(request.url ?? "")?.[1];
      const source = `/System/Library/Sounds/${name}.aiff`;
      const missing = () => { response.statusCode = 404; response.end(); };
      if (!name || !existsSync(source)) return missing();
      const out = join(tmpdir(), `macxenos-sound-${process.pid}-${name}-${Math.random()}.wav`);
      execFile("afconvert", ["-f", "WAVE", "-d", "LEI16", source, out], error => {
        if (error) return missing();
        response.setHeader("Content-Type", "audio/wav");
        response.end(readFileSync(out));
        rmSync(out, { force: true });
      });
    });
  }
};

// The development page and the tests get themes straight from their sources:
// /theme-packs/comet-cat.macxenostheme.
const themeServer: Plugin = {
  name: "theme-packs",
  configureServer(server) {
    server.middlewares.use("/theme-packs/", (request, response) => {
      const slug = /^\/([a-z0-9-]+)\.macxenostheme/.exec(request.url ?? "")?.[1];
      const dir = themes().find(path => path.endsWith("/" + slug));
      const failed = (error?: Error) => { response.statusCode = error ? 500 : 404; response.end(error?.message); };
      if (!dir) return failed();
      makeTheme(dir).then(({ text }) => {
        response.setHeader("Content-Type", "application/json; charset=utf-8");
        response.end(text);
      }, failed);
    });
  }
};

// Blades is the only look in the app. The rest are downloads, so a build that
// reaches into themes/ is a mistake, and stops here.
const noThemes: Plugin = {
  name: "no-themes",
  apply: "build",
  generateBundle(_, bundle) {
    const found = Object.values(bundle).flatMap(file => file.type === "chunk" ? Object.keys(file.modules) : file.originalFileNames)
      .filter(path => /(^|\/)themes\//.test(path));
    if (found.length) this.error("a theme got into the app: " + found.join(", "));
  }
};

// The app serves dist/ from its own URL scheme (blades_overlay_mac.mm), so
// absolute paths like /fonts/... resolve against the bundle's blades/ folder.
export default defineConfig({
  plugins: [react(), tailwindcss(), macIconServer, themeServer, noThemes],
  // For the tests, which look inside a theme's sources.
  resolve: { alias: { macxenos: "/src/theme-api.ts" } },
  // A test run has its own (tests/harness.mjs).
  cacheDir: process.env.BLADES_VITE_CACHE,
  assetsInclude: ["**/*.bin"],
  build: {
    outDir: "dist",
    emptyOutDir: true,
    assetsInlineLimit: 0,
    // WebKit on the oldest supported macOS (15.0, Safari 18).
    target: "safari18"
  }
});
